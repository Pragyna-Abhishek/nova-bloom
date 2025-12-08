//
//  LearnedDenoiserTests.swift
//  Nova BloomTests
//
//  Learned denoiser (mlDenoise): the bundled weights load, the CPU reference keeps the image size,
//  clearly reduces noise on a synthetic flat patch and keeps a step edge, and (with a Metal device and
//  library) the GPU path matches the CPU reference.
//

import XCTest
import Foundation
@testable import Nova_Bloom

final class LearnedDenoiserTests: XCTestCase {

    private struct RNG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    private func weights() throws -> DenoiserWeights {
        try XCTUnwrap(DenoiserWeights.shared, "denoiser.bin missing from the app bundle (Nova Bloom/Resources)")
    }

    /// Noisy RGBA image: Poisson-Gaussian-like noise on `clean(x, y)`, alpha = the luma sigma of the model.
    private func noisyImage(width: Int, height: Int, a: Float, b: Float, seed: UInt64,
                            clean: (Int, Int) -> Float) -> (noisy: RGBAImage, clean: RGBAImage) {
        var rng = RNG(state: seed)
        var n = RGBAImage(width: width, height: height), c = n
        for y in 0..<height { for x in 0..<width {
            let v = clean(x, y), i = (y * width + x) * 4
            let sigma = (a * max(v, 0) + b).squareRoot()
            for ch in 0..<3 {
                c.data[i + ch] = v
                n.data[i + ch] = v + sigma * Float(rng.gaussian())
            }
            n.data[i + 3] = sigma * RenderConstants.lumaSigmaScale
            c.data[i + 3] = n.data[i + 3]
        } }
        return (n, c)
    }

    private func rmse(_ a: RGBAImage, _ b: RGBAImage, margin: Int = 6) -> Double {
        var se = 0.0, n = 0.0
        for y in margin..<(a.height - margin) { for x in margin..<(a.width - margin) { for c in 0..<3 {
            let d = Double(a.data[(y * a.width + x) * 4 + c] - b.data[(y * a.width + x) * 4 + c]); se += d * d; n += 1
        } } }
        return (se / n).squareRoot()
    }

    func testWeightsLoadAndShapes() throws {
        let w = try weights()
        XCTAssertEqual(w.layers.count, 9)
        XCTAssertEqual(w.layers[0].cin, 16)
        XCTAssertEqual(w.layers[8].cout, 12)
        XCTAssertEqual(w.layers[2].stride, 2)
        XCTAssertEqual(w.layers[4].stride, 2)
        XCTAssertEqual(w.layers[6].cin, w.c2 + w.c1)
        XCTAssertEqual(w.layers[7].cin, w.c1 + w.c0)
        let params = w.layers.reduce(0) { $0 + $1.weights.count + $1.bias.count }
        XCTAssertLessThan(params * 4, 1_500_000, "weights should stay below ~1.5 MB")
        XCTAssertTrue(w.layers.allSatisfy { $0.weights.allSatisfy { $0.isFinite } })
    }

    func testRejectsCorruptFile() {
        XCTAssertThrowsError(try DenoiserWeights.parse(Data("NBDN".utf8)))
        XCTAssertThrowsError(try DenoiserWeights.parse(Data(repeating: 0, count: 64)))
    }

    func testOutputShapeAndAlphaPassThrough() throws {
        let w = try weights()
        let (noisy, _) = noisyImage(width: 70, height: 46, a: 5e-4, b: 1e-5, seed: 3) { _, _ in 0.2 }   // not a multiple of 4
        let out = LearnedDenoiserCPU.denoise(noisy, weights: w)
        XCTAssertEqual(out.width, 70); XCTAssertEqual(out.height, 46)
        XCTAssertEqual(out.data.count, noisy.data.count)
        XCTAssertTrue(out.data.allSatisfy { $0.isFinite })
        for i in stride(from: 3, to: out.data.count, by: 4) { XCTAssertEqual(out.data[i], noisy.data[i]) }
    }

    func testReducesNoiseOnFlatPatch() throws {
        let w = try weights()
        let (noisy, clean) = noisyImage(width: 96, height: 96, a: 4e-4, b: 1.2e-5, seed: 11) { _, _ in 0.15 }
        let out = LearnedDenoiserCPU.denoise(noisy, weights: w)
        let before = rmse(noisy, clean), after = rmse(out, clean)
        XCTAssertLessThan(after, 0.5 * before, "flat patch noise \(before) -> \(after)")
    }

    func testKeepsStepEdge() throws {
        let w = try weights()
        let (noisy, clean) = noisyImage(width: 96, height: 96, a: 2e-3, b: 6e-5, seed: 5) { x, _ in x < 48 ? 0.05 : 0.35 }
        let out = LearnedDenoiserCPU.denoise(noisy, weights: w)
        XCTAssertLessThan(rmse(out, clean), 0.7 * rmse(noisy, clean))
        // The edge stays sharp: columns 2 px away on either side keep their level.
        func columnMean(_ x: Int) -> Double {
            (8..<88).reduce(0.0) { $0 + Double(out.data[($1 * 96 + x) * 4 + 1]) } / 80
        }
        XCTAssertEqual(columnMean(44), 0.05, accuracy: 0.012)
        XCTAssertEqual(columnMean(51), 0.35, accuracy: 0.02)
    }

    func testMetalMatchesCPUReference() async throws {
        let w = try weights()
        guard let ctx = MetalContext.shared, let gpu = LearnedDenoiser.make(context: ctx, weights: w) else {
            throw XCTSkip("No Metal device / library")
        }
        let (noisy, _) = noisyImage(width: 130, height: 90, a: 3e-4, b: 2e-5, seed: 21) { x, y in 0.05 + 0.3 * Float((x / 20 + y / 20) % 2) }
        let cpu = LearnedDenoiserCPU.denoise(noisy, weights: w)
        let g = try await gpu.denoise(noisy)
        // Per-tile median sigma is taken on a sub-sampled grid, so allow a small scale difference.
        XCTAssertLessThan(rmse(g, cpu, margin: 16), 0.1 * rmse(noisy, cpu, margin: 16) + 1e-4)
    }
}
