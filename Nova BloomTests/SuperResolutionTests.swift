//
//  SuperResolutionTests.swift
//  Nova BloomTests
//
//  Experimental handheld super-resolution (SuperResolution.swift). Synthetic bursts: a known
//  high-frequency RGB scene is sampled through an RGGB mosaic at sub-pixel shifts (exact analytic
//  evaluation, so there is no interpolation error in the test data). The CPU mirror (`SuperResCPU`,
//  `CPUSuperResolver`) is what is exercised here; one test also compares it with the Metal kernels
//  when a Metal device and the shader library exist.
//

import XCTest
@testable import Nova_Bloom

final class SuperResolutionTests: XCTestCase {

    // MARK: Synthetic scene

    private let size = 96
    private let margin = 12

    /// Colour c (0 R, 1 G, 2 B) of the scene at continuous pixel coordinates: gratings above the
    /// R/B Nyquist frequency of the mosaic (aliased in a single frame), a mid-frequency ripple and a
    /// soft-edged disc.
    private func scene(_ c: Int, _ x: Double, _ y: Double) -> Double {
        let phase = [0.0, 1.3, 2.1][c]
        let tau = 2 * Double.pi
        var v = 0.45
        v += 0.14 * sin(tau * (0.11 * x + 0.07 * y) + phase)
        v += 0.11 * sin(tau * (0.27 * x - 0.21 * y) + 2 * phase)
        v += 0.07 * sin(tau * (0.13 * x + 0.31 * y) + 3 * phase)
        let r = hypot(x - 48, y - 46)
        v += (c == 0 ? 0.12 : (c == 1 ? -0.05 : 0.08)) * tanh((24 - r) / 0.6)
        return v
    }

    private func colourOf(x: Int, y: Int) -> Int { [0, 1, 1, 2][(y & 1) * 2 + (x & 1)] }   // RGGB

    /// Decoded mosaic of the scene seen through a shift of `shift` half-res pixels (reference position
    /// p appears at p + 2 shift), plus optional noise (`sigma`, per site, independent).
    private func mosaic(shift: SIMD2<Float>, sigma: Double = 0, rng: inout LCG, content: ((Int, Double, Double) -> Double)? = nil) -> [Float] {
        let f = content ?? { self.scene($0, $1, $2) }
        var out = [Float](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let c = colourOf(x: x, y: y)
                var v = f(c, Double(x) - 2 * Double(shift.x), Double(y) - 2 * Double(shift.y))
                if sigma > 0 { v += sigma * rng.gaussian() }
                out[y * size + x] = Float(v)
            }
        }
        return out
    }

    private struct LCG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    private func uniformField(_ v: SIMD2<Float>) -> AlignmentField {
        let tile = 8
        let t = (size / 2 + tile - 1) / tile
        return AlignmentField(tileSize: tile, tilesX: t, tilesY: t,
                              vectors: [SIMD2<Float>](repeating: v, count: t * t),
                              confidence: [Float](repeating: 1, count: t * t))
    }

    private func quietNoise() -> MergeNoise {
        MergeNoise(shotS: 1e-6, readVar: [1e-8, 1e-8, 1e-8, 1e-8], gain: 1)
    }

    /// RMS error of colour `c` against the scene over the interior; `at` maps a pixel index to the sample.
    private func rmse(colour c: Int, _ at: (Int) -> Float) -> Double {
        var sum = 0.0, cnt = 0.0
        for y in margin..<(size - margin) {
            for x in margin..<(size - margin) {
                let d = Double(at(y * size + x)) - scene(c, Double(x), Double(y))
                sum += d * d; cnt += 1
            }
        }
        return (sum / cnt).squareRoot()
    }

    // MARK: Tests

    /// Noise-free: the joint demosaic of 12 randomly shifted frames reproduces the scene much better
    /// than the Malvar-He-Cutler demosaic of the reference alone.
    func testJointDemosaicBeatsSingleFrameMHC() {
        var rng = LCG(state: 7)
        let noise = quietNoise()
        let reference = mosaic(shift: .zero, rng: &rng)
        let resolver = CPUSuperResolver(width: size, height: size, pattern: "RGGB")
        resolver.setReference(frame: reference, noise: noise)
        for _ in 0..<11 {
            let v = SIMD2<Float>(Float(rng.uniform() * 2 - 1), Float(rng.uniform() * 2 - 1))
            resolver.add(frame: mosaic(shift: v, rng: &rng), noise: noise, field: uniformField(v), robustness: 3)
        }
        let planes = resolver.finalize()

        let plan = RenderPlan.identity(width: size, height: size, pattern: "RGGB")
        var image = DemosaicCPU.run(samples: reference, variance: [], plan: plan)
        var mhcError = 0.0
        for c in 0..<3 { mhcError += rmse(colour: c) { image.data[$0 * 4 + c] } }
        SuperResolution.blend(&image, with: planes, plan: plan)
        var srError = 0.0
        for c in 0..<3 { srError += rmse(colour: c) { image.data[$0 * 4 + c] } }
        mhcError /= 3; srError /= 3
        print("SR test: MHC rmse \(mhcError), super-resolution rmse \(srError)")
        // The default kernels trade resolution for noise (flat sigma 0.8), so the gain on this noise-free
        // synthetic scene is about 20%, not the theoretical maximum.
        XCTAssertLessThan(srError, 0.9 * mhcError, "super-resolution should beat single-frame MHC")

        // Trusted pixels (the vast majority with 12 frames) come out of the accumulator itself.
        let n = size * size
        var trusted = 0
        for y in margin..<(size - margin) { for x in margin..<(size - margin) where planes.trust[y * size + x] > 0.99 { trusted += 1 } }
        XCTAssertGreaterThan(Double(trusted) / Double((size - 2 * margin) * (size - 2 * margin)), 0.95)
        var accumulatorError = 0.0
        for c in 0..<3 { accumulatorError += rmse(colour: c) { planes.value[c * n + $0] } }
        XCTAssertLessThan(accumulatorError / 3, 0.9 * mhcError)
    }

    /// Same sampling but only the reference: no frame support, so trust is low and the blend keeps
    /// the MHC result (no regression versus the default path).
    func testSingleFrameFallsBackToMHC() {
        var rng = LCG(state: 11)
        let reference = mosaic(shift: .zero, rng: &rng)
        let resolver = CPUSuperResolver(width: size, height: size, pattern: "RGGB")
        resolver.setReference(frame: reference, noise: quietNoise())
        let planes = resolver.finalize()
        let plan = RenderPlan.identity(width: size, height: size, pattern: "RGGB")
        let mhc = DemosaicCPU.run(samples: reference, variance: [], plan: plan)
        var image = mhc
        SuperResolution.blend(&image, with: planes, plan: plan)
        var maxTrust: Float = 0
        for t in planes.trust { maxTrust = max(maxTrust, t) }
        XCTAssertLessThan(maxTrust, 0.15, "a single frame is almost never enough support")
        for i in 0..<(size * size * 4) where i % 4 != 3 { XCTAssertEqual(image.data[i], mhc.data[i], accuracy: 0.06) }
    }

    /// A frame whose content differs (moved object, wrong alignment) must be rejected by the
    /// robustness weight instead of ghosting into the result.
    func testMovingContentIsRejected() {
        var rng = LCG(state: 3)
        let noise = quietNoise()
        let reference = mosaic(shift: .zero, rng: &rng)
        let moved: (Int, Double, Double) -> Double = { c, x, y in
            // The disc has moved 10 px; the rest of the scene is unchanged.
            self.scene(c, x, y) + (hypot(x - 48, y - 46) < 40 ? self.scene(c, x - 10, y) - self.scene(c, x, y) : 0)
        }
        func result(withMoved: Bool, k: Float?) -> SRPlanes {
            var local = LCG(state: 5)
            let resolver = CPUSuperResolver(width: size, height: size, pattern: "RGGB")
            resolver.setReference(frame: reference, noise: noise)
            for _ in 0..<6 {
                let v = SIMD2<Float>(Float(local.uniform() * 2 - 1), Float(local.uniform() * 2 - 1))
                resolver.add(frame: mosaic(shift: v, rng: &local, content: withMoved ? moved : nil), noise: noise,
                             field: uniformField(v), robustness: k)
            }
            return resolver.finalize()
        }
        let n = size * size
        func error(_ p: SRPlanes) -> Double {
            var sum = 0.0, cnt = 0.0
            for y in margin..<(size - margin) { for x in margin..<(size - margin) {
                let i = y * size + x
                for c in 0..<3 {
                    let d = Double(p.value[c * n + i]) - scene(c, Double(x), Double(y))
                    sum += d * d; cnt += 1
                }
            } }
            return (sum / cnt).squareRoot()
        }
        let guarded = error(result(withMoved: true, k: 3))
        let unguarded = error(result(withMoved: true, k: nil))
        print("SR test: moved content rmse guarded \(guarded) unguarded \(unguarded)")
        XCTAssertLessThan(guarded, 0.95 * unguarded)
    }

    /// Flat noisy patch: unbiased, and the reported variance matches the measured one.
    func testNoiseModelAndUnbiasedness() {
        var rng = LCG(state: 21)
        let sigma = 0.02
        let noise = MergeNoise(shotS: 0, readVar: [Float(sigma * sigma), Float(sigma * sigma), Float(sigma * sigma), Float(sigma * sigma)], gain: 1)
        let flat: (Int, Double, Double) -> Double = { _, _, _ in 0.4 }
        let resolver = CPUSuperResolver(width: size, height: size, pattern: "RGGB")
        resolver.setReference(frame: mosaic(shift: .zero, sigma: sigma, rng: &rng, content: flat), noise: noise)
        for _ in 0..<7 {
            let v = SIMD2<Float>(Float(rng.uniform() * 2 - 1), Float(rng.uniform() * 2 - 1))
            resolver.add(frame: mosaic(shift: v, sigma: sigma, rng: &rng, content: flat), noise: noise,
                         field: uniformField(v), robustness: 3)
        }
        let p = resolver.finalize()
        let n = size * size
        var sum = 0.0, sum2 = 0.0, cnt = 0.0, reported = 0.0
        for y in margin..<(size - margin) { for x in margin..<(size - margin) {
            let i = y * size + x
            let d = Double(p.value[n + i]) - 0.4          // green plane
            sum += d; sum2 += d * d; cnt += 1
            reported += Double(p.variance[n + i])
        } }
        let mean = sum / cnt, measured = sum2 / cnt - mean * mean, predicted = reported / cnt
        print("SR test: flat patch mean error \(mean), variance measured \(measured) predicted \(predicted)")
        XCTAssertEqual(mean, 0, accuracy: 0.002)
        XCTAssertEqual(measured / predicted, 1, accuracy: 0.35)
        XCTAssertLessThan(measured, sigma * sigma / 4, "8 frames must reduce the variance well below one sample's")
    }

    /// Decode mirror: hot pixels and clipped samples are skipped (invalid), others get black level,
    /// gain and vignette gain.
    func testDecodeSkipsHotAndClippedAndAppliesVignette() {
        let info = BayerFrameInfo(bufferWidth: 4, bufferHeight: 4, cropX: 0, cropY: 0, activeWidth: 4, activeHeight: 4,
                                  pattern: "RGGB", blackLevel: 100, whiteLevel: 1100, iso: 100, exposure: 0.1,
                                  photoTimestamp: 0, asShotNeutral: [0.5, 1, 0.4], colorMatrix1: [], colorMatrix2: [],
                                  noiseS: 5e-4, noiseO: 1e-6)
        var buf = [UInt16](repeating: 600, count: 16)
        buf[5] = 1100            // clipped
        buf[10] = 900            // hot (listed below)
        let params = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
        let noise = MergeNoise.make(info: info, calibration: nil, gain: 1)
        let hot = HotPixelMask(indices: [10], width: 4, height: 4)
        let vig = SRVignette(VignetteRadial(k: [0.5, 0, 0, 0, 0], cx: 0.5, cy: 0.5, strength: 1), width: 4, height: 4)
        let out = buf.withUnsafeBufferPointer {
            SuperResCPU.decode(cfa: $0, info: info, params: params, noise: noise, hotPixels: hot, vignette: vig)
        }
        XCTAssertLessThan(out[5], SuperResCPU.invalidThreshold)
        XCTAssertLessThan(out[10], SuperResCPU.invalidThreshold)
        let g = Float(VignetteRadial(k: [0.5, 0, 0, 0, 0], cx: 0.5, cy: 0.5).gain(x: 0.5, y: 0.5, width: 4, height: 4))
        XCTAssertEqual(out[0], 0.5 * g, accuracy: 1e-4)
        XCTAssertGreaterThan(g, 1.2)
    }

    /// The Metal kernels agree with the CPU mirror on the same synthetic burst (skipped without Metal).
    func testMetalMatchesCPU() async throws {
        guard let ctx = MetalContext.shared else { throw XCTSkip("no Metal device / shader library") }
        let info = BayerFrameInfo(bufferWidth: size, bufferHeight: size, cropX: 0, cropY: 0, activeWidth: size, activeHeight: size,
                                  pattern: "RGGB", blackLevel: 100, whiteLevel: 1100, iso: 100, exposure: 0.1,
                                  photoTimestamp: 0, asShotNeutral: [0.5, 1, 0.4], colorMatrix1: [], colorMatrix2: [],
                                  noiseS: 5e-4, noiseO: 1e-6)
        var rng = LCG(state: 99)
        let params = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
        let noise = MergeNoise.make(info: info, calibration: nil, gain: 1)
        func raw(_ shift: SIMD2<Float>) -> [UInt16] {
            mosaic(shift: shift, sigma: 0.004, rng: &rng).map { UInt16(max(0, min(1099, 100 + 1000 * Double($0)))) }
        }
        let metal = MetalSuperResolver(context: ctx, calibration: nil, vignette: nil)
        let cpu = CPUSuperResolver(width: size, height: size, pattern: "RGGB", whiteBalance: srWhiteBalance(info))
        let refRaw = raw(.zero)
        try await metal.setReference(cfa: refRaw.withUnsafeBytes { Data($0) }, info: info)
        cpu.setReference(frame: refRaw.withUnsafeBufferPointer {
            SuperResCPU.decode(cfa: $0, info: info, params: params, noise: noise, hotPixels: nil, vignette: .none)
        }, noise: noise)
        for _ in 0..<4 {
            let v = SIMD2<Float>(Float(rng.uniform() * 2 - 1), Float(rng.uniform() * 2 - 1))
            let r = raw(v)
            try await metal.add(cfa: r.withUnsafeBytes { Data($0) }, info: info, gain: 1, field: uniformField(v), robustness: 3)
            cpu.add(frame: r.withUnsafeBufferPointer {
                SuperResCPU.decode(cfa: $0, info: info, params: params, noise: noise, hotPixels: nil, vignette: .none)
            }, noise: noise, field: uniformField(v), robustness: 3)
        }
        let g = try await metal.finalize().planes()
        let c = cpu.finalize()
        var maxDiff: Float = 0
        for i in 0..<c.value.count where c.trust[i] > 0.5 { maxDiff = max(maxDiff, abs(g.value[i] - c.value[i])) }
        XCTAssertLessThan(maxDiff, 2e-3)
        var trustDiff: Float = 0
        for i in 0..<c.trust.count { trustDiff = max(trustDiff, abs(g.trust[i] - c.trust[i])) }
        XCTAssertLessThan(trustDiff, 0.05)
    }
}
