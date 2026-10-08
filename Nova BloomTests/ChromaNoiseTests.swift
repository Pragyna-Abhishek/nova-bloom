//
//  ChromaNoiseTests.swift
//  Nova BloomTests
//
//  Coarse chroma-noise stage (Render/ChromaNoise.swift): correlated blotch removal, shadow desaturation,
//  strength mapping, identity at strength 0; plus the soft exposure-gain cap and the noise-floor black
//  point that were added with it.
//

import XCTest
import Foundation
@testable import Nova_Bloom

final class ChromaNoiseTests: XCTestCase {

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

    /// Flat colour (luma `y0`, chroma `c1`, `c2` = R-Y, B-Y) with white luma noise `sigma` (also the alpha
    /// channel) and bilinear-upsampled chroma noise of std `field` on a 16-pixel grid (blotches).
    private func scene(w: Int, h: Int, y0: Float, c1: Float, c2: Float, field: Float, sigma: Float, seed: UInt64) -> RGBAImage {
        var rng = RNG(state: seed)
        let cell = 16, gw = w / cell + 2, gh = h / cell + 2
        let f1 = (0..<gw * gh).map { _ in field * rng.gaussian() }, f2 = (0..<gw * gh).map { _ in field * rng.gaussian() }
        func sample(_ f: [Float], _ x: Int, _ y: Int) -> Float {
            let gx = (Float(x) + 0.5) / Float(cell), gy = (Float(y) + 0.5) / Float(cell)
            let x0 = Int(gx), y0 = Int(gy), fx = gx - Float(x0), fy = gy - Float(y0)
            let top = f[y0 * gw + x0] * (1 - fx) + f[y0 * gw + x0 + 1] * fx
            let bot = f[(y0 + 1) * gw + x0] * (1 - fx) + f[(y0 + 1) * gw + x0 + 1] * fx
            return top * (1 - fy) + bot * fy
        }
        var img = RGBAImage(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            let Y = y0 + sigma * rng.gaussian()
            let a = c1 + sample(f1, x, y), b = c2 + sample(f2, x, y)
            img.data[i] = Y + a; img.data[i + 2] = Y + b; img.data[i + 1] = Y - 0.5 * (a + b); img.data[i + 3] = sigma
        } }
        return img
    }

    private func lumaChroma(_ img: RGBAImage) -> (y: [Float], c1: [Float], c2: [Float]) {
        var y = [Float](), c1 = [Float](), c2 = [Float]()
        for i in 0..<(img.width * img.height) {
            let Y = DenoiseCPU.luma(img.data[i * 4], img.data[i * 4 + 1], img.data[i * 4 + 2])
            y.append(Y); c1.append(img.data[i * 4] - Y); c2.append(img.data[i * 4 + 2] - Y)
        }
        return (y, c1, c2)
    }

    private func blockMeans(_ v: [Float], w: Int, h: Int, size: Int = 8) -> [Float] {
        var o = [Float]()
        for by in 0..<(h / size) { for bx in 0..<(w / size) {
            var s: Float = 0
            for y in 0..<size { for x in 0..<size { s += v[(by * size + y) * w + bx * size + x] } }
            o.append(s / Float(size * size))
        } }
        return o
    }

    // MARK: Strength mapping

    func testStrengthMappingIsMonotonicBoundedAndOffForBrightScenes() {
        var prev: Float = 1.0001
        for i in 0...300 {
            let s = ChromaNoise.strength(snr: Double(i) * 0.1)
            XCTAssertLessThanOrEqual(s, prev); XCTAssertGreaterThanOrEqual(s, 0); prev = s
        }
        XCTAssertEqual(ChromaNoise.strength(snr: 0), 1)
        XCTAssertEqual(ChromaNoise.strength(snr: 3), 1)
        XCTAssertEqual(ChromaNoise.strength(snr: 20), 0)
        XCTAssertEqual(ChromaNoise.strength(snr: 500), 0)
    }

    // MARK: CPU stage

    func testCorrelatedChromaNoiseIsReducedAndColourAndLumaPreserved() {
        let w = 512, h = 512
        let img = scene(w: w, h: h, y0: 2, c1: 0.5, c2: -0.3, field: 0.05, sigma: 0.3, seed: 5)
        let out = ChromaNoiseCPU.run(img, strength: 1)
        let a = lumaChroma(img), b = lumaChroma(out)
        let before = std(blockMeans(a.c1, w: w, h: h)), after = std(blockMeans(b.c1, w: w, h: h))
        XCTAssertGreaterThan(before, 0.02, "the synthetic blotches exist")
        XCTAssertLessThan(after, 0.5 * before, "block-scale chroma noise at least halves")
        XCTAssertLessThan(std(blockMeans(b.c2, w: w, h: h)), 0.5 * std(blockMeans(a.c2, w: w, h: h)))
        // Mean colour (white balance) preserved within 5% of the chroma.
        XCTAssertEqual(Double(b.c1.reduce(0, +)) / Double(b.c1.count), 0.5, accuracy: 0.025)
        XCTAssertEqual(Double(b.c2.reduce(0, +)) / Double(b.c2.count), -0.3, accuracy: 0.015)
        // Luma is untouched (R + 2G + B is conserved by the chroma-only correction), alpha too.
        for i in 0..<(w * h) {
            XCTAssertEqual(a.y[i], b.y[i], accuracy: 1e-4)
            XCTAssertEqual(out.data[i * 4 + 3], img.data[i * 4 + 3])
        }
    }

    func testZeroStrengthIsIdentity() {
        let img = scene(w: 128, h: 96, y0: 1, c1: 0.2, c2: -0.1, field: 0.05, sigma: 0.3, seed: 2)
        XCTAssertEqual(ChromaNoiseCPU.run(img, strength: 0).data, img.data)
    }

    func testNearBlackLosesColourButLitRegionsKeepIt() {
        // Pure noise around zero luma: the chroma left over is rectified-noise colour and fades out.
        let dark = scene(w: 256, h: 256, y0: 0, c1: 0.1, c2: 0.1, field: 0, sigma: 0.3, seed: 7)
        let d = lumaChroma(ChromaNoiseCPU.run(dark, strength: 1))
        XCTAssertLessThan(abs(Double(d.c1.reduce(0, +)) / Double(d.c1.count)), 0.05, "was 0.1")
        // A lit warm area (block luma ~10 sigma) keeps its chroma.
        let lit = scene(w: 256, h: 256, y0: 3, c1: 0.5, c2: -0.3, field: 0, sigma: 0.3, seed: 7)
        let l = lumaChroma(ChromaNoiseCPU.run(lit, strength: 1))
        XCTAssertEqual(Double(l.c1.reduce(0, +)) / Double(l.c1.count), 0.5, accuracy: 0.01)
        XCTAssertEqual(Double(l.c2.reduce(0, +)) / Double(l.c2.count), -0.3, accuracy: 0.01)
    }

    func testSaturatedDimObjectKeepsColourWhileBlackAroundItFades() {
        // Left: pure black noise with a stray chroma. Right: a saturated red object, R = 0.5, G = B = 0 (low luma
        // 0.125, but the red channel is well above the noise). Evidence is the brightest channel, not luma.
        let w = 256, h = 128
        var rng = RNG(state: 21)
        var img = RGBAImage(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, red = x >= w / 2
            let n = 0.3 * rng.gaussian()
            let r: Float = (red ? 0.5 : 0.1) + n, g: Float = n, b: Float = n
            img.data[i] = r; img.data[i + 1] = g; img.data[i + 2] = b; img.data[i + 3] = 0.3
        } }
        let out = ChromaNoiseCPU.run(img, strength: 1)
        func meanC1(_ im: RGBAImage, _ x0: Int, _ x1: Int) -> Double {
            var s = 0.0, n = 0.0
            for y in 8..<(h - 8) { for x in x0..<x1 {
                let i = (y * w + x) * 4
                s += Double(im.data[i] - DenoiseCPU.luma(im.data[i], im.data[i + 1], im.data[i + 2])); n += 1
            } }
            return s / n
        }
        let before = meanC1(img, 144, 240)
        XCTAssertGreaterThan(meanC1(out, 144, 240), 0.9 * before, "the red object keeps its colour")
        XCTAssertLessThan(abs(meanC1(out, 16, 112)), 0.4 * 0.075, "the black area's chroma fades (was 0.075)")
    }

    func testShadowKeepIsRelativeToTheEvidenceFloor() {
        // A stack whose black sits at -0.6 sigma: the same absolute evidence is "lit" relative to that floor.
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: -0.6 * 0.3, sigma: 0.3, floor: -0.6), 0)
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: 0, sigma: 0.3, floor: -0.6), 1)
        XCTAssertLessThan(ChromaNoise.shadowKeep(yBlock: 0, sigma: 0.3, floor: 0), 0.5)
        let img = scene(w: 256, h: 256, y0: 0, c1: 0.1, c2: 0.1, field: 0, sigma: 0.3, seed: 7)
        let (raw, lw, lh) = LowLightCPU.blockDown(img)
        XCTAssertLessThanOrEqual(ChromaNoiseCPU.analyse(low: raw, lw: lw, lh: lh, strength: 1).evidenceFloor, 0)
    }

    func testShadowKeepIsMonotonicAndBounded() {
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: -1, sigma: 0.3), 0)
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: ChromaNoise.shadowLo * 0.3, sigma: 0.3), 0)
        XCTAssertLessThan(ChromaNoise.shadowKeep(yBlock: 0, sigma: 0.3), 0.5, "zero block luma is mostly faded")
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: 0.3, sigma: 0.3), 1)
        XCTAssertEqual(ChromaNoise.shadowKeep(yBlock: 5, sigma: 0), 1)
        var prev: Float = -1
        for i in 0...100 {
            let k = ChromaNoise.shadowKeep(yBlock: Float(i) * 0.002, sigma: 0.3)
            XCTAssertGreaterThanOrEqual(k, prev); XCTAssertLessThanOrEqual(k, 1); prev = k
        }
    }

    // MARK: Soft exposure cap

    func testAutoExposureGainGrowsAsSquareRootAboveSoftCapAndStopsAtMax() {
        let neutral = [0.486, 1.0, 0.39]
        let m = DNGColor.cameraToP3(neutral: neutral, cm1: [], cm2: []).matrix
        func scene(_ l: Float) -> QuadImage {
            let n = 64 * 64
            let v = [Float](repeating: 1e-12, count: n)
            return QuadImage(width: 64, height: 64, r: [Float](repeating: Float(neutral[0]) * l, count: n),
                             g: [Float](repeating: l, count: n), b: [Float](repeating: Float(neutral[2]) * l, count: n),
                             vr: v, vg: v, vb: v)
        }
        func gain(_ l: Float, soft: Double = 512, max: Double = 1024) -> Double {
            RenderAnalysis.autoExposure(scene(l), offsets: [0, 0, 0], neutral: neutral, matrix: m, softGain: soft, maxGain: max)
        }
        // Below the soft cap: the plain median gain (unlimited caps give the same number).
        let mid = gain(0.06 / 200)
        XCTAssertEqual(mid, gain(0.06 / 200, soft: 1e9, max: 1e9), accuracy: 1e-9)
        XCTAssertGreaterThan(mid, 100); XCTAssertLessThan(mid, 512)
        // Above it: 512 * sqrt(wanted / 512), which is less than the wanted gain.
        let l2: Float = 0.06 / 2000
        let wanted = gain(l2, soft: 1e9, max: 1e9)
        XCTAssertGreaterThan(wanted, 1024)
        let soft = gain(l2, soft: 512, max: 1e9)
        XCTAssertEqual(soft, 512 * (wanted / 512).squareRoot(), accuracy: 1e-6 * soft)
        XCTAssertLessThan(soft, wanted)
        // Hard maximum, and monotonic in the scene level.
        XCTAssertEqual(gain(0.06 / 20_000), 1024)
        var prev = Double.infinity
        for k in 1...40 {
            let g = gain(0.0002 * Float(k) * 0.05)
            XCTAssertLessThanOrEqual(g, prev); XCTAssertLessThanOrEqual(g, 1024); prev = g
        }
    }

    // MARK: Noise-floor black point

    func testBlackPointFloorLiftsPointAndIsZeroWhenOff() {
        var low = FloatPlane(width: 32, height: 32)
        for i in 0..<low.data.count { low.data[i] = 0.2 + Float(i % 7) * 0.01 }   // no true blacks
        let base = TonePlanner.blackPoint(low: low)
        XCTAssertEqual(TonePlanner.blackPoint(low: low, floor: 0), base)
        XCTAssertEqual(TonePlanner.blackPoint(low: low, floor: 0.5 * base), base, "a floor below the point changes nothing")
        XCTAssertEqual(TonePlanner.blackPoint(low: low, floor: 0.1), 0.1, accuracy: 1e-7)
        XCTAssertEqual(TonePlanner.blackPoint(low: FloatPlane(width: 4, height: 4), floor: 0.1), 0, "tiny planes are left alone")
    }

    // MARK: Metal parity

    func testMetalMatchesCPUWithChromaNoiseAndBlackFloor() async throws {
        guard let ctx = MetalContext.shared else { throw XCTSkip("No Metal device") }
        let w = 256, h = 192
        var rng = RNG(state: 9)
        let idx = CFALayout.positionIndices(pattern: "RGGB")!
        var s = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let q = (y & 1) * 2 + (x & 1)
            let base: Float = x > w / 2 ? 0.004 + 0.002 * Float(y) / Float(h) : 0      // dark left half, lit right half
            let v = q == idx[0] ? 0.8 * base : (q == idx[3] ? 0.6 * base : base)
            s[y * w + x] = v + 0.004 * rng.gaussian()
        } }
        let v = [Float](repeating: 1.6e-5, count: w * h)
        var pl = RenderPlan.identity(width: w, height: h, pattern: "RGGB")
        pl.gains = SIMD4(Float(60), 60, 60, 60)
        var rp = RenderParams(); rp.chromaNoise = 0.9; rp.blackFloor = 0.05
        let gpu = try await MetalRenderer(context: ctx).render(samples: s, variance: v, plan: pl, params: rp)
        let cpu = RenderPipelineCPU.render(samples: s, variance: v, plan: pl, params: rp)
        var maxDiff = 0, sum = 0.0
        for i in 0..<(w * h * 4) {
            let d = abs(Int(gpu.tone.pointer[i]) - Int(cpu.tone.pointer[i])); maxDiff = max(maxDiff, d); sum += Double(d)
        }
        print("[chromanoise] Metal vs CPU tone: max diff \(maxDiff), mean \(sum / Double(w * h * 4))")
        XCTAssertLessThan(sum / Double(w * h * 4) / 65535, 0.003)
        XCTAssertLessThan(Double(maxDiff) / 65535, 0.03)
    }
}
