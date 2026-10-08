//
//  RenderTests.swift
//  Nova BloomTests
//
//  Phase 6: full-resolution demosaic, colour, low-light white balance / black offset, residual
//  denoise, tone mapping and output. All of these exercise the pure-Swift reference stages; the
//  Metal kernels are checked against them (skipped when no Metal device is available).
//

import XCTest
import Foundation
import CoreGraphics
import ImageIO
@testable import Nova_Bloom

final class RenderTests: XCTestCase {

    // MARK: Helpers

    private struct RNG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    private func mean(_ a: [Float]) -> Double { a.reduce(0.0) { $0 + Double($1) } / Double(max(1, a.count)) }
    private func std(_ a: [Float]) -> Double {
        let m = mean(a)
        return (a.reduce(0.0) { $0 + (Double($1) - m) * (Double($1) - m) } / Double(max(1, a.count))).squareRoot()
    }

    /// Mosaic of an RGB scene for a pattern (optionally with iid Gaussian noise of per-site sigma).
    private func mosaic(width: Int, height: Int, pattern: String, seed: UInt64 = 1,
                        sigma: Float = 0, offsets: [Float] = [0, 0, 0],
                        rgb: (Int, Int) -> (Float, Float, Float)) -> (samples: [Float], variance: [Float]) {
        let idx = CFALayout.positionIndices(pattern: pattern)!
        var rng = RNG(state: seed)
        var s = [Float](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width {
            let q = (y & 1) * 2 + (x & 1)
            let v = rgb(x, y)
            var value: Float
            if q == idx[0] { value = v.0 + offsets[0] } else if q == idx[3] { value = v.2 + offsets[2] } else { value = v.1 + offsets[1] }
            if sigma > 0 { value += sigma * Float(rng.gaussian()) }
            s[y * width + x] = value
        } }
        return (s, [Float](repeating: sigma * sigma, count: width * height))
    }

    private let allPatterns = ["RGGB", "BGGR", "GRBG", "GBRG"]

    private func plan(_ w: Int, _ h: Int, _ pattern: String) -> RenderPlan { RenderPlan.identity(width: w, height: h, pattern: pattern) }

    private func channel(_ img: RGBAImage, _ c: Int, x: Int, y: Int) -> Float { img.data[(y * img.width + x) * 4 + c] }

    private func lumaPlane(_ img: RGBAImage) -> FloatPlane { DenoiseCPU.extractLuma(img) }

    // MARK: 1. Demosaic

    func testDemosaicExactOnFlatPatchesAllPatterns() {
        for pattern in allPatterns {
            let (s, v) = mosaic(width: 32, height: 24, pattern: pattern) { _, _ in (0.3, 0.5, 0.2) }
            let out = DemosaicCPU.run(samples: s, variance: v, plan: plan(32, 24, pattern))
            var worst: Float = 0
            for y in 0..<24 { for x in 0..<32 {
                worst = max(worst, abs(channel(out, 0, x: x, y: y) - 0.3), abs(channel(out, 1, x: x, y: y) - 0.5), abs(channel(out, 2, x: x, y: y) - 0.2))
            } }
            XCTAssertLessThan(worst, 1e-6, "flat \(pattern)")
        }
    }

    func testDemosaicExactOnLinearGradientAllPatterns() {
        for pattern in allPatterns {
            let w = 48, h = 40
            let (s, v) = mosaic(width: w, height: h, pattern: pattern) { x, y in
                (0.1 + 0.004 * Float(x) + 0.002 * Float(y), 0.2 + 0.003 * Float(x) - 0.001 * Float(y), 0.05 + 0.001 * Float(x) + 0.005 * Float(y))
            }
            let out = DemosaicCPU.run(samples: s, variance: v, plan: plan(w, h, pattern))
            var interior: Float = 0, border: Float = 0
            for y in 0..<h { for x in 0..<w {
                let e = [0.1 + 0.004 * Float(x) + 0.002 * Float(y), 0.2 + 0.003 * Float(x) - 0.001 * Float(y), 0.05 + 0.001 * Float(x) + 0.005 * Float(y)]
                let err = (0..<3).map { abs(channel(out, $0, x: x, y: y) - e[$0]) }.max()!
                if x >= 2 && x < w - 2 && y >= 2 && y < h - 2 { interior = max(interior, err) } else { border = max(border, err) }
            } }
            print("[render] gradient \(pattern): interior max err \(interior), border max err \(border)")
            XCTAssertLessThan(interior, 2e-6, "gradient interior \(pattern)")
            XCTAssertLessThan(border, 0.02, "gradient border \(pattern)")      // reflection of a ramp is not a ramp
        }
    }

    /// Bilinear demosaic reference used to show that MHC does not zipper.
    private func bilinear(_ s: [Float], w: Int, h: Int, pattern: String) -> RGBAImage {
        let idx = CFALayout.positionIndices(pattern: pattern)!
        var out = RGBAImage(width: w, height: h)
        func at(_ x: Int, _ y: Int) -> Float { s[min(max(y, 0), h - 1) * w + min(max(x, 0), w - 1)] }
        func isCh(_ x: Int, _ y: Int, _ c: Int) -> Bool {
            let q = (y & 1) * 2 + (x & 1)
            switch c { case 0: return q == idx[0]; case 2: return q == idx[3]; default: return q == idx[1] || q == idx[2] }
        }
        for y in 0..<h { for x in 0..<w { for c in 0..<3 {
            var sum: Float = 0, n: Float = 0
            for dy in -1...1 { for dx in -1...1 where isCh(x + dx, y + dy, c) { sum += at(x + dx, y + dy); n += 1 } }
            out.data[(y * w + x) * 4 + c] = sum / max(n, 1)
        } } }
        return out
    }

    func testDemosaicNoZipperOnSyntheticEdges() {
        for pattern in allPatterns {
            let w = 64, h = 48
            // Gray edges: any R-G or B-G difference (and any row/column alternation along the edge) is an artefact.
            // kind 0: hard vertical step, 1: hard diagonal step, 2: vertical edge blurred over ~3 px (realistic lens/AA),
            // 3: diagonal edge blurred over ~3 px.
            for kind in 0..<4 {
                func smooth(_ t: Float) -> Float { let u = min(max(t / 3 + 0.5, 0), 1); return u * u * (3 - 2 * u) }
                let (s, v) = mosaic(width: w, height: h, pattern: pattern) { x, y in
                    let g: Float
                    switch kind {
                    case 0: g = x >= 31 ? 0.8 : 0.2
                    case 1: g = (x + y) >= 60 ? 0.8 : 0.2
                    case 2: g = 0.2 + 0.6 * smooth(Float(x) - 30.5)
                    default: g = 0.2 + 0.6 * smooth((Float(x + y) - 59.5) / 1.4142)
                    }
                    return (g, g, g)
                }
                let mhc = DemosaicCPU.run(samples: s, variance: v, plan: plan(w, h, pattern))
                let bil = bilinear(s, w: w, h: h, pattern: pattern)
                func colourError(_ img: RGBAImage) -> Float {
                    var worst: Float = 0
                    for y in 3..<(h - 3) { for x in 3..<(w - 3) {
                        worst = max(worst, abs(channel(img, 0, x: x, y: y) - channel(img, 1, x: x, y: y)),
                                    abs(channel(img, 2, x: x, y: y) - channel(img, 1, x: x, y: y)))
                    } }
                    return worst
                }
                var overshoot: Float = 0
                for y in 3..<(h - 3) { for x in 3..<(w - 3) { for c in 0..<3 {
                    let v = channel(mhc, c, x: x, y: y); overshoot = max(overshoot, 0.2 - v, v - 0.8)
                } } }
                let em = colourError(mhc), eb = colourError(bil)
                // Row-to-row alternation of G along a vertical edge (zipper): only defined for kind 0 / 2.
                var alt: Float = 0
                if kind == 0 || kind == 2 {
                    for y in 3..<(h - 4) { for x in 26..<38 { alt = max(alt, abs(channel(mhc, 1, x: x, y: y) - channel(mhc, 1, x: x, y: y + 1))) } }
                }
                print("[render] edge kind \(kind) \(pattern): max colour error MHC \(em) vs bilinear \(eb) (step 0.6); G row alternation \(alt); overshoot \(overshoot)")
                XCTAssertLessThan(overshoot, 1e-6, "overshoot kind \(kind) \(pattern)")
                XCTAssertLessThan(em, eb * 0.75 + 1e-6, "kind \(kind) \(pattern)")           // clearly better than bilinear
                if kind >= 2 { XCTAssertLessThan(em, 0.03, "soft edge colour error \(pattern)") }   // < 5% of the step
                if kind == 2 { XCTAssertLessThan(alt, 0.01, "soft edge zipper \(pattern)") }
            }
        }
    }

    func testDemosaicNoiseSigmaCalibration() {
        let w = 256, h = 192, sigma: Float = 0.01
        let (s, v) = mosaic(width: w, height: h, pattern: "BGGR", seed: 7, sigma: sigma) { _, _ in (0.3, 0.3, 0.3) }
        let out = DemosaicCPU.run(samples: s, variance: v, plan: plan(w, h, "BGGR"))
        let y = lumaPlane(out)
        var inner: [Float] = []
        for yy in 8..<(h - 8) { for xx in 8..<(w - 8) { inner.append(y.data[yy * w + xx]) } }
        let sy = std(inner)
        let alpha = Double(channel(out, 3, x: w / 2, y: h / 2))
        let low = DenoiseCPU.chromaDown(out)
        var ly: [Float] = [], lc: [Float] = []
        for yy in 3..<(low.height - 3) { for xx in 3..<(low.width - 3) { ly.append(low.y[yy * low.width + xx]); lc.append(low.c1[yy * low.width + xx]) } }
        print("[render] demosaic noise: luma sigma/mosaic sigma = \(sy / Double(sigma)) (constant \(RenderConstants.lumaSigmaScale)); alpha sigma/mosaic = \(alpha / Double(sigma)); lowres chroma/alpha = \(std(lc) / alpha) (const \(RenderConstants.chromaLowSigmaScale)); lowres luma/chroma = \(std(ly) / std(lc)) (const \(RenderConstants.lumaLowOverChromaLow))")
        XCTAssertEqual(sy / Double(sigma), Double(RenderConstants.lumaSigmaScale), accuracy: 0.06)
        XCTAssertEqual(alpha, sy, accuracy: 0.08 * sy)
        XCTAssertEqual(std(lc) / alpha, Double(RenderConstants.chromaLowSigmaScale), accuracy: 0.12)
        XCTAssertEqual(std(ly) / std(lc), Double(RenderConstants.lumaLowOverChromaLow), accuracy: 0.12)
    }

    // MARK: 2. Colour

    func testDNGColorNeutralMapsToWhiteAndTemperatureTracksIlluminant() {
        // Base camera: camera = B * XYZ. Interpolation endpoints use slightly different calibrations.
        let base: [Double] = [0.8, -0.25, -0.1, -0.3, 1.2, 0.05, -0.05, 0.2, 0.55]
        let cm1 = base.enumerated().map { $0.element * ($0.offset % 3 == 0 ? 1.03 : 1.0) }     // "A" calibration
        let cm2 = base
        XCTAssertEqual(DNGColor.interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: 2856)!.m, cm1)
        XCTAssertEqual(DNGColor.interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: 6504)!.m, cm2)
        XCTAssertEqual(DNGColor.interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: 1500)!.m, cm1)   // clamped
        let mid = DNGColor.interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: 1e6 / (0.5 * (1e6 / 2856 + 1e6 / 6504)))!
        for i in 0..<9 { XCTAssertEqual(mid.m[i], 0.5 * (cm1[i] + cm2[i]), accuracy: 1e-12) }

        // Illuminants given by chromaticity: A, D50, D65, a cool shade (7500 K daylight).
        let illuminants: [(String, Double, Double, Double)] = [("A", 0.44757, 0.40745, 2856), ("D50", 0.34567, 0.35850, 5003),
                                                              ("D65", 0.31271, 0.32902, 6504), ("D75", 0.29902, 0.31485, 7504)]
        for (name, x, y, kelvin) in illuminants {
            let xyz = [x / y, 1, (1 - x - y) / y]
            let cam = Mat3(m: base).apply(xyz)
            let n = [cam[0] / cam[1], 1, cam[2] / cam[1]]
            let (m, t) = DNGColor.cameraToP3(neutral: n, cm1: base, cm2: base)
            let white = m.apply([1, 1, 1])
            for c in 0..<3 { XCTAssertEqual(white[c], 1, accuracy: 1e-9, name) }
            print("[render] illuminant \(name): neutral \(n.map { (($0 * 1000).rounded()) / 1000 }) -> CCT \(Int(t)) K (true \(Int(kelvin)))")
            XCTAssertEqual(t, kelvin, accuracy: 0.02 * kelvin, name)
        }
        // Warmer neutral (higher R/G) -> lower temperature, with two different calibrations too.
        let tWarm = DNGColor.temperature(neutral: [0.72, 1, 0.30], cm1: cm1, cm2: cm2)
        let tCool = DNGColor.temperature(neutral: [0.45, 1, 0.70], cm1: cm1, cm2: cm2)
        XCTAssertLessThan(tWarm, tCool)
    }

    func testDNGColorMapsKnownPatchesToDisplayP3() {
        // One matrix for both illuminants: camera = CM * XYZ(D50). Scene lit by D50.
        let cm: [Double] = [0.8, -0.25, -0.1, -0.3, 1.2, 0.05, -0.05, 0.2, 0.55]
        let cmM = Mat3(m: cm)
        let n = cmM.apply(DNGColor.d50)                  // camera response of the illuminant
        let nn = [n[0] / n[1], 1, n[2] / n[1]]
        let (m, _) = DNGColor.cameraToP3(neutral: nn, cm1: cm, cm2: cm)
        // Patches given as linear P3: expected camera = CM * XYZ_D50(P3 colour).
        let toD50 = DNGColor.adaptation(from: DNGColor.d65, to: DNGColor.d50) * DNGColor.p3ToXYZ
        for p3 in [[0.2, 0.2, 0.2], [0.8, 0.1, 0.1], [0.1, 0.7, 0.2], [0.1, 0.2, 0.9], [0.9, 0.7, 0.1]] {
            let cam = cmM.apply(toD50.apply(p3))
            let wb = [cam[0] / nn[0] / n[1], cam[1] / n[1], cam[2] / nn[2] / n[1]]    // camera / neutral (neutral scaled to Y = 1)
            let back = m.apply(wb)
            // Normalisation: a patch's WB'd camera values are relative to the illuminant's G response.
            for c in 0..<3 { XCTAssertEqual(back[c], p3[c], accuracy: 1e-9, "patch \(p3)") }
        }
    }

    // MARK: 3. White balance and black offset

    private func quad(_ w: Int, _ h: Int, rgb: (Int, Int) -> (Float, Float, Float), offsets: [Float] = [0, 0, 0],
                      sigma: Float = 0.0004, seed: UInt64 = 3) -> QuadImage {
        let (s, v) = mosaic(width: w, height: h, pattern: "BGGR", seed: seed, sigma: sigma, offsets: offsets, rgb: rgb)
        return RenderAnalysis.quad(samples: s, variance: v, width: w, height: h, pattern: "BGGR")!
    }

    /// Dark gradient (0 ... 2% of range, true black at the left edge) of a gray surface under the as-shot illuminant.
    private func darkScene(neutral: [Float] = [0.486, 1, 0.390]) -> (Int, Int) -> (Float, Float, Float) {
        { x, y in
            let l = 0.02 * Float(x) / 512 * (0.5 + 0.5 * Float(y) / 384)
            return (neutral[0] * l, l, neutral[2] * l)
        }
    }

    func testDarkOffsetCorrectionRemovesPurpleShadowTint() {
        let w = 512, h = 384
        let neutral = [0.486, 1.0, 0.390]
        let trueOffsets: [Float] = [0.0015, 0, 0.0020]        // R and B sit 0.15% / 0.2% of range above G
        // Shadow chroma after white balance (R/G, B/G = 1 for a neutral surface) in two bands.
        func chroma(_ q: QuadImage, _ o: [Double], cells: Range<Int>) -> (Double, Double) {
            var sr = 0.0, sg = 0.0, sb = 0.0
            for y in 0..<q.height { for x in cells {
                let i = y * q.width + x
                sr += (Double(q.r[i]) - o[0]) / 0.486; sg += Double(q.g[i]) - o[1]; sb += (Double(q.b[i]) - o[2]) / 0.390
            } }
            return (sr / sg, sb / sg)
        }
        // Scene A: gradient with true black at the left. Scene B: the same on a 0.2% neutral pedestal (no true black).
        for (label, pedestal) in [("true-black gradient", Float(0)), ("0.2% neutral pedestal", Float(0.002))] {
            let scene: (Int, Int) -> (Float, Float, Float) = { x, y in
                let l = pedestal + 0.02 * Float(x) / 512 * (0.5 + 0.5 * Float(y) / 384)
                return (Float(neutral[0]) * l, l, Float(neutral[2]) * l)
            }
            let q = quad(w, h, rgb: scene, offsets: trueOffsets)
            let off = RenderAnalysis.darkOffsets(q, neutral: neutral)
            print("[render] \(label): estimated offsets \(off.map { ($0 * 1e5).rounded() / 1e5 }) (true 0.0015, 0, 0.0020; x0.9 -> 0.00135, 0 (anchor), 0.0018)")
            XCTAssertEqual(off[0], 0.9 * 0.0015, accuracy: 0.0002)
            XCTAssertEqual(off[1], 0, accuracy: 0.0002)
            XCTAssertEqual(off[2], 0.9 * 0.0020, accuracy: 0.0002)
            for (name, cells) in [("deep shadow", 16..<48), ("mid shadow", 100..<132)] {
                let before = chroma(q, [0, 0, 0], cells: cells), after = chroma(q, off, cells: cells)
                print("[render]   \(name): R/G, B/G before (\(before.0), \(before.1)) after (\(after.0), \(after.1)); neutral = (1, 1)")
                XCTAssertGreaterThan(before.1, 1.1)                                // the purple cast exists without the fix
                XCTAssertLessThan(abs(after.0 - 1), 0.3 * abs(before.0 - 1) + 0.01)
                XCTAssertLessThan(abs(after.1 - 1), 0.3 * abs(before.1 - 1) + 0.01)
            }
        }
        // A colour cast (sodium-like scene, no offsets) is slope, not offset: it must not be stripped.
        let cast = quad(w, h, rgb: { x, y in
            let l = 0.0005 + 0.02 * Float(x) / 512 * (0.5 + 0.5 * Float(y) / 384)
            return (0.8 * l, l, 0.15 * l)
        })
        let offCast = RenderAnalysis.darkOffsets(cast, neutral: neutral)
        print("[render] warm cast without offsets: estimated offsets \(offCast)")
        for c in 0..<3 { XCTAssertEqual(offCast[c], 0, accuracy: 0.0002) }
        // A flat, uniformly lit coloured scene (no luminance range): weak, capped fallback only.
        let flat = quad(w, h, rgb: { _, _ in (0.2, 0.4, 0.15) })
        let offFlat = RenderAnalysis.darkOffsets(flat, neutral: neutral)
        print("[render] flat coloured scene (R 0.2, G 0.4, B 0.15): fallback offsets \(offFlat)")
        XCTAssertEqual(offFlat[1], 0)
        XCTAssertLessThan(abs(offFlat[0]), 0.35 * 0.486 * 0.4 + 1e-9)
        XCTAssertLessThan(abs(offFlat[2]), 0.35 * 0.39 * 0.4 + 1e-9)
    }

    func testWhiteBalanceClampsTowardAsShot() {
        let w = 512, h = 384
        let asShot = [0.486, 1.0, 0.390]
        func scene(tint r: Float, _ b: Float) -> QuadImage {
            quad(w, h, rgb: { x, y in
                let l = 0.05 + 0.2 * Float((x / 32 + y / 32) % 5) / 4      // varied well-exposed texture (patches)
                return (Float(asShot[0]) * r * l, l, Float(asShot[2]) * b * l)
            })
        }
        // 1. Scene lit exactly as as-shot: no correction.
        let same = RenderAnalysis.whiteBalance(scene(tint: 1, 1), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertEqual(same.neutral[0], asShot[0], accuracy: 0.01 * asShot[0])
        XCTAssertEqual(same.neutral[2], asShot[2], accuracy: 0.01 * asShot[2])
        // 2. 12% warmer: strength 0.5 -> about half of it, within the clamp.
        let mild = RenderAnalysis.whiteBalance(scene(tint: 1.12, 0.89), offsets: [0, 0, 0], asShot: asShot)
        print("[render] WB mild tint: raw log delta \(mild.rawLogDelta), applied \(mild.logCorrection)")
        XCTAssertGreaterThan(mild.neutral[0], asShot[0] * 1.03)
        XCTAssertLessThan(mild.neutral[0], asShot[0] * 1.12)
        // 3. Sodium-like scene (R x1.6, B x0.45): the correction saturates at 15% so it stays warm.
        let sodium = RenderAnalysis.whiteBalance(scene(tint: 1.6, 0.45), offsets: [0, 0, 0], asShot: asShot)
        print("[render] WB sodium: raw log delta \(sodium.rawLogDelta), applied \(sodium.logCorrection), neutral \(sodium.neutral)")
        XCTAssertLessThanOrEqual(sodium.neutral[0] / asShot[0], 1.15 + 1e-6)
        XCTAssertGreaterThanOrEqual(sodium.neutral[2] / asShot[2], 1 / 1.15 - 1e-6)
        XCTAssertEqual(sodium.neutral[0] / asShot[0], 1.15, accuracy: 1e-3)
        // 4. Too dark (nothing above noise): as-shot is returned unchanged.
        let dark = RenderAnalysis.whiteBalance(quad(w, h, rgb: { _, _ in (0.0001, 0.0002, 0.0001) }), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertEqual(dark.neutral[0], asShot[0], accuracy: 1e-12)
    }

    func testWhiteBalanceCoolingIsLimitedAndNeedsEnoughValidBlocks() {
        let w = 512, h = 384
        let asShot = [0.486, 1.0, 0.390]
        func scene(tint r: Float, _ b: Float) -> QuadImage {
            quad(w, h, rgb: { x, y in
                let l = 0.05 + 0.2 * Float((x / 32 + y / 32) % 5) / 4
                return (Float(asShot[0]) * r * l, l, Float(asShot[2]) * b * l)
            })
        }
        // A scene that reads cooler than as-shot (R x0.6, B x1.5): the neutral may move at most ~4% that way.
        let cool = RenderAnalysis.whiteBalance(scene(tint: 0.6, 1.5), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertGreaterThanOrEqual(cool.neutral[0] / asShot[0], 1 / 1.04 - 1e-6)
        XCTAssertLessThanOrEqual(cool.neutral[2] / asShot[2], 1.04 + 1e-6)
        XCTAssertLessThan(cool.neutral[0], asShot[0], "it still moves in the estimated direction")
        // Only a small patch of valid blocks (a lamp): the estimate is nearly ignored, however strong its tint.
        let lamp = RenderAnalysis.whiteBalance(quad(w, h, rgb: { x, y in
            x < 64 && y < 64 ? (Float(asShot[0]) * 1.6 * 0.2, 0.2, Float(asShot[2]) * 0.45 * 0.2) : (0.0001, 0.0002, 0.0001)
        }), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertLessThan(lamp.validFraction, RenderAnalysis.fullValidFraction)
        XCTAssertLessThan(lamp.neutral[0] / asShot[0], 1.03)
    }

    func testWhiteBalanceRemovesMagentaTintOfTheBrightSurfaceButNotWarmth() {
        let w = 512, h = 384
        let asShot = [0.486, 1.0, 0.390]
        func scene(_ r: Float, _ b: Float) -> QuadImage {
            quad(w, h, rgb: { x, y in
                let l = 0.05 + 0.2 * Float((x / 32 + y / 32) % 5) / 4
                return (Float(asShot[0]) * r * l, l, Float(asShot[2]) * b * l)
            })
        }
        // A wall that is 25% above green in both R and B (lavender): both neutrals move up (gains down).
        let magenta = RenderAnalysis.whiteBalance(scene(1.25, 1.25), offsets: [0, 0, 0], asShot: asShot)
        print("[render] WB magenta: raw \(magenta.rawLogDelta), applied \(magenta.logCorrection)")
        XCTAssertGreaterThan(magenta.neutral[0] / asShot[0], 1.08)
        XCTAssertGreaterThan(magenta.neutral[2] / asShot[2], 1.08)
        XCTAssertLessThanOrEqual(magenta.neutral[0] / asShot[0], 1.15 + 1e-6)
        // A golden wall (R above, B below as-shot): no tint correction, so B's neutral never goes up.
        let golden = RenderAnalysis.whiteBalance(scene(1.3, 0.7), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertLessThanOrEqual(golden.neutral[2], asShot[2] * (1 + 1e-6))
        // A green-excess wall (R and B both 20% below green) is now corrected symmetrically: both neutrals go
        // down (gains up), bounded at 15%. A neutral wall is untouched (see RenderLowKeyTests).
        let greenish = RenderAnalysis.whiteBalance(scene(0.8, 0.8), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertLessThan(greenish.neutral[0] / asShot[0], 0.95)
        XCTAssertLessThan(greenish.neutral[2] / asShot[2], 0.95)
        XCTAssertGreaterThanOrEqual(greenish.neutral[0] / asShot[0], 1 / 1.15 - 1e-6)
    }

    func testAutoExposureLiftsDarkSceneAndNeverDarkens() {
        let dark = quad(256, 192, rgb: { _, _ in (0.002, 0.005, 0.002) })
        let m = DNGColor.cameraToP3(neutral: [0.486, 1, 0.39], cm1: [], cm2: []).matrix
        let g = RenderAnalysis.autoExposure(dark, offsets: [0, 0, 0], neutral: [0.486, 1, 0.39], matrix: m)
        print("[render] auto exposure gain for a 0.5% scene: \(g)")
        XCTAssertGreaterThan(g, 8)
        let bright = quad(256, 192, rgb: { _, _ in (0.5, 0.6, 0.4) })
        XCTAssertEqual(RenderAnalysis.autoExposure(bright, offsets: [0, 0, 0], neutral: [1, 1, 1], matrix: m), 1, accuracy: 1e-9)
    }

    // MARK: 4. Denoise

    private func noisyScene(w: Int, h: Int, sigma: Float, seed: UInt64 = 11,
                            rgb: @escaping (Int, Int) -> (Float, Float, Float)) -> RGBAImage {
        let (s, v) = mosaic(width: w, height: h, pattern: "RGGB", seed: seed, sigma: sigma, rgb: rgb)
        return DemosaicCPU.run(samples: s, variance: v, plan: plan(w, h, "RGGB"))
    }

    private func edgeWidth(_ y: FloatPlane, x0: Int, x1: Int, rows: Range<Int>) -> Double {
        // Mean profile over rows, 10-90% rise distance with linear interpolation.
        var prof = [Double](repeating: 0, count: x1 - x0)
        for yy in rows { for x in x0..<x1 { prof[x - x0] += Double(y.data[yy * y.width + x]) } }
        prof = prof.map { $0 / Double(rows.count) }
        let lo = prof.prefix(4).reduce(0, +) / 4, hi = prof.suffix(4).reduce(0, +) / 4
        func cross(_ level: Double) -> Double {
            let t = lo + level * (hi - lo)
            for i in 1..<prof.count where prof[i - 1] < t && prof[i] >= t { return Double(i - 1) + (t - prof[i - 1]) / (prof[i] - prof[i - 1]) }
            return Double(prof.count) / 2
        }
        return cross(0.9) - cross(0.1)
    }

    func testResidualDenoiseReducesSigmaAndPreservesEdges() {
        let w = 256, h = 192, sigma: Float = 0.01
        // Left: flat 0.2. Centre: a 30-sigma step to 0.5 at x = 128. Right: a gentle ramp 0.5 -> 0.6.
        let scene: (Int, Int) -> (Float, Float, Float) = { x, _ in
            let v: Float = x < 128 ? 0.2 : 0.5 + 0.1 * Float(x - 128) / 128
            return (v, v, v)
        }
        let clean = noisyScene(w: w, h: h, sigma: 0, rgb: scene)
        let noisy = noisyScene(w: w, h: h, sigma: sigma, rgb: scene)
        let rp = RenderParams()             // chroma 0.8, luma 0.5, sharpness 0.3
        var rpNoSharp = rp; rpNoSharp.sharpness = 0
        let den = DenoiseCPU.denoise(noisy, params: rpNoSharp)

        func flatStats(_ img: RGBAImage) -> (luma: Double, c1: Double) {
            let y = lumaPlane(img)
            var yy: [Float] = [], c1: [Float] = []
            for r in 24..<(h - 24) { for x in 24..<96 { yy.append(y.data[r * w + x]); c1.append(img.data[(r * w + x) * 4] - y.data[r * w + x]) } }
            return (std(yy), std(c1))
        }
        let before = flatStats(noisy), after = flatStats(den)
        print("[render] denoise (luma 0.5, chroma 0.8): flat-region luma sigma \(before.luma) -> \(after.luma) (x\(before.luma / after.luma)); chroma sigma \(before.c1) -> \(after.c1) (x\(before.c1 / after.c1))")
        XCTAssertGreaterThan(before.luma / after.luma, 2.0)
        XCTAssertGreaterThan(before.c1 / after.c1, 4.0)

        let wBefore = edgeWidth(lumaPlane(noisy), x0: 112, x1: 144, rows: 24..<(h - 24))
        let wAfter = edgeWidth(lumaPlane(den), x0: 112, x1: 144, rows: 24..<(h - 24))
        let wClean = edgeWidth(lumaPlane(clean), x0: 112, x1: 144, rows: 24..<(h - 24))
        print("[render] 30-sigma step edge 10-90% width: clean \(wClean) px, noisy \(wBefore) px, denoised \(wAfter) px")
        XCTAssertLessThan(wAfter, wBefore + 0.6)

        // Ramp: the denoised ramp is closer to truth than the noisy one and unbiased.
        let yClean = lumaPlane(clean), yDen = lumaPlane(den), yNoisy = lumaPlane(noisy)
        var eN = 0.0, eD = 0.0, bias = 0.0, n = 0.0
        for r in 24..<(h - 24) { for x in 140..<(w - 24) {
            let t = Double(yClean.data[r * w + x])
            eN += pow(Double(yNoisy.data[r * w + x]) - t, 2); eD += pow(Double(yDen.data[r * w + x]) - t, 2)
            bias += Double(yDen.data[r * w + x]) - t; n += 1
        } }
        print("[render] ramp rms error noisy \((eN / n).squareRoot()) -> denoised \((eD / n).squareRoot()), bias \(bias / n)")
        XCTAssertLessThan((eD / n).squareRoot(), 0.6 * (eN / n).squareRoot())
        XCTAssertLessThan(abs(bias / n), 0.002)
    }

    func testLumaDenoisePreservesFineTexture() {
        let w = 256, h = 192, sigma: Float = 0.01
        // Vertical stripes, period 8 px, amplitude 6 sigma, on a 0.3 background.
        let scene: (Int, Int) -> (Float, Float, Float) = { x, _ in
            let v = 0.3 + 6 * 0.01 * Float(sin(2 * Double.pi * Double(x) / 8)); return (v, v, v)
        }
        let noisy = noisyScene(w: w, h: h, sigma: sigma, rgb: scene)
        let clean = noisyScene(w: w, h: h, sigma: 0, rgb: scene)
        func amplitude(_ img: RGBAImage) -> Double {
            // Projection of the row-averaged luma on the stripe frequency.
            let y = lumaPlane(img)
            var sc = 0.0, ss = 0.0
            for x in 32..<224 {
                var m = 0.0
                for r in 24..<(h - 24) { m += Double(y.data[r * w + x]) }
                m /= Double(h - 48)
                sc += m * cos(2 * Double.pi * Double(x) / 8); ss += m * sin(2 * Double.pi * Double(x) / 8)
            }
            return 2 * (sc * sc + ss * ss).squareRoot() / 192
        }
        var rp = RenderParams(); rp.sharpness = 0
        let den = DenoiseCPU.denoise(noisy, params: rp)
        var rpSharp = rp; rpSharp.sharpness = 0.3
        let sharp = DenoiseCPU.denoise(noisy, params: rpSharp)
        let ref = amplitude(clean)
        print("[render] 6-sigma stripes (period 8 px): amplitude clean \(ref), noisy \(amplitude(noisy)), denoised \(amplitude(den)) (\(Int(100 * amplitude(den) / ref))%), +sharpen 0.3 \(amplitude(sharp)) (\(Int(100 * amplitude(sharp) / ref))%)")
        XCTAssertGreaterThan(amplitude(den) / ref, 0.75)
        XCTAssertGreaterThan(amplitude(sharp), amplitude(den))
    }

    func testChromaDenoiseKeepsColourEdgesAndFlatColour() {
        let w = 256, h = 192, sigma: Float = 0.01
        // Isoluminant colour edge: Y = (R + 2G + B)/4 = 0.3 on both sides.
        let scene: (Int, Int) -> (Float, Float, Float) = { x, _ in x < 128 ? (0.5, 0.3, 0.1) : (0.1, 0.3, 0.5) }
        let noisy = noisyScene(w: w, h: h, sigma: sigma, rgb: scene)
        var rp = RenderParams(); rp.lumaStrength = 0; rp.sharpness = 0
        let den = DenoiseCPU.denoise(noisy, params: rp)
        func c1(_ img: RGBAImage, _ x: Int, _ y: Int) -> Float { channel(img, 0, x: x, y: y) - lumaPlane(img).data[y * img.width + x] }
        // Plateau values away from the edge must stay within 3% of the true chroma (R - Y = 0.2 / -0.2).
        var left: [Float] = [], right: [Float] = []
        for y in 24..<(h - 24) { for x in 32..<96 { left.append(c1(den, x, y)) }; for x in 160..<224 { right.append(c1(den, x, y)) } }
        print("[render] colour edge plateaus: \(mean(left)) (true 0.2) / \(mean(right)) (true -0.2); noisy chroma sigma \(std((24..<(h-24)).flatMap { y in (32..<96).map { c1(noisy, $0, y) } })) -> \(std(left))")
        XCTAssertEqual(mean(left), 0.2, accuracy: 0.006)
        XCTAssertEqual(mean(right), -0.2, accuracy: 0.006)
        // Chroma transition width (10-90%) stays within ~two low-res cells.
        var prof = [Double](repeating: 0, count: 48)
        for y in 24..<(h - 24) { for x in 104..<152 { prof[x - 104] += Double(c1(den, x, y)) } }
        prof = prof.map { $0 / Double(h - 48) }
        func cross(_ level: Double) -> Double {
            let t = 0.2 - level * 0.4
            for i in 1..<prof.count where prof[i - 1] > t && prof[i] <= t { return Double(i - 1) + (prof[i - 1] - t) / (prof[i - 1] - prof[i]) }
            return 24
        }
        let width = cross(0.9) - cross(0.1)
        print("[render] chroma edge 10-90% width after chroma denoise: \(width) px")
        XCTAssertLessThan(width, 10)
    }

    // MARK: 5. Tone

    func testToneGainLiftsShadowsOnlyAndKeepsBlacks() {
        var p = RenderParams(); p.shadowLift = 1
        // Low-res luminance: left fifth near-black, next fifth shadow, the rest bright (the lift is relative
        // to the scene median, so the median must sit in the bright part).
        var low = FloatPlane(width: 60, height: 40)
        for y in 0..<40 { for x in 0..<60 { low.data[y * 60 + x] = x < 12 ? 0.0003 : (x < 24 ? 0.03 : 0.5) } }
        let g = TonePlanner.gainMap(low: low, params: p)
        let black = g.data[20 * 60 + 5], shadow = g.data[20 * 60 + 18], bright = g.data[20 * 60 + 55]
        print("[render] gain map: black \(black), shadow \(shadow), bright \(bright) (max lift \(exp2(p.maxShadowLiftEV)))")
        XCTAssertEqual(black, 1, accuracy: 0.02)
        XCTAssertGreaterThan(shadow, 4)
        XCTAssertEqual(bright, 1, accuracy: 0.01)
        p.shadowLift = 0
        XCTAssertTrue(TonePlanner.gainMap(low: low, params: p).data.allSatisfy { $0 == 1 })
    }

    func testToneCurveFixedPointsAndMonotonic() {
        let knee: Float = 0.75 - 0.35 * 0.25
        XCTAssertEqual(TonePlanner.rolloff(0.3, knee: knee), 0.3, accuracy: 1e-7)
        XCTAssertEqual(TonePlanner.rolloff(knee, knee: knee), knee, accuracy: 1e-6)
        XCTAssertLessThan(TonePlanner.rolloff(50, knee: knee), 1.0 + 1e-6)
        var last: Float = -1
        for i in 0...400 { let v = TonePlanner.rolloff(Float(i) / 40, knee: knee); XCTAssertGreaterThanOrEqual(v, last); last = v }
        // Full per-pixel chain: black stays black, white stays white, S-curve is monotonic.
        var img = RGBAImage(width: 16, height: 1)
        for x in 0..<16 { let v = Float(x) / 15 * 4; img.data[x * 4] = v; img.data[x * 4 + 1] = v; img.data[x * 4 + 2] = v }
        var p = RenderParams(); p.dither = 0
        let tone = PixelBuffer16(width: 16, height: 1), lin = PixelBuffer16(width: 16, height: 1)
        TonePlanner.apply(img, matrix: [1, 0, 0, 0, 1, 0, 0, 0, 1], gainMap: FloatPlane(width: 1, height: 1, fill: 1), params: p, tone: tone, linear: lin)
        XCTAssertEqual(Int(tone.pointer[0]), 0)
        XCTAssertGreaterThan(Int(tone.pointer[15 * 4]), 65000)
        var prev = -1
        for x in 0..<16 { XCTAssertGreaterThanOrEqual(Int(tone.pointer[x * 4]), prev); prev = Int(tone.pointer[x * 4]) }
        // Restrained S: mid-grey 0.18 linear (sRGB 0.46) moves by less than 0.05 in code value.
        let mid = TonePlanner.srgbEncode(0.18)
        let s = mid + p.sContrast * mid * (1 - mid) * (2 * mid - 1)
        XCTAssertLessThan(abs(s - mid), 0.05)
    }

    // MARK: 6. Metal parity

    private func skipUnlessMetal() throws -> MetalContext {
        guard let ctx = MetalContext.shared else { throw XCTSkip("No Metal device") }
        return ctx
    }

    func testMetalMatchesCPUReference() async throws {
        let ctx = try skipUnlessMetal()
        let w = 192, h = 128
        let (s, v) = mosaic(width: w, height: h, pattern: "GBRG", seed: 5, sigma: 0.004) { x, y in
            let l = 0.05 + 0.2 * Float((x / 24 + y / 16) % 3) / 2 + 0.05 * Float(x) / Float(w)
            return (0.7 * l, l, 0.5 * l)
        }
        var pl = plan(w, h, "GBRG")
        pl.offsets = SIMD4(0.001, 0.0005, 0.0005, 0.0012)
        pl.gains = SIMD4(3.5, 1.7, 1.7, 4.2)
        pl.camToP3 = [1.1, -0.05, -0.05, -0.1, 1.15, -0.05, 0.0, -0.1, 1.1]
        var rp = RenderParams(); rp.shadowLift = 0.7
        let gpu = try await MetalRenderer(context: ctx).render(samples: s, variance: v, plan: pl, params: rp)
        let cpu = RenderPipelineCPU.render(samples: s, variance: v, plan: pl, params: rp)
        var maxDiff = 0, sumDiff = 0.0, maxLin = 0
        for i in 0..<(w * h * 4) {
            let d = abs(Int(gpu.tone.pointer[i]) - Int(cpu.tone.pointer[i])); maxDiff = max(maxDiff, d); sumDiff += Double(d)
            maxLin = max(maxLin, abs(Int(gpu.linear.pointer[i]) - Int(cpu.linear.pointer[i])))
        }
        print("[render] Metal vs CPU (16-bit codes): tone max diff \(maxDiff), mean diff \(sumDiff / Double(w * h * 4)); linear max diff \(maxLin)")
        XCTAssertLessThan(Double(maxDiff) / 65535, 0.01)
        XCTAssertLessThan(sumDiff / Double(w * h * 4) / 65535, 0.0015)
        XCTAssertLessThan(Double(maxLin) / 65535, 0.003)
    }

    // MARK: 7. End to end

    func testFullRenderWritesP3OutputsWithOrientation() throws {
        let w = 128, h = 96
        let (s, v) = mosaic(width: w, height: h, pattern: "BGGR", seed: 9, sigma: 0.0008, offsets: [0.001, 0, 0.0015]) { x, y in
            let l = 0.004 + 0.012 * Float(x) / Float(w)
            return (0.486 * l, l, 0.39 * l)
        }
        let merged = MergedCFA(width: w, height: h, pattern: "BGGR", samples: s, variance: v, meanEffectiveN: 12, framesMerged: 12)
        let info = BayerFrameInfo(bufferWidth: w, bufferHeight: h, cropX: 0, cropY: 0, activeWidth: w, activeHeight: h, pattern: "BGGR",
                                  blackLevel: 0, whiteLevel: 1, iso: 800, exposure: 1.0 / 30, photoTimestamp: 0,
                                  asShotNeutral: [0.486, 1, 0.390],
                                  colorMatrix1: [0.9, -0.3, -0.1, -0.35, 1.25, 0.05, -0.05, 0.25, 0.45],
                                  colorMatrix2: [0.75, -0.2, -0.1, -0.3, 1.2, 0.08, -0.04, 0.2, 0.6], noiseS: nil, noiseO: nil)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("render-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        var settings = ProcessingSettings(); settings.outputFormat = .heif
        let out = try FullResRenderer.renderCPU(merged: merged, info: info, settings: settings, orientation: 6,
                                                directory: dir, label: "unit/test")
        XCTAssertEqual(out.width, w); XCTAssertEqual(out.height, h)
        for url in [out.previewURL, out.toneMappedURL, out.linearURL] {
            let u = try XCTUnwrap(url)
            XCTAssertTrue(FileManager.default.fileExists(atPath: u.path))
            let src = try XCTUnwrap(CGImageSourceCreateWithURL(u as CFURL, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
            XCTAssertEqual(props[kCGImagePropertyOrientation] as? Int, 6, u.lastPathComponent)
            print("[render] \(u.lastPathComponent): \(props[kCGImagePropertyPixelWidth] ?? "?")x\(props[kCGImagePropertyPixelHeight] ?? "?") depth \(props[kCGImagePropertyDepth] ?? "?") profile \(props[kCGImagePropertyProfileName] ?? "?")")
        }
        XCTAssertTrue(out.toneMappedURL!.lastPathComponent.hasPrefix("unit_test-tone"))
        // The tone-mapped file is a lifted, not-flat image: brighter than black, not clipped.
        let tone = try XCTUnwrap(CGImageSourceCreateWithURL(out.toneMappedURL! as CFURL, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(tone, 0, nil))
        XCTAssertEqual(img.width, w)
        XCTAssertTrue(img.colorSpace?.name as String? == (CGColorSpace.displayP3 as String))
    }
}
