//
//  ChromaNoise.swift
//  Nova Bloom
//
//  Coarse colour-noise removal for moderately dark stacks (merged SNR ~1...20). The classic chroma
//  stage (DenoiseCPU, 4x4 grid, +-16 px bilateral) cleans fine colour grain, but in a 24 x 1 s dim-room
//  stack the visible defect is red/green blotches 10-60 px across: chroma noise that the demosaic, the
//  merge and alignment have made spatially correlated. This stage removes it at those scales.
//
//  1. 8x8 block means of Y, C1 = R - Y, C2 = B - Y (same colour space as DenoiseCPU; `rd_ll_down`).
//  2. Laplacian pyramid of C1 and C2 down to ~8 cells. The noise of each band is *measured*: median
//     absolute band value over luma-flat cells, relative to the sigma propagated from the per-pixel
//     noise (alpha). Correlated noise shows up as a factor > 1 at the coarse bands, which a purely
//     predicted sigma would miss.
//  3. Per-band local Wiener shrinkage on the joint C1/C2 power (a colour edge in either channel keeps
//     both), over-shrunk by `overshrink * strength`. The top (coarsest) level is kept as is, so the
//     overall colour and white balance do not move.
//  4. Full resolution (`rd_cn_apply` / `apply`): the block-scale noise estimate (raw - denoised chroma)
//     is upsampled with a luma-guided bilinear and subtracted from each pixel's chroma. Y is untouched,
//     so brightness is unchanged, and chroma finer than a block is left for the classic stage.
//
//  Strength comes from the merged SNR (`ChromaNoise.strength`), 0 skips the stage (bit-identical output).
//

import Foundation

enum ChromaNoise {
    /// Merged SNR (see LowLight.snr) at and below which the stage is at full strength / above which it is off.
    static let snrFull: Double = 3
    static let snrOff: Double = 20
    static let block = 8
    /// Shadow desaturation: chroma is faded out where the block mean of the *brightest channel* is this many
    /// pixel sigmas (smoothstep lo...hi of max(R,G,B)_block / sigma; the max of three noisy zero-mean channels
    /// sits ~0.15 sigma above zero in pure noise). Near-black areas hold only rectified noise whose colour is
    /// meaningless (green speckle after the large exposure gain); a block where any channel is clearly lit
    /// (a saturated red object has low luma) keeps its chroma.
    static let shadowLo: Float = 0.2
    static let shadowHi: Float = 0.6

    /// Chroma kept (0...1) for a pixel whose brightest-channel block mean is `yBlock`, pixel sigma `sigma`.
    @inline(__always) static func shadowKeep(yBlock: Float, sigma: Float, floor: Float = 0) -> Float {
        let t = min(max(((yBlock / max(sigma, 1e-12) - floor) - shadowLo) / (shadowHi - shadowLo), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func strength(snr: Double) -> Float {
        Float(1 - LowLight.smoothstep(snrFull, snrOff, snr))
    }
}

struct ChromaNoiseAnalysis {
    /// Interleaved (block Y, C1 noise, C2 noise, brightest-channel block mean) per block: subtract the chroma part at full resolution.
    var correction: [Float]
    /// Measured band noise / predicted band noise, finest band first (diagnostics).
    var bandFactors: [Float]
    /// Black level of the shadow-fade evidence in pixel sigmas: min(5th percentile of evidence / sigma, 0). Dark
    /// stacks sit below zero (pedestal uncertainty); the fade thresholds are relative to it.
    var evidenceFloor: Float = 0
}

enum ChromaNoiseCPU {
    typealias Plane = LowLightCPU.Plane

    static let minTopSize = 8
    /// Bands at 8, 16 and 32 px (the blotch scales); colour at 64 px and above is never touched.
    static let maxLevels = 4
    /// Multiples of the band's noise power shrunk away at strength 1.
    static let overshrink: Float = 3
    /// Extra over-shrink at low-light strength 1 (hopeless-SNR stacks: the blotch noise is far above the prediction).
    static let lowLightOvershrink: Float = 5
    /// Radius (blocks) of the neighbourhood used for the shadow-fade evidence.
    static let evidenceRadius = 2
    static let factorRange: ClosedRange<Float> = 0.5...6

    /// `low`: interleaved (Y, C1, C2, rms alpha) 8x8 block means (`LowLightCPU.blockDown` / `rd_ll_down`).
    static func analyse(low: [Float], lw: Int, lh: Int, strength: Float, overshrink: Float = ChromaNoiseCPU.overshrink) -> ChromaNoiseAnalysis {
        let n = lw * lh
        var y = Plane(w: lw, h: lh, d: [Float](repeating: 0, count: n))
        var c1 = y, c2 = y, sig = y
        let inv = LowLightCPU.blockNoiseFactor / Float(ChromaNoise.block * ChromaNoise.block).squareRoot() * LowLightCPU.chromaOverLuma
        for i in 0..<n {
            y.d[i] = low[i * 4]; c1.d[i] = low[i * 4 + 1]; c2.d[i] = low[i * 4 + 2]
            sig.d[i] = low[i * 4 + 3] * inv
        }
        var gy = [y], g1 = [c1], g2 = [c2], gs = [sig]
        while gy.count < maxLevels, min(gy.last!.w, gy.last!.h) >= 2 * minTopSize {
            gy.append(LowLightCPU.down(gy.last!)); g1.append(LowLightCPU.down(g1.last!))
            g2.append(LowLightCPU.down(g2.last!)); gs.append(LowLightCPU.downSigma(gs.last!))
        }
        var r1 = g1.last!, r2 = g2.last!
        var factors = [Float](repeating: 1, count: gy.count - 1)
        let over = overshrink * strength
        for k in stride(from: gy.count - 2, through: 0, by: -1) {
            let w = g1[k].w, h = g1[k].h, m = w * h
            let u1 = LowLightCPU.up(g1[k + 1], w: w, h: h), u2 = LowLightCPU.up(g2[k + 1], w: w, h: h)
            let uy = LowLightCPU.up(gy[k + 1], w: w, h: h)
            var b1 = [Float](repeating: 0, count: m), b2 = b1, by = b1
            for i in 0..<m { b1[i] = g1[k].d[i] - u1.d[i]; b2[i] = g2[k].d[i] - u2.d[i]; by[i] = gy[k].d[i] - uy.d[i] }
            let pred = gs[k].d.map { max(LowLightCPU.bandNoiseFactor * $0, 1e-12) }
            let f = bandFactor(chroma1: b1, chroma2: b2, luma: by, predicted: pred)
            factors[k] = f
            var p2 = [Float](repeating: 0, count: m)
            for i in 0..<m { p2[i] = 0.5 * (b1[i] * b1[i] + b2[i] * b2[i]) }
            let o1 = LowLightCPU.up(r1, w: w, h: h), o2 = LowLightCPU.up(r2, w: w, h: h)
            var n1 = o1, n2p = o2
            for yy in 0..<h { for xx in 0..<w {
                var p: Float = 0
                for dy in -1...1 { for dx in -1...1 {
                    p += p2[min(max(yy + dy, 0), h - 1) * w + min(max(xx + dx, 0), w - 1)]
                } }
                p /= 9
                let i = yy * w + xx
                let s = f * pred[i]
                let nz = s * s
                let sp = max(p - nz, 0)
                let gain = sp / (sp + over * nz + 1e-30)
                n1.d[i] += gain * b1[i]; n2p.d[i] += gain * b2[i]
            } }
            r1 = n1; r2 = n2p
        }
        let ys = boxMean(y, radius: evidenceRadius), c1s = boxMean(c1, radius: evidenceRadius), c2s = boxMean(c2, radius: evidenceRadius)
        var out = [Float](repeating: 0, count: n * 4)
        for i in 0..<n {
            out[i * 4] = y.d[i]; out[i * 4 + 1] = c1.d[i] - r1.d[i]; out[i * 4 + 2] = c2.d[i] - r2.d[i]
            // Colour-aware evidence for the shadow fade: the brightest channel's mean over a 5x5-block
            // neighbourhood (a saturated red object has little luma but a clearly lit red channel; the
            // smoothing lowers the noise of the decision 5x so dim but extended colour is recognised).
            out[i * 4 + 3] = ys.d[i] + max(c1s.d[i], c2s.d[i], -0.5 * (c1s.d[i] + c2s.d[i]))
        }
        var rel = [Float](repeating: 0, count: n)
        for i in 0..<n { rel[i] = out[i * 4 + 3] / max(low[i * 4 + 3], 1e-12) }
        let floor = min(LowLightCPU.percentile(rel, 0.05), 0)
        return ChromaNoiseAnalysis(correction: out, bandFactors: factors, evidenceFloor: floor)
    }

    /// Box mean over (2 radius + 1)^2 cells, edges clamped.
    static func boxMean(_ p: Plane, radius: Int) -> Plane {
        var o = p
        for y in 0..<p.h { for x in 0..<p.w {
            var s: Float = 0, n: Float = 0
            for dy in -radius...radius { for dx in -radius...radius {
                s += p.d[min(max(y + dy, 0), p.h - 1) * p.w + min(max(x + dx, 0), p.w - 1)]; n += 1
            } }
            o.d[y * p.w + x] = s / n
        } }
        return o
    }

    /// Measured / predicted noise of a chroma band: median |band| / predicted sigma over the cells whose
    /// luma band is at most its median (flat areas, where the chroma band is mostly noise), / 0.6745.
    static func bandFactor(chroma1: [Float], chroma2: [Float], luma: [Float], predicted: [Float]) -> Float {
        let ay = luma.map { abs($0) }
        let cut = LowLightCPU.percentile(ay, 0.5)
        var r: [Float] = []
        r.reserveCapacity(chroma1.count)
        for i in 0..<chroma1.count where ay[i] <= cut {
            r.append(abs(chroma1[i]) / predicted[i]); r.append(abs(chroma2[i]) / predicted[i])
        }
        guard r.count >= 16 else { return 1 }
        let f = LowLightCPU.percentile(r, 0.5) / 0.6745
        return min(max(f, factorRange.lowerBound), factorRange.upperBound)
    }

    /// Subtracts the block-scale chroma noise from every pixel (luma-guided bilinear, mirrors `rd_cn_apply`).
    static func apply(_ img: RGBAImage, correction: [Float], lw: Int, lh: Int, strength: Float = 1, evidenceFloor: Float = 0) -> RGBAImage {
        var out = img
        let w = img.width, h = img.height
        let B = Float(ChromaNoise.block)
        img.data.withUnsafeBufferPointer { d in correction.withUnsafeBufferPointer { c in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let gy = (Float(y) + 0.5) / B - 0.5
                let y0 = Int(gy.rounded(.down)); let fy = gy - Float(y0)
                for x in 0..<w {
                    let gx = (Float(x) + 0.5) / B - 0.5
                    let x0 = Int(gx.rounded(.down)); let fx = gx - Float(x0)
                    let i = (y * w + x) * 4
                    let Y = DenoiseCPU.luma(d[i], d[i + 1], d[i + 2])
                    let sig = d[i + 3]
                    var a1: Float = 0, a2: Float = 0, ws: Float = 0, b1: Float = 0, b2: Float = 0, bw: Float = 0, yb: Float = 0
                    for t in 0..<4 {
                        let xo = t & 1, yo = t >> 1
                        let xq = min(max(x0 + xo, 0), lw - 1), yq = min(max(y0 + yo, 0), lh - 1)
                        let j = (yq * lw + xq) * 4
                        let wb = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy)
                        let tol = 3 * sig + 0.1 * abs(c[j]) + 1e-9
                        let dy = Y - c[j]
                        let wgt = wb * exp(-dy * dy / (2 * tol * tol))
                        a1 += wgt * c[j + 1]; a2 += wgt * c[j + 2]; ws += wgt
                        b1 += wb * c[j + 1]; b2 += wb * c[j + 2]; bw += wb; yb += wb * c[j + 3]
                    }
                    let n1: Float, n2: Float
                    if ws > 1e-4 * bw { n1 = a1 / ws; n2 = a2 / ws } else { n1 = b1 / bw; n2 = b2 / bw }
                    let fade = 1 - strength * (1 - ChromaNoise.shadowKeep(yBlock: yb / bw, sigma: sig, floor: evidenceFloor))
                    let c1 = (d[i] - Y - n1) * fade, c2 = (d[i + 2] - Y - n2) * fade
                    o[i] = Y + c1; o[i + 2] = Y + c2; o[i + 1] = Y - 0.5 * (c1 + c2); o[i + 3] = d[i + 3]
                }
            }
        } } }
        return out
    }

    /// Whole stage on the CPU.
    static func run(_ img: RGBAImage, strength: Float, overshrink: Float = ChromaNoiseCPU.overshrink) -> RGBAImage {
        guard strength > 0.001 else { return img }
        let (raw, lw, lh) = LowLightCPU.blockDown(img)
        let a = analyse(low: raw, lw: lw, lh: lh, strength: strength, overshrink: overshrink)
        return apply(img, correction: a.correction, lw: lw, lh: lh, strength: strength, evidenceFloor: a.evidenceFloor)
    }
}
