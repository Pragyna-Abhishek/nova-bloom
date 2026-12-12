//
//  RenderAnalysis.swift
//  Nova Bloom
//
//  Scene analysis for the renderer (CPU, on a 2x2-binned "quad" image so it costs ~12 ms at 12 MP):
//  residual black offsets, low-light white balance, exposure and the camera->P3 matrix.
//

import Foundation

/// Half-resolution RGB view of a mosaic: one value per 2x2 cell (green = mean of the two greens).
struct QuadImage {
    var width: Int
    var height: Int
    var r: [Float], g: [Float], b: [Float]
    /// Variance of each averaged channel (same units as the samples squared).
    var vr: [Float], vg: [Float], vb: [Float]
}

struct WhiteBalanceEstimate {
    /// Camera neutral, green = 1 (same convention as AsShotNeutral).
    var neutral: [Double]
    /// Log-gain correction actually applied to R and B relative to as-shot (after clamping).
    var logCorrection: [Double]
    /// Raw (unclamped) log-ratio of the scene estimate to as-shot.
    var rawLogDelta: [Double]
    var validFraction: Double
}

enum RenderAnalysis {
    /// Fraction of 8x8-pixel blocks that must pass the validity test for the white-balance estimate to count
    /// at all / fully (smoothstep).
    static let minValidFraction: Double = 0.01
    /// Block size (2x2 cells) of the white-balance fallback for photon-starved scenes.
    static let coarseWBBlock = 16
    /// Photon-starved scenes (merged SNR below `hopelessSNRHi`, fully at `hopelessSNRLo`) may move the white balance
    /// up to `hopelessMaxLogGain` (log) from as-shot instead of 15%.
    static let hopelessSNRLo = 1.0, hopelessSNRHi = 2.0
    static let hopelessMaxLogGain = log(1.5)
    static let fullValidFraction: Double = 0.10
    /// Magenta-tint correction from the brightest `tintBrightFraction` of valid blocks: strength and cap (log).
    static let tintBrightFraction = 0.25
    static let tintStrength = 0.7
    static let tintMaxLogGain = log(1.15)
    /// Green-excess counterpart of the tint term (R and B both below green relative to as-shot): cap (log).
    static let greenTintMaxLogGain = log(1.12)
    static let greenTintDeadZone = 0.03
    /// Low-key look ramp (see `lowKey`): fully on below `lowKeyFull`, off above `lowKeyOff` (merged SNR).
    static let lowKeyFull = 2.5
    static let lowKeyOff = 6.0
    /// Auto-exposure median target at low key = this fraction of the normal target (stock Night mode keeps
    /// a wall at ~half our previous luma and the full frame at ~45%).
    static let lowKeyMidScale = 0.8
    /// Median-target scale reached with full exposure headroom (see `plan`), SNR range and exposed-noise range of the headroom.
    static let lowKeyBrightScale = 1.45
    /// Warmth retention given up at full exposure boost (brighter exposure, the S-curve and the warm cast stack into too much saturation).
    static let brightWarmthDrop = 0.25
    static let brightSNRLo = 3.0, brightSNRHi = 4.0
    static let brightSigmaLo = 0.02, brightSigmaHi = 0.03
    /// A noise-only frame must never be brightened until the noise itself is bright: the exposed luma
    /// sigma (per 2x2 cell) is capped at this (linear), fading in below SNR `noiseCapSNR`.
    static let maxExposedNoiseSigma = 0.05
    static let noiseCapSNR = 1.0
    /// Bright-end SNR (`LowLight.peakSNR`) range over which the cap relaxes to `litNoiseSigma`.
    static let peakLo = 0.5, peakHi = 2.5
    static let litNoiseSigma = 0.15

    /// Exposure headroom from merged SNR and noise sigma exposed at the base low-key scale.
    /// Returns the headroom fraction, its key-weighted warmth boost, and the corresponding median-target scale.
    static func exposureHeadroom(snr: Double, exposedSigma: Double, key: Float) -> (headroom: Double, boost: Double, midScale: Double) {
        let headroom = LowLight.smoothstep(brightSNRLo, brightSNRHi, snr) * (1 - LowLight.smoothstep(brightSigmaLo, brightSigmaHi, exposedSigma))
        let boost = headroom * min(1, 2 * Double(key))
        let midScale = lowKeyMidScale + (lowKeyBrightScale - lowKeyMidScale) * headroom
        return (headroom, boost, midScale)
    }
    /// Peak SNR range over which the low-light stage's pedestal removal / exposure boost fades out (structure exists).
    static let structureLo = 1.0, structureHi = 4.0
    static let structuredMaxStrength: Float = 0.8
    /// Warmth retention at low key (stock keeps lamp colour a little more than our 0.5 default).
    static let lowKeyWarmth = 0.58
    /// Low-key green -> magenta bias (log gain on R and B), see `plan`.
    static let lowKeyMagentaBias = 0.03

    /// 0...1: how "night" the look should be, from the merged SNR. 0 for normal scenes (SNR above ~6).
    static func lowKey(snr: Double) -> Float {
        if ProcessInfo.processInfo.environment["NOVA_NO_LOWKEY"] != nil { return 0 }   // debug: A/B against the old look
        return Float(1 - LowLight.smoothstep(lowKeyFull, lowKeyOff, snr))
    }

    /// Caps the exposure gain so the amplified noise (sigma per 2x2 cell x gain) stays under
    /// `maxExposedNoiseSigma` when the scene is nearly photon-free (SNR below `noiseCapSNR`; blended in
    /// up to 2x that). Gains below 1 are never produced here.
    static func noiseCappedGain(_ gain: Double, sigma: Double, snr: Double, peakSNR: Double = 0) -> Double {
        guard sigma > 0, ProcessInfo.processInfo.environment["NOVA_NO_LOWKEY"] == nil else { return gain }
        let t = 1 - Double(LowLight.smoothstep(noiseCapSNR, 2 * noiseCapSNR, snr))   // 1 = hopeless
        guard t > 0 else { return gain }
        // A real lit subject (bright-end SNR well above noise) raises the allowed noise: the subject is worth
        // showing and the colour-aware chroma fade handles the floor. Log-interpolated 0.05 -> litNoiseSigma.
        let lit = Double(LowLight.smoothstep(peakLo, peakHi, peakSNR))
        let allowed = maxExposedNoiseSigma * pow(litNoiseSigma / maxExposedNoiseSigma, lit)
        let cap = max(allowed / sigma, 1)
        // log-space blend between "uncapped" and "capped"
        let capped = min(gain, cap)
        return exp((1 - t) * log(gain) + t * log(max(capped, 1)))
    }

    // MARK: Quad image

    static func quad(samples: [Float], variance: [Float], width: Int, height: Int, pattern: String) -> QuadImage? {
        guard let idx = CFALayout.positionIndices(pattern: pattern),
              samples.count >= width * height, width >= 4, height >= 4 else { return nil }
        let qw = width / 2, qh = height / 2
        var r = [Float](repeating: 0, count: qw * qh), g = r, b = r
        var vr = r, vg = r, vb = r
        let hasVar = variance.count >= width * height
        let pr = idx[0], pg1 = idx[1], pg2 = idx[2], pb = idx[3]
        samples.withUnsafeBufferPointer { s in
            variance.withUnsafeBufferPointer { v in
                r.withUnsafeMutableBufferPointer { rp in g.withUnsafeMutableBufferPointer { gp in b.withUnsafeMutableBufferPointer { bp in
                vr.withUnsafeMutableBufferPointer { vrp in vg.withUnsafeMutableBufferPointer { vgp in vb.withUnsafeMutableBufferPointer { vbp in
                    DispatchQueue.concurrentPerform(iterations: qh) { y in
                        for x in 0..<qw {
                            func at(_ q: Int) -> Int { (2 * y + (q >> 1)) * width + 2 * x + (q & 1) }
                            let o = y * qw + x
                            rp[o] = s[at(pr)]; bp[o] = s[at(pb)]
                            gp[o] = 0.5 * (s[at(pg1)] + s[at(pg2)])
                            if hasVar {
                                vrp[o] = v[at(pr)]; vbp[o] = v[at(pb)]
                                vgp[o] = 0.25 * (v[at(pg1)] + v[at(pg2)])
                            }
                        }
                    }
                }}}}}}
            }
        }
        return QuadImage(width: qw, height: qh, r: r, g: g, b: b, vr: vr, vg: vg, vb: vb)
    }

    /// Mean of each channel over square blocks of `size` cells.
    private static func blockMeans(_ q: QuadImage, size: Int) -> (w: Int, h: Int, r: [Float], g: [Float], b: [Float],
                                                                   vr: [Float], vg: [Float], vb: [Float]) {
        let bw = q.width / size, bh = q.height / size
        var out = (w: bw, h: bh, r: [Float](repeating: 0, count: bw * bh), g: [Float](repeating: 0, count: bw * bh),
                   b: [Float](repeating: 0, count: bw * bh), vr: [Float](repeating: 0, count: bw * bh),
                   vg: [Float](repeating: 0, count: bw * bh), vb: [Float](repeating: 0, count: bw * bh))
        let inv = 1 / Float(size * size)
        for by in 0..<bh { for bx in 0..<bw {
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, tr: Float = 0, tg: Float = 0, tb: Float = 0
            for y in 0..<size { for x in 0..<size {
                let i = (by * size + y) * q.width + bx * size + x
                sr += q.r[i]; sg += q.g[i]; sb += q.b[i]; tr += q.vr[i]; tg += q.vg[i]; tb += q.vb[i]
            } }
            let o = by * bw + bx
            out.r[o] = sr * inv; out.g[o] = sg * inv; out.b[o] = sb * inv
            out.vr[o] = tr * inv * inv; out.vg[o] = tg * inv * inv; out.vb[o] = tb * inv * inv   // variance of a mean
        } }
        return out
    }

    // MARK: Residual black offset

    /// Per-channel residual offset (R, G, B) of the raw data, estimated in the shadows.
    ///
    /// Why: the sensor's black level differs slightly per channel; a residual of a few 0.1% of range
    /// in R and B is multiplied by the white-balance gains (about 2x and 2.5x) and shows as the purple
    /// cast in shadows of long, dark exposures.
    ///
    /// Method: 16x16-pixel block means m_c of the darkest `darkFraction` (40%) of blocks, ordered by
    /// the white-balanced luminance L = (R/n_R + 2G + B/n_B) / 4, follow m_c = o_c + a_c * L (a_c = the
    /// scene's colour there, o_c = the offset). The offset is the **intercept of the per-channel
    /// linear regression on L**, so a uniform colour cast (slope) is never mistaken for an offset,
    /// and a genuine neutral pedestal is not either. The darkest 1% alone (which one would try
    /// first) cannot separate offset from colour in a uniformly dim scene. Blocks, not pixels, make
    /// selection by darkness unbiased by noise.
    ///
    /// Gauge: adding t * n_c to all offsets is indistinguishable from t more neutral signal (L
    /// contains the offsets itself), so the absolute black point cannot be recovered from the
    /// regression. The offsets are therefore anchored to green (o_G = 0, green carries the most signal
    /// and the best-calibrated black level) and R, B are the chromatic residual relative to it:
    /// o_c = intercept_c - n_c * intercept_G. The common black point is set later, in the tone stage
    /// (`TonePlanner.blackPoint`), from the darkest low-resolution luminance.
    ///
    /// Returned: `fraction` (90%) of that, capped per channel at `cap` x n_c x median block L.
    /// If the shadows have too little luminance spread (sd(L) < 20% of mean(L): a flat scene, where
    /// offset and colour are inseparable) a weaker, tightly capped fallback is used (see code). Residual risk: a scene whose colour
    /// changes systematically with brightness (blue sky over dark brown ground) biases the intercept;
    /// the cap and the 15% fraction bound the damage.
    static func darkOffsets(_ q: QuadImage, neutral: [Double] = [1, 1, 1], fraction: Double = 0.9,
                            darkFraction: Double = 0.4, cap: Double = 0.8) -> [Double] {
        let bm = blockMeans(q, size: 8)
        let n = bm.w * bm.h
        guard n >= 64 else { return [0, 0, 0] }
        let nn = neutral.count >= 3 && neutral.allSatisfy({ $0 > 1e-6 }) ? [neutral[0] / neutral[1], 1, neutral[2] / neutral[1]] : [1.0, 1.0, 1.0]
        let lum = (0..<n).map { 0.25 * (Double(bm.r[$0]) / nn[0] + 2 * Double(bm.g[$0]) + Double(bm.b[$0]) / nn[2]) }
        let order = (0..<n).sorted { lum[$0] < lum[$1] }
        let k = max(32, Int(Double(n) * darkFraction))
        let subset = order.prefix(k)
        let meanL = subset.reduce(0.0) { $0 + lum[$1] } / Double(k)
        let varL = subset.reduce(0.0) { $0 + (lum[$1] - meanL) * (lum[$1] - meanL) } / Double(k)
        let medianL = max(lum[order[n / 2]], 0)
        guard meanL > 0, varL.squareRoot() >= 0.2 * meanL else {
            // Flat shadows: offset and colour are inseparable. Fall back to the chroma imbalance of the
            // darkest 1% of blocks (neutral assumption), at half strength and a tight cap, so a dim
            // low-contrast scene still loses most of its purple cast while a coloured flat scene
            // loses at most ~35% x half of its cast.
            let t = max(4, n / 100)
            var m = [0.0, 0.0, 0.0]
            for i in order.prefix(t) { m[0] += Double(bm.r[i]); m[1] += Double(bm.g[i]); m[2] += Double(bm.b[i]) }
            m = m.map { $0 / Double(t) }
            let sN = max(min(m[0] / nn[0], m[1] / nn[1], m[2] / nn[2]), 0)
            return (0..<3).map { c in
                guard c != 1 else { return 0 }
                let limit = 0.35 * nn[c] * medianL
                return min(max(0.5 * fraction * (m[c] - sN * nn[c]), -limit), limit)
            }
        }
        let channels: [[Float]] = [bm.r, bm.g, bm.b]
        let intercepts: [Double] = (0..<3).map { c in
            let meanC = subset.reduce(0.0) { $0 + Double(channels[c][$1]) } / Double(k)
            let cov = subset.reduce(0.0) { $0 + (lum[$1] - meanL) * (Double(channels[c][$1]) - meanC) } / Double(k)
            return meanC - cov / varL * meanL
        }
        return (0..<3).map { c in
            guard c != 1 else { return 0 }
            let limit = cap * nn[c] * medianL
            return min(max(fraction * (intercepts[c] - nn[c] * intercepts[1]), -limit), limit)
        }
    }

    // MARK: White balance

    /// Low-light white balance. Starts at the as-shot neutral and nudges it toward a gray-world +
    /// gray-edge estimate computed on well-exposed, non-saturated, above-noise regions.
    ///
    /// The nudge is `strength * log(estimate / asShot)`, clamped per channel to +-`maxLogGain`
    /// (default ln 1.15 = 15%), so a dominant sodium/LED colour or a big coloured wall can move the
    /// result at most 15% from what the camera measured: warm light stays warm.
    static func whiteBalance(_ q: QuadImage, offsets: [Double], asShot: [Double],
                             strength: Double = 0.5, maxLogGain: Double = log(1.15),
                             maxCoolLogGain: Double = log(1.04), blockSize: Int = 4,
                             tintCap: Double = tintMaxLogGain) -> WhiteBalanceEstimate {
        let have = asShot.count >= 3 && asShot.allSatisfy { $0 > 1e-6 }
        let n0 = have ? [asShot[0] / asShot[1], 1, asShot[2] / asShot[1]] : [1.0, 1.0, 1.0]
        let off = offsets.map { Float($0) }
        let bm = blockMeans(q, size: blockSize)       // 8x8-pixel blocks (default): 8x noise reduction for the edge term
        let n = bm.w * bm.h
        guard n > 16 else {
            return WhiteBalanceEstimate(neutral: n0, logCorrection: [0, 0], rawLogDelta: [0, 0], validFraction: 0)
        }
        var rr = [Float](repeating: 0, count: n), gg = rr, bb = rr
        var valid = [Bool](repeating: false, count: n)
        var validCount = 0
        for i in 0..<n {
            rr[i] = bm.r[i] - off[0]; gg[i] = bm.g[i] - off[1]; bb[i] = bm.b[i] - off[2]
            let sg = bm.vg[i].squareRoot(), sr = bm.vr[i].squareRoot(), sb = bm.vb[i].squareRoot()
            valid[i] = gg[i] > 4 * sg && rr[i] > 3 * sr && bb[i] > 3 * sb && gg[i] < 0.9 && rr[i] < 0.95 && bb[i] < 0.95
            if valid[i] { validCount += 1 }
        }
        let validFraction = Double(validCount) / Double(n)
        guard validCount >= 32 else {
            return WhiteBalanceEstimate(neutral: n0, logCorrection: [0, 0], rawLogDelta: [0, 0], validFraction: validFraction)
        }
        // Gray world.
        var sr = 0.0, sg = 0.0, sb = 0.0
        for i in 0..<n where valid[i] { sr += Double(rr[i]); sg += Double(gg[i]); sb += Double(bb[i]) }
        var estR = sr / sg, estB = sb / sg
        // Gray edge (L1 norm of the gradient, noise floor removed).
        var er = 0.0, eg = 0.0, eb = 0.0
        for y in 1..<(bm.h - 1) { for x in 1..<(bm.w - 1) {
            let i = y * bm.w + x
            guard valid[i] else { continue }
            func grad(_ a: [Float], _ v: Float) -> Double {
                let dx = abs(a[i + 1] - a[i - 1]), dy = abs(a[i + bm.w] - a[i - bm.w])
                let floor = 2.0 * 1.6 * v.squareRoot()            // E|noise gradient| scale of the central difference
                return Double(max(dx - floor, 0) + max(dy - floor, 0))
            }
            er += grad(rr, bm.vr[i]); eg += grad(gg, bm.vg[i]); eb += grad(bb, bm.vb[i])
        } }
        if eg > 1e-9 && er > 0 && eb > 0 {
            estR = (estR * er / eg).squareRoot(); estB = (estB * eb / eg).squareRoot()   // geometric mean of both estimates
            // (estR was the gray-world ratio; the product above averages it with the edge ratio in log space.)
        }
        let dR = log(max(estR, 1e-6) / n0[0]), dB = log(max(estB, 1e-6) / n0[2])
        // Confidence: a handful of valid blocks (a lamp, a highlight) says little about the illuminant.
        let confidence = Double(LowLight.smoothstep(minValidFraction, fullValidFraction, validFraction))
        // Asymmetric: the nudge may move the neutral toward a *warmer* illuminant (R up, B down) by up to
        // `maxLogGain`, but toward a cooler one (R down, B up) only by `maxCoolLogGain`. Gray world reads a
        // warm-lit wall as "too red" and cools it; combined with the colour-matrix change at the new
        // temperature that came out as a lavender wall.
        func limit(_ d: Double, warmSign: Double) -> Double {
            let v = strength * confidence * d
            let cool = -warmSign * maxCoolLogGain, warm = warmSign * maxLogGain
            return min(max(v, min(cool, warm)), max(cool, warm))
        }
        var cR = have ? limit(dR, warmSign: 1) : min(max(dR, -log(2.0)), log(2.0))
        var cB = have ? limit(dB, warmSign: -1) : min(max(dB, -log(2.0)), log(2.0))
        // Magenta tint: the brightest valid blocks (the dominant lit surface) are read against the as-shot
        // neutral. If R and B are both in excess of green (a magenta/lavender wall: green-deficient AWB), pull
        // both neutrals up (gains down) along the tint axis, which the temperature clamps above do not cover.
        // Green-excess is left alone (no change), and warm/golden scenes (B below as-shot) give no tint.
        var tint = 0.0
        var tintExcess = 0.0
        if have {
            let lum = (0..<n).map { valid[$0] ? Double(rr[$0]) / n0[0] + 2 * Double(gg[$0]) + Double(bb[$0]) / n0[2] : -1 }
            let sortedLum = lum.filter { $0 >= 0 }.sorted()
            let cut = sortedLum[Int(Double(sortedLum.count - 1) * (1 - tintBrightFraction))]
            var tr = 0.0, tg = 0.0, tb = 0.0
            for i in 0..<n where valid[i] && lum[i] >= cut { tr += Double(rr[i]); tg += Double(gg[i]); tb += Double(bb[i]) }
            if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                let idx = (0..<n).filter { valid[$0] }
                let lr = idx.map { log(Double(rr[$0] / gg[$0]) / n0[0]) }.sorted(), lb = idx.map { log(Double(bb[$0] / gg[$0]) / n0[2]) }.sorted()
                print(String(format: "wb dominant surface (median of valid blocks): log R/G %.3f, B/G %.3f vs as-shot", lr[lr.count / 2], lb[lb.count / 2]))
            }
            if tg > 1e-12, tr > 0, tb > 0 {
                let m = 0.5 * (log(tr / tg / n0[0]) + log(tb / tg / n0[2]))
                tintExcess = m
                // Green excess (m < 0: both R and B below green relative to as-shot) is corrected only when R and B
                // agree in sign, so a warm lamp (R up, B down) never reads as a green wall.
                let both = (log(tr / tg / n0[0]) < 0 && log(tb / tg / n0[2]) < 0)
                // 3% dead zone on the green side: scenes with a neutral wall (m ~ 0) stay bit-for-bit as before.
                let mg = both ? min(m + greenTintDeadZone, 0) : 0
                tint = min(max(tintStrength * confidence * (m > 0 ? m : mg), -greenTintMaxLogGain), tintCap)
            }
        }
        cR += tint; cB += tint
        if have {
            cR = min(max(cR, -maxLogGain), maxLogGain); cB = min(max(cB, -maxLogGain), maxLogGain)
            if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                print(String(format: "wb tint: bright-surface excess m %.3f -> tint %.3f", tintExcess, tint))
            }
        }   // temperature + tint together stay within the 15% budget
        return WhiteBalanceEstimate(neutral: [n0[0] * exp(cR), 1, n0[2] * exp(cB)],
                                    logCorrection: [cR, cB], rawLogDelta: [dR, dB], validFraction: validFraction)
    }

    // MARK: Exposure

    /// Automatic exposure gain: brings the median of the P3 luminance to `midTarget` but never pushes
    /// the 99.9th percentile above `clipTarget` (the roll-off compresses it). Above `softGain` the gain only
    /// grows with the square root of what the median asks for, up to `maxGain`: very dark stacks get
    /// brighter than before (the old hard cap was 512) without being pulled up to a daylight median that
    /// would mostly show noise.
    static func autoExposure(_ q: QuadImage, offsets: [Double], neutral: [Double], matrix: Mat3,
                             midTarget: Double = 0.06, clipTarget: Double = 3.0,
                             softGain: Double = 512, maxGain: Double = 1024) -> Double {
        let count = q.width * q.height
        let step = max(1, count / 300_000)
        let m = matrix.m
        let o = offsets.map { Float($0) }
        var lum: [Float] = []
        lum.reserveCapacity(count / step + 1)
        var i = 0
        while i < count {
            let r = (q.r[i] - o[0]) / Float(neutral[0]), g = q.g[i] - o[1], b = (q.b[i] - o[2]) / Float(neutral[2])
            let y = Float(DNGColor.p3Luma[0]) * Float(m[0] * Double(r) + m[1] * Double(g) + m[2] * Double(b))
                + Float(DNGColor.p3Luma[1]) * Float(m[3] * Double(r) + m[4] * Double(g) + m[5] * Double(b))
                + Float(DNGColor.p3Luma[2]) * Float(m[6] * Double(r) + m[7] * Double(g) + m[8] * Double(b))
            lum.append(y)
            i += step
        }
        lum.sort()
        let median = Double(lum[lum.count / 2])
        let hi = Double(lum[min(lum.count - 1, Int(Double(lum.count - 1) * 0.999))])
        let gMid = midTarget / max(median, 1e-6)
        let gClip = clipTarget / max(hi, 1e-6)
        var g = max(min(gMid, gClip), 1)
        if g > softGain { g = softGain * (g / softGain).squareRoot() }
        return min(g, maxGain)
    }

    // MARK: Plan

    static func plan(samples: [Float], variance: [Float], width: Int, height: Int, pattern: String,
                     asShotNeutral: [Double], colorMatrix1: [Double], colorMatrix2: [Double],
                     settings: ProcessingSettings) -> RenderPlan? {
        guard let idx = CFALayout.positionIndices(pattern: pattern),
              let q = quad(samples: samples, variance: variance, width: width, height: height, pattern: pattern)
        else { return nil }
        var plan = RenderPlan.identity(width: width, height: height, pattern: pattern)
        plan.pos = SIMD4(Int32(idx[0]), Int32(idx[1]), Int32(idx[2]), Int32(idx[3]))

        let off = darkOffsets(q, neutral: asShotNeutral)
        let wbStrength = ProcessInfo.processInfo.environment["NOVA_WB_STRENGTH"].flatMap(Double.init) ?? 0.5   // debug
        var wb = whiteBalance(q, offsets: off, asShot: asShotNeutral, strength: wbStrength)
        if wb.validFraction < minValidFraction {
            // Hopeless at 8x8 pixels (almost no block above its noise): the same estimate on 32x32-pixel blocks, which
            // have 4x the SNR, still sees the dominant lit surface (and its green deficit / tint).
            let coarse = whiteBalance(q, offsets: off, asShot: asShotNeutral, strength: wbStrength, blockSize: coarseWBBlock)
            if coarse.validFraction >= minValidFraction { wb = coarse }
        }
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            print(String(format: "wb: raw log delta R %.3f B %.3f, applied R %.3f B %.3f, valid %.2f", wb.rawLogDelta[0], wb.rawLogDelta[1], wb.logCorrection[0], wb.logCorrection[1], wb.validFraction))
        }
        var color = DNGColor.cameraToP3(neutral: wb.neutral, cm1: colorMatrix1, cm2: colorMatrix2)
        var (snr, sigma) = LowLight.snrAndSigma(q, offsets: off, neutral: wb.neutral, matrix: color.matrix.m)
        // Photon-starved scenes: the black pedestal is known only to a fraction of a count, which is a large colour
        // error (x2.8 on blue after white balance) against ~3 counts of signal. The dominant lit surface is then
        // a better colour reference than the as-shot neutral: let the tint / temperature estimate move further.
        let hopeless = 1 - LowLight.smoothstep(hopelessSNRLo, hopelessSNRHi, snr)
        if hopeless > 0 {
            let budget = log(1.15) + hopeless * (hopelessMaxLogGain - log(1.15))
            var again = whiteBalance(q, offsets: off, asShot: asShotNeutral, strength: wbStrength, maxLogGain: budget,
                                     tintCap: budget)
            if again.validFraction < minValidFraction {
                again = whiteBalance(q, offsets: off, asShot: asShotNeutral, strength: wbStrength, maxLogGain: budget,
                                     blockSize: coarseWBBlock, tintCap: budget)
            }
            if again.validFraction >= minValidFraction {
                wb = again
                color = DNGColor.cameraToP3(neutral: wb.neutral, cm1: colorMatrix1, cm2: colorMatrix2)
                (snr, sigma) = LowLight.snrAndSigma(q, offsets: off, neutral: wb.neutral, matrix: color.matrix.m)
            }
        }
        let snrLow = LowLight.strength(snr: snr)
        let key = lowKey(snr: snr)
        // Low key only: a small green -> magenta bias (R and B gains up together). Stock Night renders a warm-lit
        // wall a touch magenta of neutral; our as-shot/gray-world balance leaves it olive (wall a* -3 vs -1.5).
        let bias = (ProcessInfo.processInfo.environment["NOVA_LK_MAG"].flatMap(Double.init) ?? lowKeyMagentaBias) * Double(key)
        if bias > 0 {
            wb.neutral[0] *= exp(-bias); wb.neutral[2] *= exp(-bias)
            color = DNGColor.cameraToP3(neutral: wb.neutral, cm1: colorMatrix1, cm2: colorMatrix2)
        }
        // Exposure headroom: with a merged SNR above `brightSNRLo` and a base exposed noise sigma below `brightSigmaLo`
        // the night look may expose brighter than the base low-key target (stock Night keeps the wall of a 4-SNR stack
        // ~1.5 stops above a 3-SNR lamp-lit scene's), fading out as the amplified noise would become visible.
        func exposure(midScale: Double) -> Double {
            autoExposure(q, offsets: off, neutral: wb.neutral, matrix: color.matrix,
                         midTarget: 0.06 * (1 - (1 - midScale) * Double(key)))
        }
        let baseScale = lowKeyMidScale
        var auto0 = exposure(midScale: baseScale)
        var boost = 0.0
        let headroomResult = exposureHeadroom(snr: snr, exposedSigma: sigma * auto0, key: key)
        if headroomResult.headroom > 0 {
            // Only the night look: the weight reaches 1 at half key, 0 for bright scenes (bit-identical there).
            boost = headroomResult.boost
            auto0 = exposure(midScale: headroomResult.midScale)
        }
        let peak = LowLight.peakSNR(q, offsets: off, neutral: wb.neutral, matrix: color.matrix.m)
        let auto = noiseCappedGain(auto0, sigma: sigma, snr: snr, peakSNR: peak)
        let gain = auto * pow(2, settings.toneMapExposure)

        plan.blackOffsets = off
        plan.offsets = SIMD4(Float(off[0]), Float(off[1]), Float(off[1]), Float(off[2]))
        plan.gains = SIMD4(Float(gain / wb.neutral[0]), Float(gain), Float(gain), Float(gain / wb.neutral[2]))
        // Keep part of the illuminant's colour (warm light stays warm), see `illuminantRetention`.
        let keep = DNGColor.illuminantRetention(kelvin: color.temperature, amount: settings.warmth + Double(key) * max(lowKeyWarmth - settings.warmth, 0)
                                                  - brightWarmthDrop * boost * Double(key))
        let warm = Mat3(m: [keep[0], 0, 0, 0, keep[1], 0, 0, 0, keep[2]]) * color.matrix
        plan.camToP3 = warm.m.map { Float($0) }
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            let cm = color.matrix.m, wm = warm.m
            print(String(format: "colour: T %.0f K, matrix white (R,G,B) %.3f %.3f %.3f; retention keep %.3f %.3f %.3f; final white %.3f %.3f %.3f",
                         color.temperature, cm[0] + cm[1] + cm[2], cm[3] + cm[4] + cm[5], cm[6] + cm[7] + cm[8], keep[0], keep[1], keep[2],
                         wm[0] + wm[1] + wm[2], wm[3] + wm[4] + wm[5], wm[6] + wm[7] + wm[8]))
        }
        plan.neutral = wb.neutral
        plan.temperature = color.temperature
        plan.autoExposureGain = auto
        plan.snr = snr
        // Denoise-only share: a scene that is not photon-free (SNR ~1) can still show noise at the exposed gain.
        let noiseLow = LowLight.noiseStrength(exposedSigma: sigma * gain, snr: snr)
        let structureFree = 1 - Float(LowLight.smoothstep(structureLo, structureHi, peak))
        // With structure the smoothing stops short of full strength: a little grain keeps more of it than mush.
        let low = min(max(snrLow, noiseLow), structuredMaxStrength + (1 - structuredMaxStrength) * structureFree)
        plan.lowLight = low
        // Pedestal removal and the exposure boost are for frames without any structure; when the bright end
        // clearly stands out of the noise (peak SNR on 8x8 blocks) only the smoothing is used.
        plan.lowLightGrade = low > 0 ? snrLow * structureFree / low : 1
        plan.lowKey = key
        plan.exposureBoost = Float(boost)
        plan.chromaNoise = ChromaNoise.strength(snr: snr)
        plan.exposureGain = gain
        plan.noiseSigma = sigma * gain
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            print(String(format: "exposure: peakSNR %.1f lowKey %.2f, auto %.1f (uncapped %.1f), sigma(raw) %.6f -> exposed noise sigma %.4f", peak, key, auto, auto0, sigma, sigma * gain))
        }
        return plan
    }
}
