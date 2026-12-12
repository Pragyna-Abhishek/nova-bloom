//
//  BayerStackTests.swift
//  Nova BloomTests
//
//  Phases 3-5: raw decode, full-resolution robust merge, color math. These exercise the pure-Swift
//  reference implementation that the Metal kernels mirror.
//

import XCTest
@testable import Nova_Bloom

final class BayerStackTests: XCTestCase {

    // MARK: Helpers

    private func makeInfo(pattern: String = "RGGB", bufW: Int = 12, bufH: Int = 8, cropX: Int = 0, cropY: Int = 0,
                          activeW: Int? = nil, activeH: Int? = nil,
                          black: Double = 100, white: Double = 1100,
                          iso: Double = 100, exposure: Double = 0.1,
                          s: Double? = 5.39e-4, o: Double? = 1.31e-6) -> BayerFrameInfo {
        BayerFrameInfo(bufferWidth: bufW, bufferHeight: bufH, cropX: cropX, cropY: cropY,
                       activeWidth: activeW ?? bufW, activeHeight: activeH ?? bufH,
                       pattern: pattern, blackLevel: black, whiteLevel: white,
                       iso: iso, exposure: exposure, photoTimestamp: 0,
                       asShotNeutral: [0.484, 1, 0.385], colorMatrix1: [], colorMatrix2: [],
                       noiseS: s, noiseO: o)
    }

    /// Fills a buffer where each CFA site holds a value identifying its channel: R=1xx, G1=2xx, ...
    private func channelCodedBuffer(info: BayerFrameInfo) -> [UInt16] {
        var buf = [UInt16](repeating: 0, count: info.bufferWidth * info.bufferHeight)
        let offsets = CFALayout.offsets(pattern: info.pattern)!
        for y in 0..<info.bufferHeight {
            for x in 0..<info.bufferWidth {
                let c = offsets.firstIndex { $0.x == (x & 1) && $0.y == (y & 1) }!
                buf[y * info.bufferWidth + x] = UInt16(1000 * (c + 1) + (y * info.bufferWidth + x) % 7)
            }
        }
        return buf
    }

    private struct LCG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double {
            (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform())
        }
    }

    private func mean(_ a: [Float]) -> Double { a.reduce(0.0) { $0 + Double($1) } / Double(max(1, a.count)) }
    private func std(_ a: [Float]) -> Double {
        let m = mean(a)
        return (a.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) } / Double(max(1, a.count))).squareRoot()
    }

    /// Merge noise for tests: gain 1, DNG-style S and O.
    private func noise(s: Double = 5.39e-4, o: Double = 1.31e-6, gain: Double = 1) -> MergeNoise {
        MergeNoise.make(info: makeInfo(s: s, o: o), calibration: nil, gain: gain)
    }

    private func merge(reference: [Float], frames: [[Float]], width: Int, height: Int, pattern: String = "RGGB",
                       noise: MergeNoise, fields: [AlignmentField?]? = nil, k: Float? = 3) -> MergedCFA {
        let acc = CPUFullResAccumulator(width: width, height: height, pattern: pattern)
        acc.setReference(frame: reference, noise: noise)
        for (i, f) in frames.enumerated() {
            acc.add(frame: f, noise: noise, field: fields?[i], robustness: k)
        }
        return acc.finalize(pattern: pattern)
    }

    // MARK: CFA layout

    func testPatternOffsets() {
        func idx(_ p: String) -> [Int] { CFALayout.positionIndices(pattern: p)! }  // R, G1, G2, B as y*2+x
        XCTAssertEqual(idx("RGGB"), [0, 1, 2, 3])
        XCTAssertEqual(idx("BGGR"), [3, 2, 1, 0])
        XCTAssertEqual(idx("GRBG"), [1, 0, 3, 2])
        XCTAssertEqual(idx("GBRG"), [2, 3, 0, 1])
        XCTAssertNil(CFALayout.offsets(pattern: "RRGB"))
        XCTAssertEqual(CFALayout.channelOfPosition(pattern: "BGGR")!, [3, 2, 1, 0])
    }

    // MARK: Decode

    func testDecodeFullExactValuesAllPatterns() {
        for pattern in ["RGGB", "BGGR", "GRBG", "GBRG"] {
            let info = makeInfo(pattern: pattern)
            let buf = channelCodedBuffer(info: info)
            let params = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
            let full = buf.withUnsafeBufferPointer { BayerCPU.decodeFull(cfa: $0, info: info, params: params) }
            XCTAssertEqual(full.count, 12 * 8)
            // Every site must decode from a source coded with its own channel (r = (v-100)/1000).
            let chan = CFALayout.channelOfPosition(pattern: pattern)!
            for y in 0..<8 {
                for x in 0..<12 {
                    let v = Double(full[y * 12 + x]) * 1000 + 100
                    XCTAssertEqual(Int(v / 1000), chan[(y & 1) * 2 + (x & 1)] + 1, "pattern \(pattern) site \(x),\(y)")
                }
            }
        }
    }

    func testDecodeBlackWhiteGainAndNoClipping() {
        let info = makeInfo(bufW: 2, bufH: 2, black: 100, white: 1100)
        let buf: [UInt16] = [600, 100, 50, 1100]
        let params = BayerDecodeParams.make(info: info, calibration: nil, gain: 4)
        let p = buf.withUnsafeBufferPointer { BayerCPU.decodeFull(cfa: $0, info: info, params: params) }
        XCTAssertEqual(Double(p[0]), 0.5 * 4, accuracy: 1e-6)
        XCTAssertEqual(Double(p[1]), 0, accuracy: 1e-6)
        XCTAssertEqual(Double(p[2]), -0.05 * 4, accuracy: 1e-6)    // not clamped
        XCTAssertEqual(Double(p[3]), 1.0 * 4, accuracy: 1e-6)
    }

    func testDecodeCropOffset() {
        var info = makeInfo(pattern: "RGGB", bufW: 6, bufH: 4)
        info.cropX = 2; info.cropY = 2; info.activeWidth = 4; info.activeHeight = 2
        var buf = [UInt16](repeating: 0, count: 24)
        buf[2 * 6 + 2] = 600       // first active site (0,0)
        buf[2 * 6 + 4] = 1100      // active site (2,0)
        let p = buf.withUnsafeBufferPointer { BayerCPU.decodeFull(cfa: $0, info: info, params: .make(info: info, calibration: nil, gain: 1)) }
        XCTAssertEqual(p.count, 8)
        XCTAssertEqual(Double(p[0]), 0.5, accuracy: 1e-6)
        XCTAssertEqual(Double(p[2]), 1.0, accuracy: 1e-6)
    }

    func testHotPixelRepair() {
        let info = makeInfo(pattern: "RGGB", bufW: 8, bufH: 8)
        var buf = [UInt16](repeating: 600, count: 64)
        let hotIndex = 2 * 8 + 4
        buf[hotIndex] = 4000
        let mask = HotPixelMask(indices: [hotIndex], width: 8, height: 8)
        let params = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
        let fixed = buf.withUnsafeBufferPointer { BayerCPU.decodeFull(cfa: $0, info: info, params: params, hotPixels: mask) }
        let raw = buf.withUnsafeBufferPointer { BayerCPU.decodeFull(cfa: $0, info: info, params: params) }
        XCTAssertEqual(Double(fixed[hotIndex]), 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(Double(raw[hotIndex]), 3)
    }

    func testExposureGain() {
        let ref = makeInfo(iso: 100, exposure: 0.1)
        let b = makeInfo(iso: 200, exposure: 0.1)
        XCTAssertEqual((ref.exposure * ref.iso) / (b.exposure * b.iso), 0.5, accuracy: 1e-12)
        let n = MergeNoise.make(info: b, calibration: nil, gain: 0.5)
        XCTAssertEqual(Double(n.satThreshold), 0.49, accuracy: 1e-6)
    }

    // MARK: Merge: noise

    /// Static stack of N Poisson-Gaussian frames at full resolution: merged sigma ~ sigma / sqrt(N),
    /// the reported variance matches the measured one, and the outlier test doesn't hurt statics.
    func testStaticMergeSigmaScalesWithSqrtN() {
        let s = 5.39e-4, o = 1.31e-6
        let width = 64, height = 64
        let signal = 0.02
        let sigma = (s * signal + o).squareRoot()
        var rng = LCG(state: 42)
        for n in [4, 16] {
            for k in [Float?.none, 3.0] {
                var frames: [[Float]] = []
                for _ in 0..<n { frames.append((0..<width * height).map { _ in Float(signal + sigma * rng.gaussian()) }) }
                let m = merge(reference: frames[0], frames: Array(frames.dropFirst()), width: width, height: height,
                              noise: noise(s: s, o: o), k: k)
                let expected = sigma / Double(n).squareRoot()
                XCTAssertEqual(std(m.samples) / expected, 1.0, accuracy: 0.15, "N=\(n) k=\(String(describing: k))")
                XCTAssertEqual(std(frames[0]) / sigma, 1.0, accuracy: 0.1)
                // Reported variance agrees with the measured one (model signal estimate is noisy: 15%).
                XCTAssertEqual(mean(m.variance) / (expected * expected), 1.0, accuracy: 0.15)
                XCTAssertEqual(Double(m.meanEffectiveN) / Double(n), 1.0, accuracy: 0.1)
                XCTAssertEqual(m.framesMerged, n)
                XCTAssertEqual(mean(m.samples), signal, accuracy: 3 * expected / Double(m.samples.count).squareRoot() + 2e-5)
            }
        }
    }

    func testSingleFrameMergeIsTheDecodedFrame() {
        let width = 8, height = 8
        let frame = (0..<width * height).map { Float($0) * 0.001 + 0.01 }
        let nz = noise()
        let m = merge(reference: frame, frames: [], width: width, height: height, noise: nz)
        XCTAssertEqual(m.samples, frame)
        XCTAssertEqual(Double(m.meanEffectiveN), 1.0, accuracy: 1e-5)
        for (i, v) in m.variance.enumerated() {
            let c = CFALayout.channelOfPosition(pattern: "RGGB")![((i / width) & 1) * 2 + ((i % width) & 1)]
            XCTAssertEqual(Double(v), Double(nz.variance(signal: frame[i], channel: c)), accuracy: 1e-9)
        }
    }

    func testMergedVarianceFormula() {
        // Read-noise-only model: two equal-variance frames give variance O/2; confidence 0.5 gives
        // (a^2 / v) sum over (a / v)^2 = (1 + 0.25) / 2.25 * O.
        let o = 1e-4
        let nz = noise(s: 0, o: o)
        let ref: [Float] = [0.2, 0.2, 0.2, 0.2], other: [Float] = [0.2, 0.2, 0.2, 0.2]
        let m = merge(reference: ref, frames: [other], width: 2, height: 2, noise: nz, k: nil)
        XCTAssertEqual(Double(m.variance[0]), o / 2, accuracy: 1e-9)
        var field = AlignmentField.identity(width: 2, height: 2, tileSize: 1)
        for i in 0..<field.confidence.count { field.confidence[i] = 0.5 }
        let mc = merge(reference: ref, frames: [other], width: 2, height: 2, noise: nz, fields: [field], k: nil)
        XCTAssertEqual(Double(mc.variance[0]), o * 1.25 / 2.25, accuracy: 1e-9)
    }

    func testInverseVarianceWeightsPreferLowerNoiseFrame() {
        // Same signal, frame B declared 100x noisier: the mean is pulled to frame A (the reference).
        let ref: [Float] = [0.10, 0.10, 0.10, 0.10], b: [Float] = [0.12, 0.12, 0.12, 0.12]
        let acc = CPUFullResAccumulator(width: 2, height: 2, pattern: "RGGB")
        acc.setReference(frame: ref, noise: noise(s: 1e-4, o: 1e-6))
        acc.add(frame: b, noise: noise(s: 1e-2, o: 1e-4), field: nil, robustness: nil)
        let m = acc.finalize(pattern: "RGGB")
        XCTAssertLessThan(Double(m.samples[0]), 0.1005)
        XCTAssertLessThan(Double(m.meanEffectiveN), 1.1)
    }

    func testAlignmentConfidenceScalesWeight() {
        let nz = noise(s: 0, o: 1e-4)
        let ref = [Float](repeating: 0.1, count: 16), other = [Float](repeating: 0.2, count: 16)
        var half = AlignmentField.identity(width: 4, height: 4, tileSize: 2)
        for i in 0..<half.confidence.count { half.confidence[i] = 0.5 }
        let m = merge(reference: ref, frames: [other], width: 4, height: 4, noise: nz, fields: [half], k: nil)
        XCTAssertEqual(Double(m.samples[5]), (0.1 + 0.5 * 0.2) / 1.5, accuracy: 1e-6)
        var zero = half
        for i in 0..<zero.confidence.count { zero.confidence[i] = 0 }
        let mz = merge(reference: ref, frames: [other], width: 4, height: 4, noise: nz, fields: [zero], k: nil)
        XCTAssertEqual(mz.samples, ref)
    }

    // MARK: Merge: saturation

    func testSaturationHandling() {
        let nz = noise()                      // satThreshold 0.98
        let good = [Float](repeating: 0.30, count: 16), clipped = [Float](repeating: 1.0, count: 16)
        // A clipped frame contributes nothing.
        var m = merge(reference: good, frames: [clipped], width: 4, height: 4, noise: nz, k: nil)
        for v in m.samples { XCTAssertEqual(Double(v), 0.30, accuracy: 1e-6) }
        XCTAssertEqual(Double(m.meanEffectiveN), 1.0, accuracy: 1e-5)
        // Clipped reference but a good second frame: the good frame wins.
        m = merge(reference: clipped, frames: [good], width: 4, height: 4, noise: nz, k: 3)
        for v in m.samples { XCTAssertEqual(Double(v), 0.30, accuracy: 1e-6) }
        // Clipped everywhere: falls back to the reference value (not black, not NaN).
        m = merge(reference: clipped, frames: [clipped, clipped], width: 4, height: 4, noise: nz, k: 3)
        for v in m.samples { XCTAssertEqual(Double(v), 1.0, accuracy: 1e-6) }
        for v in m.variance { XCTAssertTrue(v.isFinite && v > 0) }
        // Mixed: only one site clipped in the second frame.
        var partial = good; partial[5] = 1.0
        m = merge(reference: good, frames: [partial], width: 4, height: 4, noise: nz, k: nil)
        XCTAssertEqual(Double(m.samples[5]), 0.30, accuracy: 1e-6)
        XCTAssertGreaterThan(Double(m.variance[5]), Double(m.variance[4]) * 1.5)   // one frame there, two elsewhere
        // Exposure-scaled frame: its clip threshold scales with gain (0.98 * 0.5).
        let half = noise(gain: 0.5)
        let accE = CPUFullResAccumulator(width: 4, height: 4, pattern: "RGGB")
        accE.setReference(frame: good, noise: nz)
        accE.add(frame: [Float](repeating: 0.6, count: 16), noise: half, field: nil, robustness: nil)  // 0.6 >= 0.49: clipped
        for v in accE.finalize(pattern: "RGGB").samples { XCTAssertEqual(Double(v), 0.30, accuracy: 1e-6) }
    }

    // MARK: Merge: alignment sampling

    func testSamplingStaysOnTheSameColourLattice() {
        // Each CFA colour holds a distinct constant. Any alignment vector (including fractional) must
        // leave every colour untouched: no cross-colour contamination.
        let w = 16, h = 16
        let values: [Float] = [0.1, 0.4, 0.6, 0.9]          // by position y*2+x (RGGB: R,G1,G2,B)
        let frame = (0..<w * h).map { values[(($0 / w) & 1) * 2 + (($0 % w) & 1)] }
        var field = AlignmentField.identity(width: w / 2, height: h / 2, tileSize: 4)
        for i in 0..<field.vectors.count { field.vectors[i] = SIMD2<Float>(0.5, -0.25) }
        let nz = noise()
        let m = merge(reference: frame, frames: [frame], width: w, height: h, noise: nz, fields: [field], k: nil)
        for i in 0..<(w * h) { XCTAssertEqual(Double(m.samples[i]), Double(frame[i]), accuracy: 1e-6) }
    }

    func testIntegerHalfResVectorReproducesShiftedFrameExactly() {
        let w = 32, h = 32
        var rng = LCG(state: 7)
        let scene = (0..<w * h).map { _ in Float(0.05 + 0.2 * rng.uniform()) }
        let v = SIMD2<Float>(2, 1)              // half-res px = 4 and 2 full-res px
        // moving(p + 2v) = ref(p)
        var moving = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let sx = x - 4, sy = y - 2
            moving[y * w + x] = (sx >= 0 && sy >= 0) ? scene[sy * w + sx] : 0
        } }
        var field = AlignmentField.identity(width: w / 2, height: h / 2, tileSize: 4)
        for i in 0..<field.vectors.count { field.vectors[i] = v }
        let m = merge(reference: scene, frames: [moving], width: w, height: h, noise: noise(), fields: [field], k: nil)
        // Where the moving frame has data the 2-frame merge is the same sample twice.
        for y in 0..<(h - 2) { for x in 0..<(w - 4) {
            XCTAssertEqual(Double(m.samples[y * w + x]), Double(scene[y * w + x]), accuracy: 1e-6)
        } }
    }

    func testSubpixelShiftLandsWithinHalfPixel() {
        // Smooth gradient scene S(X,Y) = 0.05 + 0.002 X + 0.001 Y. Frame shifted by a true displacement
        // (full-res px) is corrected by the matching half-res vector; the residual against the reference,
        // converted to pixels through the gradient, must be < 0.5 px (it is ~0 for a linear scene).
        let w = 64, h = 64
        func scene(_ x: Double, _ y: Double) -> Float { Float(0.05 + 0.002 * x + 0.001 * y) }
        for shift in [(0.0, 0.0), (1.0, 0.0), (2.0, 4.0), (1.0, 3.0), (-3.0, 2.0)] {      // full-res px, even/odd mix
            let (dx, dy) = shift
            let ref = (0..<w * h).map { scene(Double($0 % w), Double($0 / w)) }
            let moving = (0..<w * h).map { scene(Double($0 % w) - dx, Double($0 / w) - dy) }   // moving(p + d) = ref(p)
            var field = AlignmentField.identity(width: w / 2, height: h / 2, tileSize: 8)
            for i in 0..<field.vectors.count { field.vectors[i] = SIMD2<Float>(Float(dx / 2), Float(dy / 2)) }
            // Merge only the aligned frame (weight reference out by checking the warp directly).
            let warped = BayerMerge.warp(frame: moving, width: w, height: h, field: field, satThreshold: 10)
            var worst = 0.0
            for y in 8..<(h - 8) { for x in 8..<(w - 8) {
                let err = abs(Double(warped[y * w + x] - ref[y * w + x])) / 0.002   // px along x gradient
                worst = max(worst, err)
            } }
            XCTAssertLessThan(worst, 0.5, "shift \(shift)")
            XCTAssertLessThan(worst, 1e-3, "linear scene should be exact for \(shift)")
        }
    }

    func testSubpixelShiftOnSmoothNonlinearScene() {
        // A curved scene (period ~40 px) shifted by fractional half-res vectors: the same-colour
        // bilinear sample has a small interpolation error, far below 0.5 px of scene motion.
        let w = 96, h = 96
        func scene(_ x: Double, _ y: Double) -> Double { 0.3 + 0.2 * sin(x * 2 * Double.pi / 40) * cos(y * 2 * Double.pi / 52) }
        for (vx, vy) in [(0.5, 0.0), (0.25, -0.75), (1.3, 0.6), (-0.4, 1.5)] {
            let ref = (0..<w * h).map { Float(scene(Double($0 % w), Double($0 / w))) }
            // moving(q) = S(q - 2v): ref p <-> moving p + 2v (full-res px)
            let moving = (0..<w * h).map { Float(scene(Double($0 % w) - 2 * vx, Double($0 / w) - 2 * vy)) }
            var field = AlignmentField.identity(width: w / 2, height: h / 2, tileSize: 8)
            for i in 0..<field.vectors.count { field.vectors[i] = SIMD2<Float>(Float(vx), Float(vy)) }
            let warped = BayerMerge.warp(frame: moving, width: w, height: h, field: field, satThreshold: 10)
            var worstValue = 0.0
            for y in 12..<(h - 12) { for x in 12..<(w - 12) {
                worstValue = max(worstValue, abs(Double(warped[y * w + x] - ref[y * w + x])))
            } }
            // Max scene gradient is 0.2 * 2 pi / 40 = 0.0314 per px: value error / gradient = px error.
            XCTAssertLessThan(worstValue / 0.0314, 0.5, "v=(\(vx), \(vy))")
        }
    }

    func testFieldBilinearInterpolationAcrossTiles() {
        var f = AlignmentField.identity(width: 8, height: 4, tileSize: 4)   // 2x1 tiles, centres at x=2 and 6
        f.vectors = [SIMD2<Float>(0, 0), SIMD2<Float>(4, 0)]
        let s = f.sample(x: 3, y: 0)
        XCTAssertEqual(Double(s.vector.x), 1.5 + 0.0, accuracy: 1e-5)
        XCTAssertEqual(Double(f.sample(x: 0, y: 0).vector.x), 0, accuracy: 1e-6)
        XCTAssertEqual(Double(f.sample(x: 7, y: 0).vector.x), 4, accuracy: 1e-6)
    }

    // MARK: Merge: outlier rejection

    func testOutlierWeightFalloff() {
        XCTAssertEqual(Double(BayerMerge.outlierWeight(rmsZ: 1, k: 3)), 1)
        XCTAssertEqual(Double(BayerMerge.outlierWeight(rmsZ: 3, k: 3)), 1)
        XCTAssertEqual(Double(BayerMerge.outlierWeight(rmsZ: 6, k: 3)), 0)
        XCTAssertEqual(Double(BayerMerge.outlierWeight(rmsZ: 4.5, k: 3)), 0.5, accuracy: 1e-6)
        var last: Float = 2
        for i in 0...120 { let w = BayerMerge.outlierWeight(rmsZ: Float(i) / 10, k: 3); XCTAssertLessThanOrEqual(w, last); last = w }
    }

    /// A bright patch moves between frames over a static noisy background. With rejection the
    /// patch leaves no ghost in the merged frame; without it the ghost is clearly there. Static
    /// regions stay equal to the plain mean.
    func testMovingPatchIsRejectedAndStaticRegionKeepsMean() {
        let w = 96, h = 96, n = 8
        let s = 5.39e-4, o = 1.31e-6
        let background = 0.05, amplitude = 0.4
        let sigma = (s * background + o).squareRoot()
        var rng = LCG(state: 99)
        func truth(patchX: Int) -> [Float] {
            var img = [Float](repeating: Float(background), count: w * h)
            for y in 40..<56 { for x in patchX..<(patchX + 16) { img[y * w + x] += Float(amplitude) } }
            return img
        }
        // Frame i has the patch at x = 4 + 10 i (reference = frame 0 at x = 4); patches of different
        // frames overlap neither the reference patch nor (mostly) each other.
        var frames: [[Float]] = []
        for i in 0..<n {
            frames.append(truth(patchX: 4 + 10 * i).map { Float(Double($0) + sigma * rng.gaussian()) })
        }
        let nz = noise(s: s, o: o)
        let robust = merge(reference: frames[0], frames: Array(frames.dropFirst()), width: w, height: h, noise: nz, k: 3)
        let plain = merge(reference: frames[0], frames: Array(frames.dropFirst()), width: w, height: h, noise: nz, k: nil)

        // Ghost region: rows 40..<56, columns where a non-reference frame has the patch but the reference
        // does not (x >= 24). Truth there is the background.
        var ghostRobust = 0.0, ghostPlain = 0.0, count = 0.0
        for y in 42..<54 { for x in 26..<(4 + 10 * (n - 1) + 14) where x < w {
            let er = Double(robust.samples[y * w + x]) - background
            let ep = Double(plain.samples[y * w + x]) - background
            ghostRobust += er * er; ghostPlain += ep * ep; count += 1
        } }
        let rmsRobust = (ghostRobust / count).squareRoot(), rmsPlain = (ghostPlain / count).squareRoot()
        let mergedSigma = sigma / Double(n).squareRoot()
        XCTAssertGreaterThan(rmsPlain, 0.03)                  // the ghost is real: ~ amplitude / N
        XCTAssertLessThan(rmsRobust, 2.5 * sigma / 2)         // within noise of ~4 frames (rejected frames drop out)
        XCTAssertLessThan(rmsRobust, 0.25 * rmsPlain)
        _ = mergedSigma

        // The reference patch itself is preserved (nothing else covers it).
        for y in 44..<52 { for x in 6..<18 {
            XCTAssertEqual(Double(robust.samples[y * w + x]), background + amplitude, accuracy: 5 * sigma)
        } }

        // Static region far from every patch: robust merge equals the plain mean to a small fraction of sigma.
        var diff = 0.0, c = 0.0
        for y in 0..<30 { for x in 0..<w {
            let d = Double(robust.samples[y * w + x] - plain.samples[y * w + x]); diff += d * d; c += 1
        } }
        XCTAssertLessThan((diff / c).squareRoot(), 0.1 * mergedSigma)
    }

    /// The pooled outlier statistic is the larger of the 5x5 and 3x3 means: a 2-site displaced contour is not
    /// diluted by agreeing neighbours, while noise-only maps (z^2 ~ 1) keep full weight.
    func testPooledOutlierWeightIsNotDilutedAtThinDisplacedContours() {
        let w = 21, h = 21
        var z2 = [Float](repeating: 1, count: w * h)
        for y in 0..<h { for x in 10..<12 { z2[y * w + x] = 25 } }   // a 2-column strip that disagrees
        let k: Float = 3
        func oldWeight(x: Int, y: Int) -> Float {
            var sum: Float = 0, n: Float = 0
            for yy in (y - 2)...(y + 2) { for xx in (x - 2)...(x + 2) { sum += z2[yy * w + xx]; n += 1 } }
            return BayerMerge.outlierWeight(rmsZ: (sum / n).squareRoot(), k: k)
        }
        let x = 10, y = 10
        let new = BayerMerge.pooledOutlierWeight(z2: z2, width: w, height: h, x: x, y: y, k: k)
        XCTAssertLessThan(new, oldWeight(x: x, y: y) - 0.2)
        XCTAssertLessThan(new, 0.8)
        // Far from the strip and for pure noise nothing changes.
        XCTAssertEqual(Double(BayerMerge.pooledOutlierWeight(z2: z2, width: w, height: h, x: 3, y: 10, k: k)), 1)
        let noiseOnly = [Float](repeating: 1.3, count: w * h)
        XCTAssertEqual(Double(BayerMerge.pooledOutlierWeight(z2: noiseOnly, width: w, height: h, x: 10, y: 10, k: k)), 1)
    }

    /// N good frames plus one frame whose edge sits 2 sites away (one half-res step): the merged edge must not
    /// grow a second step of 1/N of the contrast at the displaced columns.
    func testShiftedEdgeFrameDoesNotLeaveSecondEdge() {
        let w = 64, h = 32, n = 12
        let s = 5.39e-4, o = 1.31e-6
        let low = 0.20, high = 0.28
        let sigma = (s * low + o).squareRoot()
        var rng = LCG(state: 7)
        func scene(edgeX: Int) -> [Float] {
            var img = [Float](repeating: Float(low), count: w * h)
            for y in 0..<h { for x in edgeX..<w { img[y * w + x] = Float(high) } }
            return img
        }
        func noisy(_ img: [Float]) -> [Float] { img.map { Float(Double($0) + sigma * rng.gaussian()) } }
        var frames = (0..<n).map { _ in noisy(scene(edgeX: 32)) }
        frames.append(noisy(scene(edgeX: 36)))   // shifted by 4 sites; columns 32...35 disagree
        let nz = noise(s: s, o: o)
        let robust = merge(reference: frames[0], frames: Array(frames.dropFirst()), width: w, height: h, noise: nz, k: 3)
        let plain = merge(reference: frames[0], frames: Array(frames.dropFirst()), width: w, height: h, noise: nz, k: nil)
        // Mean error over the disagreeing columns (truth = high there) against the bias the bad frame adds.
        func bias(_ m: MergedCFA) -> Double {
            var e = 0.0, c = 0.0
            for y in 4..<(h - 4) { for x in 32..<36 { e += Double(m.samples[y * w + x]) - high; c += 1 } }
            return e / c
        }
        let plainBias = bias(plain), robustBias = bias(robust)
        XCTAssertLessThan(plainBias, -0.004)                         // ~ -(high-low)/(N+1): the doubled edge
        XCTAssertGreaterThan(robustBias, plainBias * 0.5)            // rejection removes at least half of it
    }

    // MARK: Half-res view

    func testHalfResPlanesPickEachCFASite() {
        let w = 4, h = 4
        let samples = (0..<w * h).map { Float($0) }
        let merged = MergedCFA(width: w, height: h, pattern: "BGGR", samples: samples,
                               variance: samples, meanEffectiveN: 1, framesMerged: 1)
        let half = merged.halfResPlanes()!
        XCTAssertEqual(half.width, 2); XCTAssertEqual(half.height, 2)
        // BGGR: R at (1,1), G1 (green on the red row) at (0,1), G2 at (1,0), B at (0,0).
        XCTAssertEqual(Array(half.planes[0..<4]), [5, 4, 1, 0])
        XCTAssertEqual(Array(half.planes[4..<8]), [7, 6, 3, 2])
    }

    // MARK: Color

    func testCameraToSRGBMapsNeutralToWhite() {
        // A plausible XYZ(D65) -> camera matrix.
        let cm: [Double] = [0.8, 0.15, 0.05,
                            0.25, 0.9, -0.1,
                            0.05, -0.2, 0.9]
        let xyzWhite = ColorMath.srgbToXYZ.apply([1, 1, 1])
        let neutral = Mat3(m: cm).apply(xyzWhite)
        let nn = neutral.map { $0 / neutral[1] }
        let wb = ColorMath.whiteBalanceGains(asShotNeutral: nn)
        let m = ColorMath.cameraToLinearSRGB(colorMatrix: cm)
        let rgb = m.apply([nn[0] * wb[0], nn[1] * wb[1], nn[2] * wb[2]])
        for v in rgb { XCTAssertEqual(v, 1.0, accuracy: 1e-9) }
        // Rows of the final matrix sum to 1 (white preserving).
        for s in m.rowSums { XCTAssertEqual(s, 1.0, accuracy: 1e-9) }
        XCTAssertEqual(ColorMath.cameraToLinearSRGB(colorMatrix: []), .identity)
    }

    func testCameraMatrixRoundTripForSaturatedColor() {
        // A camera colour produced from a known sRGB value by the same matrix recovers it.
        let cm: [Double] = [0.7, 0.2, 0.1, 0.2, 0.8, 0.0, 0.0, -0.1, 0.9]
        var camFromSRGB = Mat3(m: cm) * ColorMath.srgbToXYZ
        let sums = camFromSRGB.rowSums
        for i in 0..<3 { for j in 0..<3 { camFromSRGB.m[i * 3 + j] /= sums[i] } }
        let srgb = [0.8, 0.3, 0.1]
        let cam = camFromSRGB.apply(srgb)
        let back = ColorMath.cameraToLinearSRGB(colorMatrix: cm).apply(cam)
        for i in 0..<3 { XCTAssertEqual(back[i], srgb[i], accuracy: 1e-9) }
    }

    func testToneCurveAndAutoGain() {
        XCTAssertEqual(ToneMath.curve(0), 0)
        XCTAssertEqual(ToneMath.curve(2.0, white: 2.0), 1.0, accuracy: 1e-12)
        var last = -1.0
        for i in 0...100 { let v = ToneMath.curve(Double(i) / 25); XCTAssertGreaterThanOrEqual(v, last); last = v }
        let dark = (0..<1000).map { Float($0) / 1000 * 0.01 }
        let g = ToneMath.autoGain(sortedLuminance: dark)
        XCTAssertGreaterThan(g, 50)
        XCTAssertLessThanOrEqual(g, 64)
        XCTAssertEqual(ToneMath.autoGain(sortedLuminance: [0.9, 0.95, 1.0]), 1.0)     // never darkens
        XCTAssertEqual(ColorMath.srgbEncode(0.5), 0.7354, accuracy: 1e-3)
    }

    func testRenderNeutralGrayStaysNeutral() {
        let w = 4, h = 4
        var planes = [Float](repeating: 0, count: w * h * 4)
        let neutral = [0.5, 1.0, 0.4]
        for i in 0..<(w * h) {
            planes[i * 4] = Float(0.01 * neutral[0]); planes[i * 4 + 1] = 0.01; planes[i * 4 + 2] = 0.01
            planes[i * 4 + 3] = Float(0.01 * neutral[2])
        }
        let out = RawRenderMath.render(planes: planes, width: w, height: h,
                                       options: RenderOptions(asShotNeutral: neutral,
                                                              colorMatrix: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
        XCTAssertEqual(out.rgba8.count, w * h * 4)
        let px = Array(out.rgba8[0..<4])
        XCTAssertEqual(Int(px[0]), Int(px[1]), accuracy: 2)
        XCTAssertEqual(Int(px[1]), Int(px[2]), accuracy: 2)
        XCTAssertGreaterThan(Int(px[1]), 100)      // dark scene lifted
    }

    func testProcessingSettingsUseBayerMergeDefaultsTrueForLegacyJSON() throws {
        let data = try JSONEncoder().encode(ProcessingSettings())
        var dict = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        dict.removeValue(forKey: "useBayerMerge")
        let decoded = try JSONDecoder().decode(ProcessingSettings.self, from: JSONSerialization.data(withJSONObject: dict))
        XCTAssertTrue(decoded.useBayerMerge)
    }
}
