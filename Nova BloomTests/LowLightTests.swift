//
//  LowLightTests.swift
//  Nova BloomTests
//
//  Very-low-SNR rendering (Render/LowLight.swift): SNR metric and its strength mapping, the multi-scale
//  low-resolution denoise, the full-resolution recombination and CPU/Metal parity.
//

import XCTest
import Foundation
@testable import Nova_Bloom

final class LowLightTests: XCTestCase {

    private struct RNG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Float { Float((-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform())) }
    }

    private func std(_ a: [Float]) -> Double {
        let m = a.reduce(0.0) { $0 + Double($1) } / Double(a.count)
        return (a.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) } / Double(a.count)).squareRoot()
    }

    // MARK: Metric and mapping

    func testStrengthMappingIsMonotonicBoundedAndOffForNormalScenes() {
        var prev: Float = 1.0001
        for i in 0...200 {
            let s = LowLight.strength(snr: Double(i) * 0.02)
            XCTAssertLessThanOrEqual(s, prev); XCTAssertGreaterThanOrEqual(s, 0); prev = s
        }
        XCTAssertEqual(LowLight.strength(snr: 0), 1)
        XCTAssertEqual(LowLight.strength(snr: -3), 1)
        XCTAssertEqual(LowLight.strength(snr: 2), 0)
        XCTAssertEqual(LowLight.strength(snr: 1000), 0)
    }

    private func quad(width: Int = 100, height: Int = 80, sigma: Float, seed: UInt64,
                      signal: (Int, Int) -> Float) -> QuadImage {
        var rng = RNG(state: seed)
        let n = width * height
        var r = [Float](repeating: 0, count: n), g = r, b = r
        for y in 0..<height { for x in 0..<width {
            let s = signal(x, y), i = y * width + x
            r[i] = s + sigma * rng.gaussian(); g[i] = s + sigma * rng.gaussian(); b[i] = s + sigma * rng.gaussian()
        } }
        let v = [Float](repeating: sigma * sigma, count: n)
        return QuadImage(width: width, height: height, r: r, g: g, b: b, vr: v, vg: v, vb: v)
    }

    func testSNRMetricSeparatesNoiseFromSceneIndependentOfGain() {
        let identity: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        let neutral = [1.0, 1.0, 1.0], off = [0.0, 0.0, 0.0]
        // Pure noise (even with a negative pedestal error): nothing to recover.
        let noise = quad(sigma: 1, seed: 1) { _, _ in -0.3 }
        XCTAssertLessThan(LowLight.snr(noise, offsets: off, neutral: neutral, matrix: identity), 0.35)
        // Bright flat scene.
        let flat = quad(sigma: 1, seed: 2) { _, _ in 40 }
        XCTAssertGreaterThan(LowLight.snr(flat, offsets: off, neutral: neutral, matrix: identity), 3)
        // Dark but structured: half the frame 5 sigma above the other half.
        let step = quad(sigma: 1, seed: 3) { x, _ in x < 50 ? 0 : 5 }
        XCTAssertGreaterThan(LowLight.snr(step, offsets: off, neutral: neutral, matrix: identity), 1.5)
        // Scaling signal and sigma together (an exposure gain) does not change the metric.
        let a = quad(sigma: 1, seed: 4) { x, _ in x < 50 ? 0 : 2 }
        let b = quad(sigma: 8, seed: 4) { x, _ in x < 50 ? 0 : 16 }
        XCTAssertEqual(LowLight.snr(a, offsets: off, neutral: neutral, matrix: identity),
                       LowLight.snr(b, offsets: off, neutral: neutral, matrix: identity), accuracy: 0.05)
    }

    // MARK: Multi-scale denoise

    private func noisyStep(w: Int, h: Int, sigma: Float, step: Float, seed: UInt64) -> [Float] {
        var rng = RNG(state: seed)
        var out = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            out[o] = (x < w / 2 ? 0 : step) + sigma * rng.gaussian()
            out[o + 1] = 0.5 * sigma * rng.gaussian(); out[o + 2] = 0.5 * sigma * rng.gaussian()
            out[o + 3] = sigma * 8 / LowLightCPU.blockNoiseFactor   // rms alpha such that block sigma == sigma
        } }
        return out
    }

    func testPyramidDenoiseCutsNoiseByLargeFactorAndKeepsStep() {
        let w = 128, h = 96, sigma: Float = 1, step: Float = 6
        let low = noisyStep(w: w, h: h, sigma: sigma, step: step, seed: 7)
        let a = LowLightCPU.analyse(low: low, lw: w, lh: h, strength: 1)
        var flatNoise: [Float] = [], leftMean = 0.0, rightMean = 0.0
        for y in 20..<76 { for x in 8..<40 { flatNoise.append(a.denoised[(y * w + x) * 4]); leftMean += Double(a.denoised[(y * w + x) * 4]) } }
        for y in 20..<76 { for x in 88..<120 { rightMean += Double(a.denoised[(y * w + x) * 4]) } }
        let n = Double(56 * 32)
        XCTAssertLessThan(std(flatNoise), 0.3 * Double(sigma), "flat-area noise must drop by >3x")
        XCTAssertGreaterThan((rightMean - leftMean) / n, 0.85 * Double(step), "large step is preserved")
        // Chroma is noise only here: it ends up almost flat.
        var c: [Float] = []
        for y in 20..<76 { for x in 8..<120 { c.append(a.denoised[(y * w + x) * 4 + 1]) } }
        XCTAssertLessThan(std(c), 0.2 * 0.5 * Double(sigma) * Double(LowLightCPU.chromaOverLuma))
        XCTAssertGreaterThanOrEqual(a.gain, 1)
    }

    func testPyramidDenoiseLeavesNoiseFreeImageAlone() {
        let w = 64, h = 64
        var low = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h { for x in 0..<w { low[(y * w + x) * 4] = 1 + Float(x) / 64; low[(y * w + x) * 4 + 3] = 1e-6 } }
        let a = LowLightCPU.analyse(low: low, lw: w, lh: h, strength: 1)
        for i in 0..<(w * h) { XCTAssertEqual(a.denoised[i * 4], low[i * 4], accuracy: 1e-3) }
    }

    // MARK: Recombination

    private func noisyImage(w: Int, h: Int, level: Float, sigma: Float, seed: UInt64) -> RGBAImage {
        var rng = RNG(state: seed)
        var img = RGBAImage(width: w, height: h)
        for i in 0..<(w * h) {
            let l = level + sigma * rng.gaussian()
            img.data[i * 4] = l + 0.3 * sigma * rng.gaussian(); img.data[i * 4 + 1] = l; img.data[i * 4 + 2] = l + 0.3 * sigma * rng.gaussian()
            img.data[i * 4 + 3] = sigma
        }
        return img
    }

    func testZeroStrengthIsIdentity() {
        let img = noisyImage(w: 64, h: 48, level: 0.1, sigma: 0.2, seed: 3)
        XCTAssertEqual(LowLightCPU.run(img, strength: 0).data, img.data)
    }

    func testRecombinationSmoothsHopelessNoiseButKeepsBrightDetail() {
        let w = 160, h = 128
        var img = noisyImage(w: w, h: h, level: 0.05, sigma: 0.5, seed: 11)
        // A bright, well-above-noise 8x8 dot pattern in the right quarter (local SNR 20+).
        for y in 0..<h { for x in 120..<w where ((x / 2) + (y / 2)) % 2 == 0 {
            for c in 0..<3 { img.data[(y * w + x) * 4 + c] += 10 }
        } }
        let out = LowLightCPU.run(img, strength: 1)
        func lumaStd(_ im: RGBAImage, x0: Int, x1: Int) -> Double {
            var v: [Float] = []
            for y in 16..<(h - 16) { for x in x0..<x1 { let i = (y * w + x) * 4; v.append(DenoiseCPU.luma(im.data[i], im.data[i + 1], im.data[i + 2])) } }
            return std(v)
        }
        // The bright dots dominate the 98th percentile, so the exposure multiplier is 1 and values compare directly.
        XCTAssertLessThan(lumaStd(out, x0: 16, x1: 100), 0.25 * lumaStd(img, x0: 16, x1: 100), "hopeless flat noise is smoothed")
        XCTAssertGreaterThan(lumaStd(out, x0: 124, x1: 156), 0.5 * 5, "high-SNR detail keeps most of its +-5 modulation")
        // Sigma (alpha) of smoothed pixels shrinks so the classic stages do not treat smooth data as noisy.
        XCTAssertLessThan(out.data[(64 * w + 50) * 4 + 3], 0.2 * img.data[(64 * w + 50) * 4 + 3])
        // High-SNR pixels keep their sigma.
        XCTAssertGreaterThan(out.data[(64 * w + 140) * 4 + 3], 0.9 * img.data[(64 * w + 140) * 4 + 3])
    }

    func testDarkStackKeepsBlacksDarkAndLitColourWarm() {
        // Left half: dark (negative luma, no colour). Right half: warm lit (luma 0.5, R-Y 0.15, B-Y -0.1). sigma 0.5.
        let w = 256, h = 192
        var rng = RNG(state: 4)
        var img = RGBAImage(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, lit = x >= w / 2
            let Y = (lit ? Float(0.5) : -0.05) + 0.5 * rng.gaussian()
            let c1: Float = lit ? 0.15 : 0, c2: Float = lit ? -0.1 : 0
            img.data[i] = Y + c1; img.data[i + 2] = Y + c2; img.data[i + 1] = Y - 0.5 * (c1 + c2); img.data[i + 3] = 0.5
        } }
        let (raw, lw, lh) = LowLightCPU.blockDown(img)
        let a = LowLightCPU.analyse(low: raw, lw: lw, lh: lh, strength: 1)
        XCTAssertEqual(a.pedestal, 0, "the pedestal is never negative: it would haze the blacks and desaturate the lit areas")
        let out = LowLightCPU.run(img, strength: 1)
        func region(_ im: RGBAImage, _ x0: Int, _ x1: Int) -> (y: Double, c1: Double, c2: Double) {
            var y = 0.0, c1 = 0.0, c2 = 0.0, n = 0.0
            for yy in 8..<(h - 8) { for x in x0..<x1 {
                let i = (yy * w + x) * 4
                let Y = DenoiseCPU.luma(im.data[i], im.data[i + 1], im.data[i + 2])
                y += Double(Y); c1 += Double(im.data[i] - Y); c2 += Double(im.data[i + 2] - Y); n += 1
            } }
            return (y / n, c1 / n, c2 / n)
        }
        let dark = region(out, 16, 112), lit = region(out, 144, 240)
        XCTAssertLessThan(dark.y, 0.0, "blacks are not lifted")
        XCTAssertEqual(dark.c1, 0, accuracy: 0.02)
        XCTAssertEqual(lit.c1, 0.15, accuracy: 0.015, "the lamp colour survives")
        XCTAssertEqual(lit.c2, -0.1, accuracy: 0.015)
    }

    // MARK: Metal parity

    func testMetalMatchesCPUWithLowLightEnabled() async throws {
        guard let ctx = MetalContext.shared else { throw XCTSkip("No Metal device") }
        let w = 256, h = 192
        var rng = RNG(state: 5)
        let idx = CFALayout.positionIndices(pattern: "RGGB")!
        var s = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let q = (y & 1) * 2 + (x & 1)
            let base: Float = 0.002 + (x > w / 2 ? 0.004 : 0) + 0.002 * Float(y) / Float(h)
            let v = q == idx[0] ? 0.8 * base : (q == idx[3] ? 0.6 * base : base)
            s[y * w + x] = v + 0.01 * rng.gaussian()
        } }
        let v = [Float](repeating: 1e-4, count: w * h)
        var pl = RenderPlan.identity(width: w, height: h, pattern: "RGGB")
        pl.gains = SIMD4(Float(30), 30, 30, 30)
        var rp = RenderParams(); rp.lowLight = 0.9
        let gpu = try await MetalRenderer(context: ctx).render(samples: s, variance: v, plan: pl, params: rp)
        let cpu = RenderPipelineCPU.render(samples: s, variance: v, plan: pl, params: rp)
        var maxDiff = 0, sum = 0.0
        for i in 0..<(w * h * 4) {
            let d = abs(Int(gpu.tone.pointer[i]) - Int(cpu.tone.pointer[i])); maxDiff = max(maxDiff, d); sum += Double(d)
        }
        print("[lowlight] Metal vs CPU tone: max diff \(maxDiff), mean \(sum / Double(w * h * 4))")
        XCTAssertLessThan(sum / Double(w * h * 4) / 65535, 0.003)
        XCTAssertLessThan(Double(maxDiff) / 65535, 0.03)
    }

    func testSettingsDecodeWithoutLowLightKeyDefaultsOn() throws {
        var dict = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ProcessingSettings())) as! [String: Any]
        dict.removeValue(forKey: "lowLightDenoise")
        let s = try JSONDecoder().decode(ProcessingSettings.self, from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertTrue(s.lowLightDenoise)
    }
}
