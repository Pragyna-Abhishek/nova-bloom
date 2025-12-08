//
//  DemosaicCPU.swift
//  Nova Bloom
//
//  Reference full-resolution Malvar-He-Cutler (5x5, gradient-corrected linear) demosaic for any of
//  the four Bayer patterns. The Metal kernel `rd_demosaic` mirrors this file.
//
//  - Anti-overshoot: every interpolated value is clamped to the range of the same-colour samples it
//    is computed from (4 cross greens, 4 diagonal reds/blues, 2 horizontal or vertical neighbours).
//    Linear ramps stay exact (they lie inside that range); hard edges cannot ring beyond their levels.
//  - Black offsets and the white-balance * exposure gains are applied per CFA site first
//    (WB before demosaic avoids colour fringes at saturated edges).
//  - Borders use mirror-101 reflection (-1 -> 1, w -> w-2), which keeps the CFA parity, so the 5x5
//    kernels stay valid up to the edge.
//  - Output alpha = noise sigma of the demosaiced luma, from the local mosaic variance
//    (3x3 mean of gain^2 * variance) times RenderConstants.lumaSigmaScale.
//

import Foundation

enum DemosaicCPU {
    /// Reflection of an index into 0..<n without repeating the edge sample.
    @inline(__always) static func reflect(_ i: Int, _ n: Int) -> Int {
        i < 0 ? -i : (i >= n ? 2 * n - 2 - i : i)
    }

    static func run(samples: [Float], variance: [Float], plan: RenderPlan) -> RGBAImage {
        let w = plan.width, h = plan.height
        var out = RGBAImage(width: w, height: h)
        let pR = Int(plan.pos[0]), pB = Int(plan.pos[3])
        let offs = [plan.offsets[0], plan.offsets[1], plan.offsets[2], plan.offsets[3]]
        let gains = [plan.gains[0], plan.gains[1], plan.gains[2], plan.gains[3]]
        let sigmaScale = RenderConstants.lumaSigmaScale
        let hasVar = variance.count >= w * h

        // Site -> channel slot (0 R, 1 G1, 2 G2, 3 B) per quad position.
        var slot = [Int](repeating: 0, count: 4)
        for c in 0..<4 { slot[Int(plan.pos[c])] = c }

        // Pre-scaled mosaic and variance (same operation order as the Metal kernel).
        var sc = [Float](repeating: 0, count: w * h)
        var vs = [Float](repeating: 0, count: hasVar ? w * h : 0)
        sc.withUnsafeMutableBufferPointer { scp in vs.withUnsafeMutableBufferPointer { vsp in
            samples.withUnsafeBufferPointer { s in variance.withUnsafeBufferPointer { v in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let c = slot[(y & 1) * 2 + (x & 1)]
                        scp[y * w + x] = (s[y * w + x] - offs[c]) * gains[c]
                        if hasVar { vsp[y * w + x] = v[y * w + x] * gains[c] * gains[c] }
                    }
                }
            } }
        } }

        sc.withUnsafeBufferPointer { s in vs.withUnsafeBufferPointer { v in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let ym2 = reflect(y - 2, h) * w, ym1 = reflect(y - 1, h) * w, y0 = y * w
                let yp1 = reflect(y + 1, h) * w, yp2 = reflect(y + 2, h) * w
                for x in 0..<w {
                    let xm2 = reflect(x - 2, w), xm1 = reflect(x - 1, w), xp1 = reflect(x + 1, w), xp2 = reflect(x + 2, w)
                    let c = s[y0 + x]
                    // Neighbour groups.
                    let n1 = s[ym1 + x], s1 = s[yp1 + x], w1 = s[y0 + xm1], e1 = s[y0 + xp1]
                    let n2 = s[ym2 + x], s2 = s[yp2 + x], w2 = s[y0 + xm2], e2 = s[y0 + xp2]
                    let d = s[ym1 + xm1] + s[ym1 + xp1] + s[yp1 + xm1] + s[yp1 + xp1]
                    let cross1 = n1 + s1 + w1 + e1
                    let q = (y & 1) * 2 + (x & 1)
                    var r: Float, g: Float, b: Float
                    if q == pR || q == pB {
                        // Green at a red/blue site and the opposite colour on the diagonal.
                        let gg = (4 * c + 2 * cross1 - (n2 + s2 + w2 + e2)) * 0.125
                        let diag = (6 * c + 2 * d - 1.5 * (n2 + s2 + w2 + e2)) * 0.125
                        g = min(max(gg, min(min(n1, s1), min(w1, e1))), max(max(n1, s1), max(w1, e1)))
                        let dn = s[ym1 + xm1], dne = s[ym1 + xp1], ds = s[yp1 + xm1], dse = s[yp1 + xp1]
                        let dOpp = min(max(diag, min(min(dn, dne), min(ds, dse))), max(max(dn, dne), max(ds, dse)))
                        if q == pR { r = c; b = dOpp } else { b = c; r = dOpp }
                    } else {
                        g = c
                        // Kernel H: wanted colour on the left/right; kernel V: above/below.
                        let h5 = (5 * c + 4 * (w1 + e1) - (w2 + e2) - d + 0.5 * (n2 + s2)) * 0.125
                        let v5 = (5 * c + 4 * (n1 + s1) - (n2 + s2) - d + 0.5 * (w2 + e2)) * 0.125
                        let redInRow = (pR >> 1) == (y & 1)
                        let hc = min(max(h5, min(w1, e1)), max(w1, e1)), vc = min(max(v5, min(n1, s1)), max(n1, s1))
                        if redInRow { r = hc; b = vc } else { r = vc; b = hc }
                    }
                    // Noise sigma of the luma from the 3x3 mean variance.
                    var a: Float = 0
                    if hasVar {
                        let vsum = v[ym1 + xm1] + v[ym1 + x] + v[ym1 + xp1] + v[y0 + xm1] + v[y0 + x] + v[y0 + xp1]
                            + v[yp1 + xm1] + v[yp1 + x] + v[yp1 + xp1]
                        a = max(vsum * (1.0 / 9.0), 0).squareRoot() * sigmaScale
                    }
                    let i = (y * w + x) * 4
                    o[i] = r; o[i + 1] = g; o[i + 2] = b; o[i + 3] = a
                }
            }
        } } }
        return out
    }
}
