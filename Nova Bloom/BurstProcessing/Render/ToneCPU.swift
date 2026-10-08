//
//  ToneCPU.swift
//  Nova Bloom
//
//  Reference tone mapping. The Metal kernels `rd_low_luma` and `rd_tone` mirror the per-pixel parts;
//  the low-resolution planning (`TonePlanner`) always runs on the CPU (a 504x378 grid at 12 MP).
//
//  Design (local tone mapping by a guided base/detail split, chosen over Mertens fusion):
//  1. Exposure gain (auto from percentiles + settings.toneMapExposure) is already folded into the
//     pixel values by the demosaic gains, so the image reaches this stage "exposed": scene median
//     near 0.08, highlights at most ~3.
//  2. Base layer: log2 luminance on an 8x8-block grid, smoothed by an edge-aware (bilateral, range
//     0.8 stops) filter, so the base follows large-scale illumination but not edges (no halos).
//  3. Shadow lift: a smooth gain 2^(maxLift * shadowLift * (1 - smoothstep(median/16, median, base)))
//     applied multiplicatively per pixel (colour ratios and detail are preserved because the gain is
//     smooth), faded out below the noise/black level (smoothstep 0.0008...0.008) so true blacks are
//     not lifted. A cheaper and halo-free substitute for Mertens fusion of synthetic exposures with
//     the same visual intent (dark regions lifted, bright regions untouched); the pyramid blend would
//     cost ~4 full-resolution pyramids (>400 MB) for little visible gain on a smooth gain field.
//  4. Highlight roll-off on luminance (hue-preserving ratio): identity below the knee, exponential
//     shoulder to 1 above it. Knee = 0.75 - 0.35 * toneMapHighlights.
//  5. sRGB transfer curve, then a restrained S-curve in the encoded domain
//     e' = e + c e (1 - e)(2e - 1) with c = 0.18: darkens shadows slightly, brightens highlights
//     slightly, keeps 0 and 1 fixed (no flat "HDR night" look).
//  5b. Black point (see `blackPoint`) is subtracted from P3 linear before the gain.
//  6. +-0.5 LSB (10-bit) hash dither, then 16-bit quantisation.
//

import Foundation

enum TonePlanner {
    static func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(max((x - a) / (b - a), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// Box-averaged P3 luminance on the tone grid. `m` = camera (WB'd) -> P3 row-major.
    static func lowLuma(_ img: RGBAImage, matrix m: [Float]) -> FloatPlane {
        let B = RenderConstants.toneBlock
        let lw = (img.width + B - 1) / B, lh = (img.height + B - 1) / B
        var out = FloatPlane(width: lw, height: lh)
        let ky = (DNGColor.p3Luma.map { Float($0) })
        img.data.withUnsafeBufferPointer { d in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: lh) { by in
                for bx in 0..<lw {
                    var s: Float = 0, n: Float = 0
                    for y in (by * B)..<min(by * B + B, img.height) {
                        for x in (bx * B)..<min(bx * B + B, img.width) {
                            let i = (y * img.width + x) * 4
                            let r = max(m[0] * d[i] + m[1] * d[i + 1] + m[2] * d[i + 2], 0)
                            let g = max(m[3] * d[i] + m[4] * d[i + 1] + m[5] * d[i + 2], 0)
                            let b = max(m[6] * d[i] + m[7] * d[i + 1] + m[8] * d[i + 2], 0)
                            s += ky[0] * r + ky[1] * g + ky[2] * b; n += 1
                        }
                    }
                    o[by * lw + bx] = s / n
                }
            }
        } }
        return out
    }

    /// Black point (in exposed linear P3 units): 90% of the 0.2th percentile of the low-resolution
    /// luminance, so the darkest real regions render black instead of a residual-offset grey after the
    /// large exposure gain. Capped at 0.02 and at 30% of the median so scenes without true blacks
    /// are barely touched.
    ///
    /// Low key (`lowKey` 0...1, night scenes): the point moves to the 10th percentile with a 0.05 / 60%-of-median
    /// cap, so a noisy dark foreground (table) goes to black like in a stock Night shot instead of staying a
    /// brown field (full-frame p5 target 0).
    static func blackPoint(low: FloatPlane, floor: Float = 0, lowKey k: Float = 0) -> Float {
        guard low.data.count >= 64 else { return 0 }
        let sorted = low.data.sorted()
        let pct = 0.002 + 0.098 * Double(k)
        let p = sorted[Int(Double(sorted.count - 1) * pct)]
        let median = sorted[sorted.count / 2]
        if k > 0 {
            let cap = 0.02 + 0.03 * k, frac = 0.3 + 0.3 * k, scale = 0.9 + 0.1 * k
            return max(min(scale * p, cap, frac * median), floor, 0)
        }
        // `floor` = noise floor of very dark stacks: pure noise (zero-mean) is rectified by the per-channel
        // clamps and would show as bright speckle in the blacks, so it maps to black. Not capped by the median.
        return max(min(0.9 * p, 0.02, 0.3 * median), floor, 0)
    }

    /// Edge-aware smoothing of log2 luminance and the resulting multiplicative shadow-lift gain.
    static func gainMap(low: FloatPlane, params p: RenderParams) -> FloatPlane {
        let w = low.width, h = low.height
        var gain = FloatPlane(width: w, height: h, fill: 1)
        let maxEV = p.maxShadowLiftEV * p.shadowLift
        guard maxEV > 1e-4 else { return gain }
        let bp = blackPoint(low: low, floor: p.blackFloor, lowKey: p.lowKey)
        let logL = low.data.map { log2(max($0 - bp, 1e-4)) }
        let R = 6
        let inv2s = 1 / Float(2 * 3 * 3), inv2r = 1 / Float(2 * 0.8 * 0.8)
        var base = [Float](repeating: 0, count: w * h)
        logL.withUnsafeBufferPointer { l in base.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let c = l[y * w + x]
                    var a: Float = 0, ws: Float = 0
                    for dy in -R...R {
                        let yy = min(max(y + dy, 0), h - 1)
                        for dx in -R...R {
                            let xx = min(max(x + dx, 0), w - 1)
                            let v = l[yy * w + xx]
                            let wgt = exp(-Float(dx * dx + dy * dy) * inv2s - (v - c) * (v - c) * inv2r)
                            a += wgt * v; ws += wgt
                        }
                    }
                    o[y * w + x] = a / ws
                }
            }
        } }
        // Lift is relative to the scene's median (the auto exposure already placed the median): regions
        // 4+ stops below it get the full lift, regions at the median and above none. An absolute
        // threshold lifted the whole of a dark scene and flattened it into grey haze.
        let median = exp2(base.sorted()[base.count / 2])
        let full = median / 16, none = median
        for i in 0..<(w * h) {
            let b = exp2(base[i])
            let lift = maxEV * (1 - smoothstep(full, none, b)) * smoothstep(0.0008, 0.008, b)
            gain.data[i] = exp2(lift)
        }
        return gain
    }

    // MARK: Per-pixel curve (mirrors rd_tone)

    @inline(__always) static func rolloff(_ y: Float, knee k: Float) -> Float {
        y < k ? y : k + (1 - k) * (1 - exp(-(y - k) / (1 - k)))
    }

    @inline(__always) static func srgbEncode(_ v: Float) -> Float {
        v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    @inline(__always) static func hashNoise(_ x: Int, _ y: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: x) &* 374761393 &+ UInt32(truncatingIfNeeded: y) &* 668265263
        h = (h ^ (h >> 13)) &* 1274126177
        h ^= h >> 16
        return Float(h & 0xFFFF) / 32767.5 - 1      // [-1, 1]
    }

    @inline(__always) static func gainAt(_ g: UnsafeBufferPointer<Float>, w: Int, h: Int, x: Int, y: Int) -> Float {
        let B = Float(RenderConstants.toneBlock)
        let gx = (Float(x) + 0.5) / B - 0.5, gy = (Float(y) + 0.5) / B - 0.5
        let x0 = Int(gx.rounded(.down)), y0 = Int(gy.rounded(.down))
        let fx = gx - Float(x0), fy = gy - Float(y0)
        let xa = min(max(x0, 0), w - 1), xb = min(max(x0 + 1, 0), w - 1)
        let ya = min(max(y0, 0), h - 1), yb = min(max(y0 + 1, 0), h - 1)
        let top = g[ya * w + xa] * (1 - fx) + g[ya * w + xb] * fx
        let bot = g[yb * w + xa] * (1 - fx) + g[yb * w + xb] * fx
        return top * (1 - fy) + bot * fy
    }

    /// Camera -> P3, local gain, roll-off, sRGB, S-curve, dither. Writes both 16-bit outputs.
    static func apply(_ img: RGBAImage, matrix m: [Float], gainMap: FloatPlane, params p: RenderParams,
                      tone: PixelBuffer16, linear: PixelBuffer16) {
        let w = img.width, h = img.height
        let knee = 0.75 - 0.35 * p.highlights
        let ky = DNGColor.p3Luma.map { Float($0) }
        img.data.withUnsafeBufferPointer { d in gainMap.data.withUnsafeBufferPointer { g in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    var r = max(m[0] * d[i] + m[1] * d[i + 1] + m[2] * d[i + 2], 0)
                    var gg = max(m[3] * d[i] + m[4] * d[i + 1] + m[5] * d[i + 2], 0)
                    var b = max(m[6] * d[i] + m[7] * d[i + 1] + m[8] * d[i + 2], 0)
                    linear.pointer[i] = UInt16(min(r, 1) * 65535 + 0.5)
                    linear.pointer[i + 1] = UInt16(min(gg, 1) * 65535 + 0.5)
                    linear.pointer[i + 2] = UInt16(min(b, 1) * 65535 + 0.5)
                    linear.pointer[i + 3] = 65535
                    let gl = gainAt(g, w: gainMap.width, h: gainMap.height, x: x, y: y)
                    r = max(r - p.blackPoint, 0) * gl; gg = max(gg - p.blackPoint, 0) * gl; b = max(b - p.blackPoint, 0) * gl
                    let Y = ky[0] * r + ky[1] * gg + ky[2] * b
                    if Y > 1e-9 {
                        let ratio = rolloff(Y, knee: knee) / Y
                        r *= ratio; gg *= ratio; b *= ratio
                    }
                    let n = hashNoise(x, y) * p.dither
                    func finish(_ v: Float) -> UInt16 {
                        let e = srgbEncode(min(max(v, 0), 1))
                        let s = e + p.sContrast * e * (1 - e) * (2 * e - 1) + n
                        return UInt16(min(max(s, 0), 1) * 65535 + 0.5)
                    }
                    tone.pointer[i] = finish(r); tone.pointer[i + 1] = finish(gg); tone.pointer[i + 2] = finish(b)
                    tone.pointer[i + 3] = 65535
                }
            }
        } }
    }
}
