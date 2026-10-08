//
//  LowLight.swift
//  Nova Bloom
//
//  Very-low-SNR rendering ("night of the night"): when even the merged stack has a per-pixel SNR far
//  below 1 (signal ~1 count over a read noise of several counts), fine-scale denoising cannot work:
//  the information only exists after averaging over large areas. This stage engages on such images.
//
//  1. SNR metric (`LowLight.snr`): median over 2x2 cells of P3 luma divided by the median of its
//     residual sigma (from MergedCFA.variance). Independent of exposure gain.
//  2. Strength s = 1 - smoothstep(snrLow, snrHigh, snr), continuous; s == 0 skips the stage entirely
//     so normal scenes are bit-identical to the classic path.
//  3. Multi-scale denoise on a block-averaged copy (8x8 blocks, planes Y/C1/C2 of the same colour
//     space as DenoiseCPU): Gaussian pyramid down to ~16 px, per-band local Wiener shrinkage with the
//     known noise (`LowLightCPU.denoise`), chroma shrunk harder than luma.
//  4. Recombination at full resolution (`rd_ll_apply` / `LowLightCPU.apply`): the smooth denoised
//     image replaces the noisy one, and full-resolution detail (in - blockmean) is kept only where the
//     local pixel SNR is high enough. Output sigma (alpha) shrinks accordingly so the following
//     classic stages do not mistake the now-smooth data for noisy data.
//

import Foundation

enum LowLight {
    /// Median SNR (2x2-cell luma / sigma) at and above which the stage is off / fully on.
    static let snrHigh: Double = 0.9
    static let snrLow: Double = 0.15
    static let block = 8

    @inline(__always) static func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// 0 for well-exposed scenes ... 1 for hopeless ones.
    static func strength(snr: Double) -> Float {
        Float(1 - smoothstep(snrLow, snrHigh, snr))
    }

    /// Exposed luma noise (sigma per 2x2 cell after the exposure gain, linear) between which the denoise-only share
    /// rises 0 -> 1, and the merged SNR range over which it fades out again. Bright scenes sit at 0.005-0.02.
    static let noiseSigmaLo = 0.02, noiseSigmaHi = 0.04
    static let noiseSnrLo = 1.5, noiseSnrHi = 3.0

    /// Strength of the denoise-only variant of the stage (no pedestal removal, no exposure boost): 0 for scenes whose
    /// exposed noise is small or whose SNR is high, up to 1 for a noisy exposed image.
    static func noiseStrength(exposedSigma: Double, snr: Double) -> Float {
        Float(smoothstep(noiseSigmaLo, noiseSigmaHi, exposedSigma) * (1 - smoothstep(noiseSnrLo, noiseSnrHi, snr)))
    }

    /// SNR of the merged image on 2x2 quad cells; `matrix` = WB'd camera -> P3 (row-major).
    /// Two measures, the larger wins: median(luma) / sigma (a bright but flat scene is fine), and the
    /// scene's luma spread (inter-quartile range, noise power removed) / sigma (a dark scene with
    /// structure above the noise). The spread is needed because in very dark scenes the black pedestal
    /// is uncertain by a fraction of sigma, so the median alone says nothing (it is often negative).
    static func snr(_ q: QuadImage, offsets: [Double], neutral: [Double], matrix m: [Double]) -> Double {
        snrAndSigma(q, offsets: offsets, neutral: neutral, matrix: m).snr
    }

    /// `snr` plus the median residual sigma of the 2x2-cell luma (before exposure gain).
    static func snrAndSigma(_ q: QuadImage, offsets: [Double], neutral: [Double], matrix m: [Double]) -> (snr: Double, sigma: Double) {
        let count = q.width * q.height
        let step = max(1, count / 200_000)
        let k = DNGColor.p3Luma
        var w = [Double](repeating: 0, count: 3)
        for c in 0..<3 { w[c] = k[0] * m[c] + k[1] * m[3 + c] + k[2] * m[6 + c] }
        let wr = w[0] / neutral[0], wg = w[1], wb = w[2] / neutral[2]
        var ys: [Float] = [], ss: [Float] = []
        var i = 0
        while i < count {
            let y = wr * (Double(q.r[i]) - offsets[0]) + wg * (Double(q.g[i]) - offsets[1]) + wb * (Double(q.b[i]) - offsets[2])
            let v = wr * wr * Double(q.vr[i]) + wg * wg * Double(q.vg[i]) + wb * wb * Double(q.vb[i])
            ys.append(Float(y)); ss.append(Float(v.squareRoot()))
            i += step
        }
        ys.sort(); ss.sort()
        guard !ys.isEmpty else { return (1000, 0) }
        let sig = Double(ss[ss.count / 2])
        guard sig > 1e-12 else { return (1000, 0) }
        let n = ys.count
        let iqr = Double(ys[n * 3 / 4] - ys[n / 4])
        let noiseIQR = 1.349 * sig
        let spread = (max(iqr * iqr - noiseIQR * noiseIQR, 0)).squareRoot() / sig
        return (max(Double(ys[n / 2]) / sig, spread), sig)
    }

    /// Bright-end SNR on 8x8-cell block means (noise / 8): 95th percentile of the block luma over its sigma,
    /// minus the 1.64 sigma pure noise reaches there (a noise-only frame reads ~0). Tells a frame with a real
    /// lit subject (a lamp-lit wall: several sigma at block scale although < 1 sigma per cell) from one
    /// without photons even when the per-cell SNR of both is below 1.
    static func peakSNR(_ q: QuadImage, offsets: [Double], neutral: [Double], matrix m: [Double]) -> Double {
        let B = 8
        let k = DNGColor.p3Luma
        var w = [Double](repeating: 0, count: 3)
        for c in 0..<3 { w[c] = k[0] * m[c] + k[1] * m[3 + c] + k[2] * m[6 + c] }
        let wr = w[0] / neutral[0], wg = w[1], wb = w[2] / neutral[2]
        let bw = q.width / B, bh = q.height / B
        guard bw >= 4, bh >= 4 else { return 0 }
        var means = [Float](repeating: 0, count: bw * bh), sig = [Float](repeating: 0, count: bw * bh)
        for by in 0..<bh { for bx in 0..<bw {
            var sy = 0.0, sv = 0.0
            for y in 0..<B { for x in 0..<B {
                let i = (by * B + y) * q.width + bx * B + x
                sy += wr * (Double(q.r[i]) - offsets[0]) + wg * (Double(q.g[i]) - offsets[1]) + wb * (Double(q.b[i]) - offsets[2])
                sv += wr * wr * Double(q.vr[i]) + wg * wg * Double(q.vg[i]) + wb * wb * Double(q.vb[i])
            } }
            means[by * bw + bx] = Float(sy / Double(B * B)); sig[by * bw + bx] = Float((sv / Double(B * B * B * B)).squareRoot())
        } }
        let s = sig.sorted()[sig.count / 2]
        guard s > 1e-12 else { return 1000 }
        let sorted = means.sorted()
        return max(Double(sorted[Int(Double(sorted.count - 1) * 0.95)] / s) - 1.64, 0)
    }

    /// Detail kept at full resolution for a pixel whose denoised luma / sigma is `snr` (strength s).
    @inline(__always) static func detailKeep(snr: Float, lo: Float, hi: Float) -> Float {
        let t = min(max((snr - lo) / (hi - lo), 0), 1)
        return t * t * (3 - 2 * t)
    }
}

// MARK: - CPU reference (low-resolution analysis and the full-resolution recombination)

/// Result of analysing the block-averaged image: the denoised low-res planes plus the global
/// pedestal and exposure correction that go into the recombination.
struct LowLightAnalysis {
    /// Denoised low-res image, interleaved (Y, C1, C2, unused), same layout as the input.
    var denoised: [Float]
    /// Luma pedestal (exposed units) removed from all channels, and the exposure multiplier applied after.
    var pedestal: Float
    var gain: Float
    /// (mean C1, mean C2, slope C1/Y, slope C2/Y) and mean Y of the denoised blocks: the luma-correlated chroma removed.
    var chromaFit: SIMD4<Float> = .zero
    var meanY: Float = 0
}

enum LowLightCPU {
    /// Noise of a block mean relative to the naive sigma / sqrt(64): demosaic and merge correlate neighbours.
    static let blockNoiseFactor: Float = 1.25
    /// Chroma sigma / luma sigma of block means (RenderConstants.lumaLowOverChromaLow inverted).
    /// Block-mean sigma / pixel sigma.
    static let blockSigmaRatio: Float = blockNoiseFactor / Float(LowLight.block)
    static let chromaOverLuma: Float = 1 / RenderConstants.lumaLowOverChromaLow
    /// Noise std of the band-pass (G_k - up(G_{k+1})) relative to sigma of G_k.
    static let bandNoiseFactor: Float = 0.9
    /// Over-shrinkage (multiples of noise power treated as "noise") for luma / chroma bands.
    static let lumaOvershrink: Float = 3
    static let chromaOvershrink: Float = 12
    /// Fraction of the global chroma cast removed at full strength.
    static let chromaNeutralisation: Float = 0
    static let minTopSize = 12
    static let maxLevels = 6
    /// Percentiles of the denoised luma used for pedestal and exposure; target for the bright percentile.
    static let pedestalPercentile: Float = 0.30
    static let brightPercentile: Float = 0.98
    static let brightTarget: Float = 0.25
    static let gainRange: ClosedRange<Float> = 1...64

    // MARK: Pyramid helpers

    struct Plane { var w: Int; var h: Int; var d: [Float] }

    static func down(_ p: Plane) -> Plane {
        let w = (p.w + 1) / 2, h = (p.h + 1) / 2
        var o = Plane(w: w, h: h, d: [Float](repeating: 0, count: w * h))
        for y in 0..<h { for x in 0..<w {
            var s: Float = 0
            for t in 0..<4 {
                let xx = min(2 * x + (t & 1), p.w - 1), yy = min(2 * y + (t >> 1), p.h - 1)
                s += p.d[yy * p.w + xx]
            }
            o.d[y * w + x] = 0.25 * s
        } }
        return o
    }

    /// RMS-combine for sigma maps (sigma of a 2x2 mean of independent values).
    static func downSigma(_ p: Plane) -> Plane {
        let w = (p.w + 1) / 2, h = (p.h + 1) / 2
        var o = Plane(w: w, h: h, d: [Float](repeating: 0, count: w * h))
        for y in 0..<h { for x in 0..<w {
            var s: Float = 0
            for t in 0..<4 {
                let xx = min(2 * x + (t & 1), p.w - 1), yy = min(2 * y + (t >> 1), p.h - 1)
                let v = p.d[yy * p.w + xx]; s += v * v
            }
            o.d[y * w + x] = (s * 0.25).squareRoot() * 0.5
        } }
        return o
    }

    /// Bilinear 2x upsample onto a w x h grid.
    static func up(_ p: Plane, w: Int, h: Int) -> Plane {
        var o = Plane(w: w, h: h, d: [Float](repeating: 0, count: w * h))
        for y in 0..<h {
            let gy = (Float(y) + 0.5) / 2 - 0.5
            let y0 = Int(gy.rounded(.down)); let fy = gy - Float(y0)
            let ya = min(max(y0, 0), p.h - 1), yb = min(max(y0 + 1, 0), p.h - 1)
            for x in 0..<w {
                let gx = (Float(x) + 0.5) / 2 - 0.5
                let x0 = Int(gx.rounded(.down)); let fx = gx - Float(x0)
                let xa = min(max(x0, 0), p.w - 1), xb = min(max(x0 + 1, 0), p.w - 1)
                let top = p.d[ya * p.w + xa] * (1 - fx) + p.d[ya * p.w + xb] * fx
                let bot = p.d[yb * p.w + xa] * (1 - fx) + p.d[yb * p.w + xb] * fx
                o.d[y * w + x] = top * (1 - fy) + bot * fy
            }
        }
        return o
    }

    /// Multi-scale Wiener-style denoise of one plane. `sigma` = noise std of each cell of `plane`.
    static func denoisePlane(_ plane: Plane, sigma: Plane, overshrink: Float, strength: Float = 1) -> Plane {
        var g = [plane], s = [sigma]
        while g.count < maxLevels, min(g.last!.w, g.last!.h) >= 2 * minTopSize {
            g.append(down(g.last!)); s.append(downSigma(s.last!))
        }
        var rec = g.last!
        for k in stride(from: g.count - 2, through: 0, by: -1) {
            let w = g[k].w, h = g[k].h
            let upNoisy = up(g[k + 1], w: w, h: h)
            let upRec = up(rec, w: w, h: h)
            var band = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { band[i] = g[k].d[i] - upNoisy.d[i] }
            var out = Plane(w: w, h: h, d: upRec.d)
            for y in 0..<h { for x in 0..<w {
                var p: Float = 0
                for dy in -1...1 { for dx in -1...1 {
                    let v = band[min(max(y + dy, 0), h - 1) * w + min(max(x + dx, 0), w - 1)]
                    p += v * v
                } }
                p /= 9
                let sb = bandNoiseFactor * s[k].d[y * w + x]
                let n2 = sb * sb
                let sp = max(p - n2, 0)
                let gain = sp / (sp + overshrink * levelBoost(k, strength) * n2 + 1e-30)
                out.d[y * w + x] += gain * band[y * w + x]
            } }
            rec = out
        }
        return rec
    }

    /// The finest bands hold the least recoverable structure: shrink them harder.
    @inline(__always) static func levelBoost(_ k: Int, _ strength: Float) -> Float {
        let full: Float = k >= 3 ? 1 : [8, 6, 4][k]
        return 1 + (full - 1) * strength
    }

    static func linearFit(y: [Float], c: [Float]) -> (mean: Float, slope: Float, meanY: Float) {
        let n = Float(y.count)
        let my = y.reduce(0, +) / n, mc = c.reduce(0, +) / n
        var vy: Float = 0, cov: Float = 0
        for i in 0..<y.count { vy += (y[i] - my) * (y[i] - my); cov += (y[i] - my) * (c[i] - mc) }
        return (mc, vy > 1e-12 ? cov / vy : 0, my)
    }

    static func percentile(_ v: [Float], _ q: Float) -> Float {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s[min(s.count - 1, Int(Float(s.count - 1) * q))]
    }

    /// `low`: interleaved (Y, C1, C2, rms alpha) block means, `lw` x `lh`. `exposureCompensation` in stops.
    static func analyse(low: [Float], lw: Int, lh: Int, strength: Float = 1, blockPixels: Int = LowLight.block * LowLight.block,
                        exposureCompensation: Float = 0) -> LowLightAnalysis {
        let n = lw * lh
        var ch = (0..<3).map { _ in Plane(w: lw, h: lh, d: [Float](repeating: 0, count: n)) }
        var sig = Plane(w: lw, h: lh, d: [Float](repeating: 0, count: n))
        let inv = blockNoiseFactor / Float(blockPixels).squareRoot()
        for i in 0..<n {
            for c in 0..<3 { ch[c].d[i] = low[i * 4 + c] }
            sig.d[i] = low[i * 4 + 3] * inv
        }
        var sc = sig; for i in 0..<n { sc.d[i] *= chromaOverLuma }
        let y = denoisePlane(ch[0], sigma: sig, overshrink: lumaOvershrink, strength: strength)
        let c1 = denoisePlane(ch[1], sigma: sc, overshrink: chromaOvershrink, strength: strength)
        let c2 = denoisePlane(ch[2], sigma: sc, overshrink: chromaOvershrink, strength: strength)
        var out = [Float](repeating: 0, count: n * 4)
        for i in 0..<n { out[i * 4] = y.d[i]; out[i * 4 + 1] = c1.d[i]; out[i * 4 + 2] = c2.d[i] }
        // Never negative: dark stacks have a negative denoised median (the black pedestal is uncertain by a fraction of
        // sigma); subtracting a negative pedestal would add grey to the whole image, haze the blacks and desaturate
        // lit colours (ratios converge to 1). Pixels below zero simply clip to black.
        let ped = max(percentile(y.d, pedestalPercentile), 0)
        let hi = percentile(y.d, brightPercentile) - ped
        let wanted = hi > 1e-9 ? brightTarget * exp2(exposureCompensation) / hi : 1
        // Chroma that is merely a function of luma (a per-channel black error scales into a colour that varies
        // with brightness) cannot be told from a real cast in the dark, so it is removed: linear fit of C on Y
        // over the denoised blocks. Local colour that deviates from it (a red object) survives.
        let fit1 = linearFit(y: y.d, c: c1.d), fit2 = linearFit(y: y.d, c: c2.d)
        return LowLightAnalysis(denoised: out, pedestal: ped, gain: min(max(wanted, gainRange.lowerBound), gainRange.upperBound),
                                chromaFit: SIMD4(fit1.mean * chromaNeutralisation, fit2.mean * chromaNeutralisation,
                                                 fit1.slope * chromaNeutralisation, fit2.slope * chromaNeutralisation),
                                meanY: fit1.meanY)
    }

    // MARK: Down (block mean) and apply (recombination)

    static func blockDown(_ img: RGBAImage) -> (low: [Float], lw: Int, lh: Int) {
        let B = LowLight.block
        let lw = (img.width + B - 1) / B, lh = (img.height + B - 1) / B
        var out = [Float](repeating: 0, count: lw * lh * 4)
        for by in 0..<lh { for bx in 0..<lw {
            var sy: Float = 0, s1: Float = 0, s2: Float = 0, sv: Float = 0, n: Float = 0
            for y in (by * B)..<min(by * B + B, img.height) { for x in (bx * B)..<min(bx * B + B, img.width) {
                let i = (y * img.width + x) * 4
                let Y = DenoiseCPU.luma(img.data[i], img.data[i + 1], img.data[i + 2])
                sy += Y; s1 += img.data[i] - Y; s2 += img.data[i + 2] - Y; sv += img.data[i + 3] * img.data[i + 3]; n += 1
            } }
            let o = (by * lw + bx) * 4
            out[o] = sy / n; out[o + 1] = s1 / n; out[o + 2] = s2 / n; out[o + 3] = (sv / n).squareRoot()
        } }
        return (out, lw, lh)
    }

    struct ApplyParams {
        var strength: Float
        var pedestal: Float
        var gain: Float
        var chromaFit: SIMD4<Float> = .zero
        var meanY: Float = 0
        /// Chroma kept at full strength (<1 desaturates very noisy images a little).
        var chromaScale: Float = 1
        /// Chroma fades out where the denoised luma above the pedestal is below this many block sigmas
        /// (smoothstep lo...hi): near-black areas are neutral, a lit warm wall keeps its colour.
        var shadowChroma: SIMD2<Float> = SIMD2(0, 1.5)
        /// Pixel SNR range over which luma / chroma detail fades in (smoothstep lo...hi).
        var lumaKeep: SIMD2<Float> = SIMD2(0.5, 2.5)
        var chromaKeep: SIMD2<Float> = SIMD2(1.5, 6)
    }

    @inline(__always) static func bilinear(_ low: UnsafeBufferPointer<Float>, lw: Int, lh: Int, x: Int, y: Int) -> SIMD3<Float> {
        let B = Float(LowLight.block)
        let gx = (Float(x) + 0.5) / B - 0.5, gy = (Float(y) + 0.5) / B - 0.5
        let x0 = Int(gx.rounded(.down)), y0 = Int(gy.rounded(.down))
        let fx = gx - Float(x0), fy = gy - Float(y0)
        var r = SIMD3<Float>(repeating: 0)
        for t in 0..<4 {
            let xo = t & 1, yo = t >> 1
            let xq = min(max(x0 + xo, 0), lw - 1), yq = min(max(y0 + yo, 0), lh - 1)
            let wgt = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy)
            let o = (yq * lw + xq) * 4
            r += wgt * SIMD3(low[o], low[o + 1], low[o + 2])
        }
        return r
    }

    static func apply(_ img: RGBAImage, raw: [Float], denoised: [Float], lw: Int, lh: Int, params p: ApplyParams) -> RGBAImage {
        var out = img
        let w = img.width, h = img.height
        img.data.withUnsafeBufferPointer { d in raw.withUnsafeBufferPointer { rw in denoised.withUnsafeBufferPointer { dn in
        out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let Y = DenoiseCPU.luma(d[i], d[i + 1], d[i + 2])
                    let C1 = d[i] - Y, C2 = d[i + 2] - Y
                    let r = bilinear(rw, lw: lw, lh: lh, x: x, y: y), q = bilinear(dn, lw: lw, lh: lh, x: x, y: y)
                    let sig = max(d[i + 3], 1e-12)
                    let snr = max(q.x - p.pedestal, 0) / sig
                    let aY = LowLight.detailKeep(snr: snr, lo: p.lumaKeep.x, hi: p.lumaKeep.y)
                    let aC = LowLight.detailKeep(snr: snr, lo: p.chromaKeep.x, hi: p.chromaKeep.y)
                    let tY = q.x + aY * (Y - r.x), t1 = q.y + aC * (C1 - r.y), t2 = q.z + aC * (C2 - r.z)
                    let s = p.strength
                    let g = 1 + s * (p.gain - 1)
                    let Yn = (Y + s * (tY - Y) - s * p.pedestal) * g
                    let dark = 1 - LowLight.detailKeep(snr: snr, lo: p.chromaKeep.x, hi: p.chromaKeep.y)   // 1 where the colour is untrustworthy
                    let cs = 1 + s * dark * (p.chromaScale - 1)
                    let dY = q.x - p.meanY
                    let bsnr = max(q.x - p.pedestal, 0) / (sig * LowLightCPU.blockSigmaRatio)
                    let cf = 1 - s * (1 - LowLight.detailKeep(snr: bsnr, lo: p.shadowChroma.x, hi: p.shadowChroma.y))
                    let c1 = (C1 + s * (t1 - C1 - dark * (p.chromaFit.x + p.chromaFit.z * dY))) * g * cs * cf
                    let c2 = (C2 + s * (t2 - C2 - dark * (p.chromaFit.y + p.chromaFit.w * dY))) * g * cs * cf
                    o[i] = Yn + c1; o[i + 2] = Yn + c2; o[i + 1] = Yn - 0.5 * (c1 + c2)
                    o[i + 3] = d[i + 3] * g * max(1 - s * (1 - aY), 0.05)
                }
            }
        } } } }
        return out
    }

    /// Whole stage on the CPU.
    static func run(_ img: RGBAImage, strength: Float, grade: Float = 1, exposureCompensation: Float = 0) -> RGBAImage {
        guard strength > 0.001 else { return img }
        let (raw, lw, lh) = blockDown(img)
        let a = analyse(low: raw, lw: lw, lh: lh, strength: strength, blockPixels: LowLight.block * LowLight.block, exposureCompensation: exposureCompensation)
        return apply(img, raw: raw, denoised: a.denoised, lw: lw, lh: lh,
                     params: ApplyParams(strength: strength, pedestal: a.pedestal * grade, gain: 1 + grade * (a.gain - 1), chromaFit: a.chromaFit, meanY: a.meanY))
    }
}
