//
//  TileAligner.swift
//  Nova Bloom
//
//  Phase 4: coarse-to-fine tile registration of a moving luma pyramid against a reference pyramid.
//  Output vectors are in base-level (half-resolution) pixels: reference p <-> moving p + v.
//

import Foundation
import simd

struct TileAlignerConfig {
    /// Tile size at the base (half-res) level. Coarser levels use max(tileSize, 16).
    var tileSize = 16
    var levels = 4
    /// Search radius (pixels of the coarsest level) around each centre candidate (gyro seed and zero).
    var coarseRadius = 8
    /// Refinement radius around each candidate, indexed by level (0 = finest); last value reused.
    var refineRadius = [1, 1, 2]
    /// Levels >= this use L2 cost, finer levels use L1.
    var l2FromLevel = 2
    /// Prior strength: cost penalty per pixel of distance from the interpolated coarse vector, in units of
    /// (tile pixels x noise std) for L1 or (tile pixels x noise variance) for L2.
    var penaltyWeight: Float = 0.05
    /// Tiles with gradient energy below `flatFactor * noiseVariance` are "flat" (no reliable match).
    var flatFactor: Float = 6
    /// Residual / allowed-residual ratio at which confidence starts to fall and where it reaches 0.
    var confidenceLow: Float = 1.0
    var confidenceHigh: Float = 3.0
    /// Maximum confidence for flat tiles (their vector is the interpolated neighbour/global estimate).
    var flatConfidenceCap: Float = 0.5
    /// Fraction of ref gradient energy allowed as residual (covers ~0.4 px subpixel error).
    var gradientAllowance: Float = 0.15
}

/// Global (affine) motion estimated at the coarsest level, in base-level pixels about the image centre.
struct GlobalMotion {
    var translation: SIMD2<Float> = .zero
    /// Row-major [a b; c d]: displacement = translation + M * (p - centre).
    var matrix: SIMD4<Float> = .zero
    var centre: SIMD2<Float> = .zero
    var rotationRadians: Float { (matrix.z - matrix.y) / 2 }

    func displacement(x: Float, y: Float) -> SIMD2<Float> {
        let dx = x - centre.x, dy = y - centre.y
        return SIMD2<Float>(translation.x + matrix.x * dx + matrix.y * dy,
                            translation.y + matrix.z * dx + matrix.w * dy)
    }
}

struct AlignmentResult {
    var field: AlignmentField
    var global: GlobalMotion
}

enum TileAligner {
    private struct LevelResult {
        var nx: Int, ny: Int, ts: Int
        var vectors: [SIMD2<Float>]
        var cost: [Float]
        var confidence: [Float]
    }

    static func align(reference: LumaPyramid, moving: LumaPyramid, seed: GyroSeed?,
                      noiseVariance: Float, config: TileAlignerConfig = TileAlignerConfig()) -> AlignmentResult {
        let levelCount = max(1, min(config.levels, min(reference.levels.count, moving.levels.count)))
        let w0 = reference.width, h0 = reference.height
        let sigma2 = max(noiseVariance, 1e-9)
        var global = GlobalMotion(centre: SIMD2<Float>(Float(w0) / 2, Float(h0) / 2))
        var prev: LevelResult?

        for l in stride(from: levelCount - 1, through: 0, by: -1) {
            let ts = l == 0 ? config.tileSize : max(config.tileSize, 16)
            let sigmaL2 = sigma2 / Float(1 << (2 * l))
            let res = alignLevel(level: l, finest: l == 0, tileSize: ts, ref: reference.levels[l], mov: moving.levels[l],
                                 prev: prev, global: global, seed: seed, sigma2: sigmaL2, config: config)
            if l == levelCount - 1 { global = fitGlobal(res, level: l, centre: global.centre, config: config) }
            prev = res
        }
        let r = prev!
        let field = AlignmentField(tileSize: r.ts, tilesX: r.nx, tilesY: r.ny, vectors: r.vectors, confidence: r.confidence)
        return AlignmentResult(field: field, global: global)
    }

    // MARK: Global fit (coarsest level)

    private static func fitGlobal(_ lr: LevelResult, level: Int, centre: SIMD2<Float>, config: TileAlignerConfig) -> GlobalMotion {
        let scale = Float(1 << level)
        var pts: [(Float, Float, SIMD2<Float>, Float)] = []   // dx, dy (base px from centre), vec (base px), weight
        var costs: [Float] = lr.cost.filter { $0.isFinite }
        costs.sort()
        let medCost = costs.isEmpty ? 0 : costs[costs.count / 2]
        for ty in 0..<lr.ny {
            for tx in 0..<lr.nx {
                let i = ty * lr.nx + tx
                guard lr.cost[i].isFinite, lr.confidence[i] > 0 else { continue }
                // confidence at coarse levels stores texture weight (1 textured, 0 flat)
                let cxp = (Float(tx * lr.ts) + Float(lr.ts) / 2) * scale
                let cyp = (Float(ty * lr.ts) + Float(lr.ts) / 2) * scale
                let w: Float = lr.cost[i] <= 2 * medCost + 1e-9 ? 1 : 0.2
                pts.append((cxp - centre.x, cyp - centre.y, lr.vectors[i] * scale, w))
            }
        }
        func translationMedian() -> GlobalMotion {
            var g = GlobalMotion(centre: centre)
            if pts.isEmpty { return g }
            let xs = pts.map { $0.2.x }.sorted(), ys = pts.map { $0.2.y }.sorted()
            g.translation = SIMD2<Float>(xs[xs.count / 2], ys[ys.count / 2])
            return g
        }
        guard pts.count >= 6 else { return translationMedian() }

        func solve(_ use: [Bool]) -> GlobalMotion? {
            // Weighted LS: v = t + A d with design [1, dx, dy].
            var m = [Double](repeating: 0, count: 9)
            var bx = [Double](repeating: 0, count: 3), by = [Double](repeating: 0, count: 3)
            var n = 0
            for (k, p) in pts.enumerated() where use[k] {
                let d = [1.0, Double(p.0), Double(p.1)]
                let w = Double(p.3)
                for r in 0..<3 {
                    for c in 0..<3 { m[r * 3 + c] += w * d[r] * d[c] }
                    bx[r] += w * d[r] * Double(p.2.x); by[r] += w * d[r] * Double(p.2.y)
                }
                n += 1
            }
            guard n >= 6, let sx = solve3(m, bx), let sy = solve3(m, by) else { return nil }
            var g = GlobalMotion(centre: centre)
            g.translation = SIMD2<Float>(Float(sx[0]), Float(sy[0]))
            g.matrix = SIMD4<Float>(Float(sx[1]), Float(sx[2]), Float(sy[1]), Float(sy[2]))
            // Reject implausible fits (more than ~8% scale/shear): stick to translation.
            if max(abs(g.matrix.x), abs(g.matrix.w), abs(g.matrix.y), abs(g.matrix.z)) > 0.08 { return nil }
            return g
        }
        var use = [Bool](repeating: true, count: pts.count)
        guard var g = solve(use) else { return translationMedian() }
        for _ in 0..<2 {
            var res: [Float] = pts.map { simd_length($0.2 - g.displacement(x: $0.0 + centre.x, y: $0.1 + centre.y)) }
            let sortedRes = res.sorted()
            let thr = max(2 * scale, 3 * sortedRes[sortedRes.count / 2])
            for k in 0..<pts.count { use[k] = res[k] <= thr }
            res.removeAll()
            guard let g2 = solve(use) else { break }
            g = g2
        }
        return g
    }

    private static func solve3(_ a: [Double], _ b: [Double]) -> [Double]? {
        var m = a, v = b
        for c in 0..<3 {
            var p = c
            for r in (c + 1)..<3 where abs(m[r * 3 + c]) > abs(m[p * 3 + c]) { p = r }
            if abs(m[p * 3 + c]) < 1e-12 { return nil }
            if p != c { for k in 0..<3 { m.swapAt(c * 3 + k, p * 3 + k) }; v.swapAt(c, p) }
            for r in (c + 1)..<3 {
                let f = m[r * 3 + c] / m[c * 3 + c]
                for k in c..<3 { m[r * 3 + k] -= f * m[c * 3 + k] }
                v[r] -= f * v[c]
            }
        }
        var x = [Double](repeating: 0, count: 3)
        for r in stride(from: 2, through: 0, by: -1) {
            var s = v[r]
            for k in (r + 1)..<3 { s -= m[r * 3 + k] * x[k] }
            x[r] = s / m[r * 3 + r]
        }
        return x
    }

    // MARK: Per-level tile search

    @inline(__always)
    private static func windowCost(_ r: UnsafePointer<Float>, _ rw: Int, _ m: UnsafePointer<Float>, _ mw: Int,
                                   _ x0: Int, _ y0: Int, _ tw: Int, _ th: Int, _ dx: Int, _ dy: Int,
                                   _ l1: Bool, _ limit: Float) -> Float {
        var sum: Float = 0
        for y in 0..<th {
            let rr = r + (y0 + y) * rw + x0
            let mm = m + (y0 + y + dy) * mw + x0 + dx
            var s: Float = 0
            if l1 { for x in 0..<tw { s += abs(rr[x] - mm[x]) } }
            else { for x in 0..<tw { let d = rr[x] - mm[x]; s += d * d } }
            sum += s
            if sum >= limit { return sum }
        }
        return sum
    }

    @inline(__always)
    private static func inside(_ x0: Int, _ y0: Int, _ tw: Int, _ th: Int, _ dx: Int, _ dy: Int, _ w: Int, _ h: Int) -> Bool {
        x0 + dx >= 0 && y0 + dy >= 0 && x0 + dx + tw <= w && y0 + dy + th <= h
    }

    /// Mean squared difference between reference tile and bilinearly sampled moving tile at fractional offset.
    @inline(__always)
    private static func bilinearSSD(_ r: UnsafePointer<Float>, _ rw: Int, _ m: UnsafePointer<Float>, _ mw: Int, _ mh: Int,
                                    _ x0: Int, _ y0: Int, _ tw: Int, _ th: Int, _ vx: Float, _ vy: Float) -> Float? {
        let fx = vx.rounded(.down), fy = vy.rounded(.down)
        let ix = Int(fx), iy = Int(fy)
        guard x0 + ix >= 0, y0 + iy >= 0, x0 + ix + tw + 1 <= mw, y0 + iy + th + 1 <= mh else { return nil }
        let ax = vx - fx, ay = vy - fy
        let w00 = (1 - ax) * (1 - ay), w10 = ax * (1 - ay), w01 = (1 - ax) * ay, w11 = ax * ay
        var sum: Float = 0
        for y in 0..<th {
            let rr = r + (y0 + y) * rw + x0
            let m0 = m + (y0 + y + iy) * mw + x0 + ix
            let m1 = m0 + mw
            var s: Float = 0
            for x in 0..<tw {
                let v = w00 * m0[x] + w10 * m0[x + 1] + w01 * m1[x] + w11 * m1[x + 1]
                let d = rr[x] - v
                s += d * d
            }
            sum += s
        }
        return sum / Float(tw * th)
    }

    private static func textureEnergy(_ r: UnsafePointer<Float>, _ rw: Int, _ x0: Int, _ y0: Int, _ tw: Int, _ th: Int) -> Float {
        guard tw > 1, th > 1 else { return 0 }
        var s: Float = 0
        for y in 0..<(th - 1) {
            let p = r + (y0 + y) * rw + x0
            for x in 0..<(tw - 1) {
                let gx = p[x + 1] - p[x], gy = p[x + rw] - p[x]
                s += gx * gx + gy * gy
            }
        }
        return s / Float((tw - 1) * (th - 1))
    }

    private static func alignLevel(level l: Int, finest: Bool, tileSize ts: Int, ref: LumaImage, mov: LumaImage,
                                   prev: LevelResult?, global: GlobalMotion, seed: GyroSeed?,
                                   sigma2: Float, config: TileAlignerConfig) -> LevelResult {
        let w = ref.width, h = ref.height
        let nx = (w + ts - 1) / ts, ny = (h + ts - 1) / ts
        var vectors = [SIMD2<Float>](repeating: .zero, count: nx * ny)
        var cost = [Float](repeating: .infinity, count: nx * ny)
        var conf = [Float](repeating: 0, count: nx * ny)
        let levelScale = Float(1 << l)
        let l1 = l < config.l2FromLevel
        let sigma = sigma2.squareRoot()
        let radius = prev == nil
            ? config.coarseRadius
            : config.refineRadius[min(l, config.refineRadius.count - 1)]
        let seedCentre: SIMD2<Float>? = prev == nil ? seed.map { $0.shift / levelScale } : nil

        ref.data.withUnsafeBufferPointer { rb in
        mov.data.withUnsafeBufferPointer { mb in
        vectors.withUnsafeMutableBufferPointer { vOut in
        cost.withUnsafeMutableBufferPointer { cOut in
        conf.withUnsafeMutableBufferPointer { fOut in
            let rp = rb.baseAddress!, mp = mb.baseAddress!
            DispatchQueue.concurrentPerform(iterations: ny) { ty in
                for tx in 0..<nx {
                    let i = ty * nx + tx
                    let x0 = tx * ts, y0 = ty * ts
                    let tw = min(ts, w - x0), th = min(ts, h - y0)
                    let n = Float(tw * th)
                    let cxL = Float(x0) + Float(tw) / 2, cyL = Float(y0) + Float(th) / 2

                    // Interpolated prediction from the coarser level.
                    var pred = SIMD2<Float>.zero
                    var cands: [SIMD2<Float>] = []
                    let g = global.displacement(x: cxL * levelScale, y: cyL * levelScale) / levelScale
                    if let p = prev {
                        let gxf = cxL / 2 / Float(p.ts) - 0.5, gyf = cyL / 2 / Float(p.ts) - 0.5
                        let i0 = Int(gxf.rounded(.down)), j0 = Int(gyf.rounded(.down))
                        let fx = gxf - Float(i0), fy = gyf - Float(j0)
                        func v(_ a: Int, _ b: Int) -> SIMD2<Float> {
                            p.vectors[min(max(b, 0), p.ny - 1) * p.nx + min(max(a, 0), p.nx - 1)] * 2
                        }
                        let v00 = v(i0, j0), v10 = v(i0 + 1, j0), v01 = v(i0, j0 + 1), v11 = v(i0 + 1, j0 + 1)
                        pred = (1 - fy) * ((1 - fx) * v00 + fx * v10) + fy * ((1 - fx) * v01 + fx * v11)
                        cands = [pred, v00, v10, v01, v11, g]
                    } else {
                        pred = g
                        cands = [SIMD2<Float>.zero]
                        if let s = seedCentre { cands.append(s) }
                        pred = cands.last!   // gyro seed (if any) is the tie-break prior
                    }

                    let tex = textureEnergy(rp, w, x0, y0, tw, th)
                    let flat = tex < config.flatFactor * sigma2

                    // Integer search around each unique candidate.
                    var seen = Set<Int>()
                    var best = Float.infinity, bestPos = (0, 0), bestRaw = Float.infinity
                    let predI = SIMD2<Float>(pred.x.rounded(), pred.y.rounded())
                    for c in cands {
                        let cx = Int(c.x.rounded()), cy = Int(c.y.rounded())
                        for dy in -radius...radius {
                            for dx in -radius...radius {
                                let px = cx + dx, py = cy + dy
                                let key = (py + 4096) * 8192 + (px + 4096)
                                if !seen.insert(key).inserted { continue }
                                guard inside(x0, y0, tw, th, px, py, w, h) else { continue }
                                let dist = simd_length(SIMD2<Float>(Float(px), Float(py)) - predI)
                                let pen = config.penaltyWeight * n * (l1 ? sigma : sigma2) * dist
                                let limit = best - pen
                                if limit <= 0 { continue }
                                let raw = windowCost(rp, w, mp, w, x0, y0, tw, th, px, py, l1, limit)
                                let total = raw + pen
                                if total < best { best = total; bestPos = (px, py); bestRaw = raw }
                            }
                        }
                    }

                    var vec = pred
                    var valid = bestRaw.isFinite
                    if valid && !flat {
                        vec = SIMD2<Float>(Float(bestPos.0), Float(bestPos.1))
                    }

                    if !finest {
                        vOut[i] = vec
                        cOut[i] = valid ? bestRaw / n : .infinity
                        fOut[i] = (valid && !flat) ? 1 : 0   // coarse: usable-for-global flag
                        continue
                    }

                    // Finest level: subpixel refinement (SSD parabola), then residual and confidence.
                    if valid && !flat {
                        var bx = bestPos.0, by = bestPos.1
                        func ssd(_ x: Int, _ y: Int) -> Float? {
                            inside(x0, y0, tw, th, x, y, w, h)
                                ? windowCost(rp, w, mp, w, x0, y0, tw, th, x, y, false, .infinity) / n : nil
                        }
                        var c0 = ssd(bx, by) ?? .infinity
                        for _ in 0..<2 {   // walk to the SSD minimum if it differs from the L1 minimum
                            var moved = false
                            for (ox, oy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                                if let c = ssd(bx + ox, by + oy), c < c0 { c0 = c; bx += ox; by += oy; moved = true; break }
                            }
                            if !moved { break }
                        }
                        var sx: Float = 0, sy: Float = 0
                        if let cl = ssd(bx - 1, by), let cr = ssd(bx + 1, by) {
                            let den = cl - 2 * c0 + cr
                            if den > 1e-12 { sx = min(0.5, max(-0.5, 0.5 * (cl - cr) / den)) }
                        }
                        if let cu = ssd(bx, by - 1), let cd = ssd(bx, by + 1) {
                            let den = cu - 2 * c0 + cd
                            if den > 1e-12 { sy = min(0.5, max(-0.5, 0.5 * (cu - cd) / den)) }
                        }
                        vec = SIMD2<Float>(Float(bx) + sx, Float(by) + sy)
                    }

                    var confidence: Float = 0
                    var finalCost: Float = .infinity
                    if valid, let r2 = bilinearSSD(rp, w, mp, w, h, x0, y0, tw, th, vec.x, vec.y) {
                        finalCost = r2
                        let signalG = max(0, tex - 4 * sigma2)
                        let allowed = 2.4 * sigma2 + config.gradientAllowance * signalG
                        let ratio = r2 / allowed
                        confidence = 1 - min(1, max(0, (ratio - config.confidenceLow) / (config.confidenceHigh - config.confidenceLow)))
                        if flat { confidence = min(confidence, config.flatConfidenceCap) }
                    } else {
                        valid = false
                    }
                    vOut[i] = vec
                    cOut[i] = finalCost
                    fOut[i] = valid ? confidence : 0
                }
            }
        }}}}}
        return LevelResult(nx: nx, ny: ny, ts: ts, vectors: vectors, cost: cost, confidence: conf)
    }
}
