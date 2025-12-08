//
//  AlignmentTests.swift
//  Nova BloomTests
//
//  Phase 4: handheld alignment (tile aligner, gyro seed, reference selector) on synthetic data.
//

import XCTest
import simd
@testable import Nova_Bloom

final class AlignmentTests: XCTestCase {
    private struct RNG {
        var s: UInt64
        mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
        mutating func gauss() -> Double { let u = max(next(), 1e-12), v = next(); return (-2 * log(u)).squareRoot() * cos(2 * Double.pi * v) }
    }

    /// Analytic textured scene (sum of sinusoids with 1/f amplitude) so subpixel shifts are exact.
    private struct Scene {
        var comps: [(fx: Double, fy: Double, ph: Double, a: Double)] = []
        init(seed: UInt64) {
            var r = RNG(s: seed)
            for _ in 0..<60 {
                let f = 0.004 + r.next() * 0.22, th = r.next() * 2 * Double.pi
                comps.append((f * cos(th), f * sin(th), r.next() * 2 * Double.pi, 0.25 / (f / 0.01 + 1)))
            }
        }
        func value(_ x: Double, _ y: Double) -> Double {
            var v = 0.35
            for c in comps { v += c.a * sin(2 * Double.pi * (c.fx * x + c.fy * y) + c.ph) }
            v += 0.06 * tanh(3 * sin(0.013 * x + 0.007 * y))
            return min(0.95, max(0.02, v))
        }
    }

    private let W = 1008, H = 756
    private let noiseS = 5e-4, noiseO = 2.5e-6
    private var noiseVar: Float { Float(noiseS * 0.35 + noiseO) }

    private func render(_ scene: Scene, w: Int? = nil, h: Int? = nil, seed: UInt64,
                        map: (Double, Double) -> (Double, Double) = { ($0, $1) }) -> LumaImage {
        let w = w ?? W, h = h ?? H
        var rng = RNG(s: seed)
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let p = map(Double(x), Double(y))
                let v = scene.value(p.0, p.1)
                out[y * w + x] = Float(v + (noiseS * v + noiseO).squareRoot() * rng.gauss())
            }
        }
        return LumaImage(width: w, height: h, data: out)
    }

    private func errors(_ f: AlignmentField, minConf: Float = 0.5, truth: (Double, Double) -> (Double, Double)) -> [Double] {
        var e: [Double] = []
        for ty in 0..<f.tilesY {
            for tx in 0..<f.tilesX {
                let i = ty * f.tilesX + tx
                guard f.confidence[i] >= minConf else { continue }
                let cx = Double(tx * f.tileSize + f.tileSize / 2), cy = Double(ty * f.tileSize + f.tileSize / 2)
                let t = truth(cx, cy)
                e.append(hypot(Double(f.vectors[i].x) - t.0, Double(f.vectors[i].y) - t.1))
            }
        }
        return e.sorted()
    }

    func testSubpixelTranslations() {
        let scene = Scene(seed: 7)
        let ref = LumaPyramid(base: render(scene, seed: 1))
        for (vx, vy) in [(3.4, -2.7), (-11.25, 7.6), (0.5, 0.5), (23.3, -17.8)] {
            let mov = LumaPyramid(base: render(scene, seed: 2) { ($0 - vx, $1 - vy) })
            let f = BurstAligner.align(reference: ref, moving: mov, seed: nil, noiseVariance: noiseVar)
            let e = errors(f) { _, _ in (vx, vy) }
            XCTAssertGreaterThan(e.count, f.vectors.count / 2)
            XCTAssertLessThan(e[e.count / 2], 0.5, "median error for shift (\(vx),\(vy))")
            XCTAssertLessThan(e[Int(Double(e.count) * 0.95)], 0.5, "p95 error for shift (\(vx),\(vy))")
        }
    }

    func testSmallRotation() {
        let scene = Scene(seed: 7)
        let ref = LumaPyramid(base: render(scene, seed: 1))
        let th = 0.5 * Double.pi / 180, t = (5.3, -3.1), cx = Double(W) / 2, cy = Double(H) / 2
        let c = cos(th), s = sin(th)
        let mov = LumaPyramid(base: render(scene, seed: 3) { qx, qy in
            let dx = qx - cx - t.0, dy = qy - cy - t.1
            return (cx + c * dx + s * dy, cy - s * dx + c * dy)
        })
        let f = BurstAligner.align(reference: ref, moving: mov, seed: nil, noiseVariance: noiseVar)
        let e = errors(f) { x, y in (cx + c * (x - cx) - s * (y - cy) + t.0 - x, cy + s * (x - cx) + c * (y - cy) + t.1 - y) }
        XCTAssertLessThan(e[e.count / 2], 0.5)
        XCTAssertLessThan(e[Int(Double(e.count) * 0.95)], 1.0)
    }

    func testMovingPatchGetsLowConfidence() {
        let scene = Scene(seed: 7)
        let ref = LumaPyramid(base: render(scene, seed: 1))
        var mov = render(scene, seed: 5) { ($0 - 4.2, $1 + 1.7) }
        let px0 = 400, py0 = 300, pw = 100, ph = 80
        let patch = render(Scene(seed: 99), w: pw, h: ph, seed: 6)
        for y in 0..<ph { for x in 0..<pw { mov.data[(py0 + y) * W + px0 + x] = patch.data[y * pw + x] } }
        let f = BurstAligner.align(reference: ref, moving: LumaPyramid(base: mov), seed: nil, noiseVariance: noiseVar)
        var inside: [Float] = [], outside: [Float] = []
        for ty in 0..<f.tilesY {
            for tx in 0..<f.tilesX {
                let x0 = tx * 16, y0 = ty * 16, i = ty * f.tilesX + tx
                if x0 >= px0 + 20 && x0 + 16 <= px0 + pw - 20 && y0 >= py0 + 20 && y0 + 16 <= py0 + ph - 20 { inside.append(f.confidence[i]) }
                else if abs(x0 - px0) > 80 && abs(y0 - py0) > 80 && x0 > 60 && y0 > 60 && x0 < W - 80 && y0 < H - 80 { outside.append(f.confidence[i]) }
            }
        }
        XCTAssertFalse(inside.isEmpty)
        XCTAssertLessThan(inside.max() ?? 1, 0.3)
        XCTAssertGreaterThan(outside.reduce(0, +) / Float(outside.count), 0.9)
    }

    func testBordersHaveZeroConfidenceWhenWindowLeavesImage() {
        let scene = Scene(seed: 7)
        let ref = LumaPyramid(base: render(scene, seed: 1))
        let vx = 20.0
        let mov = LumaPyramid(base: render(scene, seed: 2) { ($0 - vx, $1) })
        let f = BurstAligner.align(reference: ref, moving: mov, seed: nil, noiseVariance: noiseVar)
        // Rightmost tiles would need data beyond the right edge of the moving frame.
        for ty in 0..<f.tilesY {
            XCTAssertEqual(f.confidence[ty * f.tilesX + f.tilesX - 1], 0, "tile row \(ty)")
        }
    }

    func testGyroSeedKnownRotation() {
        let f = GyroSeed.focalLengthPx(equivalent35mm: 24, imageWidth: 2016, imageHeight: 1512)
        let phi = 0.01
        let seed = GyroSeed.make(attitudeReference: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1),
                                 attitudeMoving: simd_quatd(angle: phi, axis: SIMD3<Double>(1, 0, 0)),
                                 focalLengthPx: f, width: 2016, height: 1512)
        XCTAssertEqual(Double(seed.shift.x), f * tan(phi), accuracy: 0.01)
        XCTAssertEqual(Double(seed.shift.y), 0, accuracy: 0.01)
        // A rotation about the optical axis leaves the centre fixed but moves the corners.
        let roll = GyroSeed.make(attitudeReference: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1),
                                 attitudeMoving: simd_quatd(angle: 0.01, axis: SIMD3<Double>(0, 0, 1)),
                                 focalLengthPx: f, width: 2016, height: 1512)
        XCTAssertEqual(simd_length(roll.shift), 0, accuracy: 0.01)
        XCTAssertGreaterThan(roll.maxDisplacement, 5)
    }

    func testGyroSeedInterpolatesMotionJSON() throws {
        let phi = 0.01
        let json = """
        [{"timestamp":1.0,"attitude":[0,0,0,1],"rotationRate":[0,0,0],"userAcceleration":[0,0,0]},
         {"timestamp":2.0,"attitude":[\(sin(phi / 2)),0,0,\(cos(phi / 2))],"rotationRate":[0,0,0],"userAcceleration":[0,0,0]}]
        """.data(using: .utf8)!
        let samples = GyroSeed.decodeSamples(json)
        XCTAssertEqual(samples.count, 2)
        let f = 1400.0
        let s = try XCTUnwrap(GyroSeed.make(samples: samples, referenceTime: 1.0, frameTime: 1.5, focalLengthPx: f, width: 2016, height: 1512))
        XCTAssertEqual(Double(s.shift.x), f * tan(phi / 2), accuracy: 0.05)
        XCTAssertNil(GyroSeed.make(samples: samples, referenceTime: 1.0, frameTime: 9.0, focalLengthPx: f, width: 2016, height: 1512))
    }

    func testSeedCentresLargeSearch() {
        let scene = Scene(seed: 7)
        let ref = LumaPyramid(base: render(scene, seed: 1))
        let vx = 90.0
        let mov = LumaPyramid(base: render(scene, seed: 8) { ($0 - vx, $1) })
        let seed = GyroSeed(rotation: matrix_identity_double3x3, homography: matrix_identity_double3x3,
                            shift: SIMD2<Float>(86, 3), maxDisplacement: 90, width: W, height: H)
        let f = BurstAligner.align(reference: ref, moving: mov, seed: seed, noiseVariance: noiseVar)
        let e = errors(f) { _, _ in (vx, 0) }
        XCTAssertGreaterThan(e.count, 100)
        XCTAssertLessThan(e[e.count / 2], 0.5)
    }

    func testReferenceSelectorPicksSharpFrame() {
        let sharp = LumaPyramid(base: render(Scene(seed: 7), seed: 1))
        var b = sharp.base
        var t = b.data
        for y in 2..<(H - 2) { for x in 2..<(W - 2) { var s: Float = 0; for k in -2...2 { s += b.data[y * W + x + k] }; t[y * W + x] = s / 5 } }
        b.data = t
        let blur = LumaPyramid(base: b)
        XCTAssertEqual(ReferenceSelector.select(from: [blur, sharp, blur]), 1)
        XCTAssertEqual(ReferenceSelector.select(from: [sharp, blur, blur]), 0)
    }

    func testCFALumaBuilder() {
        let bw = 8, bh = 6
        var cfa = [UInt16](repeating: 0, count: bw * bh)
        for i in 0..<cfa.count { cfa[i] = UInt16(100 + 4 * (i % 5)) }
        let info = BayerFrameInfo(bufferWidth: bw, bufferHeight: bh, cropX: 2, cropY: 0, activeWidth: 4, activeHeight: 6,
                                  pattern: "BGGR", blackLevel: 100, whiteLevel: 500, iso: 100, exposure: 0.01,
                                  photoTimestamp: 0, asShotNeutral: [], colorMatrix1: [], colorMatrix2: [],
                                  noiseS: nil, noiseO: nil)
        let p = LumaPyramid.make(cfa: cfa, info: info)
        XCTAssertEqual(p.width, 2); XCTAssertEqual(p.height, 3)
        let sum = [cfa[2], cfa[3], cfa[2 + bw], cfa[3 + bw]].reduce(0) { $0 + Int($1) }
        XCTAssertEqual(p.base.data[0], (Float(sum) - 400) / 1600, accuracy: 1e-6)
    }
}
