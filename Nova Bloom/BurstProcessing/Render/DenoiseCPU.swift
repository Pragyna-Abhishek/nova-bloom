//
//  DenoiseCPU.swift
//  Nova Bloom
//
//  Reference residual-noise reduction, driven by the per-pixel sigma carried in the alpha channel
//  (derived from MergedCFA.variance, so it adapts per pixel and to the number of merged frames).
//  The Metal kernels `rd_chroma_*`, `rd_luma_*` mirror this file.
//
//  Colour space: Y = (R + 2G + B) / 4, C1 = R - Y, C2 = B - Y (G = Y - (C1 + C2) / 2) on the
//  white-balanced camera RGB. Y is untouched by the chroma stage, so the two stages are independent.
//
//  Chroma (strong): 4x4 box downsample of C1, C2 (16x noise-variance reduction), two passes of a
//  joint bilateral filter at low resolution (spatial gaussian, range tolerance in units of the known
//  chroma sigma, plus a luma guide so colour edges that coincide with luma edges survive), then a
//  luma-guided joint-bilateral upsample back to full resolution.
//
//  Luma (gentle): non-local means "lite" (3x3 patches, 7x7 search) with h proportional to the
//  local sigma, followed by noise-cored unsharp masking (sharpen only detail above the noise).
//

import Foundation

struct ChromaLowRes {
    var width: Int
    var height: Int
    var y: [Float], c1: [Float], c2: [Float]
    /// Chroma noise sigma of each low-res cell.
    var sigma: [Float]
}

enum DenoiseCPU {
    // MARK: Parameters shared with the Metal kernels

    struct Params {
        var spatialSigma: Float      // low-res pixels
        var chromaTolerance: Float   // multiples of chroma sigma
        var lumaGuide: Float         // multiples of luma sigma (low-res)
        var upsampleBlend: Float     // 0...1 mix of denoised chroma into full-res chroma
        var nlmH: Float              // NLM h in multiples of sigma
        var nlmBlend: Float          // mix of NLM result with the input
        var sharpAmount: Float
        var coring: Float            // detail below coring * sigma is not sharpened

        init(_ p: RenderParams) {
            let c = p.chromaStrength
            spatialSigma = 1.2 + 2.0 * c
            chromaTolerance = 1.0 + 5.0 * c
            lumaGuide = 3.0
            upsampleBlend = min(1, 0.2 + 0.8 * c)
            nlmH = 0.35 + 1.45 * p.lumaStrength
            nlmBlend = min(1, 1.6 * p.lumaStrength)
            sharpAmount = 1.5 * p.sharpness
            coring = 1.5
        }
    }
    static let chromaRadius = 4
    static let chromaPasses = 2
    static let nlmSearchRadius = 3

    @inline(__always) static func luma(_ r: Float, _ g: Float, _ b: Float) -> Float { 0.25 * (r + 2 * g + b) }

    // MARK: Chroma

    static func chromaDown(_ img: RGBAImage) -> ChromaLowRes {
        let B = RenderConstants.chromaBlock
        let lw = (img.width + B - 1) / B, lh = (img.height + B - 1) / B
        var low = ChromaLowRes(width: lw, height: lh, y: [Float](repeating: 0, count: lw * lh),
                               c1: [Float](repeating: 0, count: lw * lh), c2: [Float](repeating: 0, count: lw * lh),
                               sigma: [Float](repeating: 0, count: lw * lh))
        img.data.withUnsafeBufferPointer { d in
            low.y.withUnsafeMutableBufferPointer { yp in low.c1.withUnsafeMutableBufferPointer { c1p in
            low.c2.withUnsafeMutableBufferPointer { c2p in low.sigma.withUnsafeMutableBufferPointer { sp in
                DispatchQueue.concurrentPerform(iterations: lh) { by in
                    for bx in 0..<lw {
                        var sy: Float = 0, s1: Float = 0, s2: Float = 0, sv: Float = 0, n: Float = 0
                        for yy in (by * B)..<min(by * B + B, img.height) {
                            for xx in (bx * B)..<min(bx * B + B, img.width) {
                                let i = (yy * img.width + xx) * 4
                                let y = luma(d[i], d[i + 1], d[i + 2])
                                sy += y; s1 += d[i] - y; s2 += d[i + 2] - y; sv += d[i + 3] * d[i + 3]; n += 1
                            }
                        }
                        let o = by * lw + bx
                        yp[o] = sy / n; c1p[o] = s1 / n; c2p[o] = s2 / n
                        sp[o] = (sv / n).squareRoot() * RenderConstants.chromaLowSigmaScale
                    }
                }
            } } } }
        }
        return low
    }

    static func chromaBilateral(_ low: ChromaLowRes, params p: Params) -> ChromaLowRes {
        var cur = low
        let lw = low.width, lh = low.height
        let R = chromaRadius
        let inv2ss = 1 / (2 * p.spatialSigma * p.spatialSigma)
        for _ in 0..<chromaPasses {
            var next = cur
            cur.c1.withUnsafeBufferPointer { c1 in cur.c2.withUnsafeBufferPointer { c2 in
            cur.y.withUnsafeBufferPointer { yy in cur.sigma.withUnsafeBufferPointer { sg in
            next.c1.withUnsafeMutableBufferPointer { o1 in next.c2.withUnsafeMutableBufferPointer { o2 in
                DispatchQueue.concurrentPerform(iterations: lh) { y in
                    for x in 0..<lw {
                        let i = y * lw + x
                        let sc = max(sg[i], 1e-9)
                        let invC = 1 / (2 * p.chromaTolerance * p.chromaTolerance * sc * sc)
                        let sy = sc * RenderConstants.lumaLowOverChromaLow      // luma sigma at low-res
                        let invY = 1 / (2 * p.lumaGuide * p.lumaGuide * max(sy, 1e-9) * max(sy, 1e-9))
                        var a1: Float = 0, a2: Float = 0, ws: Float = 0
                        for dy in -R...R {
                            let yq = min(max(y + dy, 0), lh - 1)
                            for dx in -R...R {
                                let xq = min(max(x + dx, 0), lw - 1)
                                let j = yq * lw + xq
                                let ds = Float(dx * dx + dy * dy)
                                let dc1 = c1[j] - c1[i], dc2 = c2[j] - c2[i], dyy = yy[j] - yy[i]
                                let wgt = exp(-ds * inv2ss - (dc1 * dc1 + dc2 * dc2) * invC - dyy * dyy * invY)
                                a1 += wgt * c1[j]; a2 += wgt * c2[j]; ws += wgt
                            }
                        }
                        o1[i] = a1 / ws; o2[i] = a2 / ws
                    }
                }
            } } } } } }
            cur = next
        }
        return cur
    }

    static func chromaApply(_ img: RGBAImage, low: ChromaLowRes, params p: Params) -> RGBAImage {
        var out = img
        let B = Float(RenderConstants.chromaBlock)
        let w = img.width, h = img.height, lw = low.width, lh = low.height
        img.data.withUnsafeBufferPointer { d in out.data.withUnsafeMutableBufferPointer { o in
        low.y.withUnsafeBufferPointer { ly in low.c1.withUnsafeBufferPointer { lc1 in low.c2.withUnsafeBufferPointer { lc2 in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let gy = (Float(y) + 0.5) / B - 0.5
                let y0 = Int(gy.rounded(.down)); let fy = gy - Float(y0)
                for x in 0..<w {
                    let gx = (Float(x) + 0.5) / B - 0.5
                    let x0 = Int(gx.rounded(.down)); let fx = gx - Float(x0)
                    let i = (y * w + x) * 4
                    let Y = luma(d[i], d[i + 1], d[i + 2])
                    let sig = d[i + 3]
                    var a1: Float = 0, a2: Float = 0, ws: Float = 0, b1: Float = 0, b2: Float = 0, bw: Float = 0
                    for t in 0..<4 {
                        let xo = t & 1, yo = t >> 1
                        let xq = min(max(x0 + xo, 0), lw - 1), yq = min(max(y0 + yo, 0), lh - 1)
                        let j = yq * lw + xq
                        let wb = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy)
                        let tol = 3 * sig + 0.1 * abs(ly[j]) + 1e-9
                        let dy = Y - ly[j]
                        let wgt = wb * exp(-dy * dy / (2 * tol * tol))
                        a1 += wgt * lc1[j]; a2 += wgt * lc2[j]; ws += wgt
                        b1 += wb * lc1[j]; b2 += wb * lc2[j]; bw += wb
                    }
                    var c1u: Float, c2u: Float
                    if ws > 1e-4 * bw { c1u = a1 / ws; c2u = a2 / ws } else { c1u = b1 / bw; c2u = b2 / bw }
                    let c1 = d[i] - Y, c2 = d[i + 2] - Y
                    c1u = c1 + p.upsampleBlend * (c1u - c1); c2u = c2 + p.upsampleBlend * (c2u - c2)
                    o[i] = Y + c1u; o[i + 2] = Y + c2u; o[i + 1] = Y - 0.5 * (c1u + c2u); o[i + 3] = d[i + 3]
                }
            }
        } } } } }
        return out
    }

    static func chromaDenoise(_ img: RGBAImage, params rp: RenderParams) -> RGBAImage {
        guard rp.chromaStrength > 0.001 else { return img }
        let p = Params(rp)
        let low = chromaBilateral(chromaDown(img), params: p)
        return chromaApply(img, low: low, params: p)
    }

    // MARK: Luma

    static func extractLuma(_ img: RGBAImage) -> FloatPlane {
        var out = FloatPlane(width: img.width, height: img.height)
        let n = img.width * img.height
        img.data.withUnsafeBufferPointer { d in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: img.height) { y in
                for i in (y * img.width)..<((y + 1) * img.width) { o[i] = luma(d[i * 4], d[i * 4 + 1], d[i * 4 + 2]) }
            }
        } }
        _ = n
        return out
    }

    /// Non-local means on the luma plane; `sigma` comes from the alpha channel of `img`.
    static func lumaNLM(_ y: FloatPlane, sigma img: RGBAImage, params p: Params) -> FloatPlane {
        let w = y.width, h = y.height
        var out = y
        let S = nlmSearchRadius
        y.data.withUnsafeBufferPointer { yp in img.data.withUnsafeBufferPointer { d in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { py in
                for px in 0..<w {
                    let sg = d[(py * w + px) * 4 + 3]
                    let c = yp[py * w + px]
                    if sg <= 1e-9 { o[py * w + px] = c; continue }
                    let invH2 = 1 / (p.nlmH * p.nlmH * sg * sg)
                    let nz = sg * sg
                    // 3x3 patch around p, clamped.
                    var pp = [Float](repeating: 0, count: 9)
                    for k in 0..<9 {
                        let xx = min(max(px + k % 3 - 1, 0), w - 1), yy = min(max(py + k / 3 - 1, 0), h - 1)
                        pp[k] = yp[yy * w + xx]
                    }
                    var acc: Float = 0, ws: Float = 0
                    for qy in -S...S { for qx in -S...S {
                        let cx = min(max(px + qx, 0), w - 1), cy = min(max(py + qy, 0), h - 1)
                        var d2: Float = 0
                        for k in 0..<9 {
                            let xx = min(max(cx + k % 3 - 1, 0), w - 1), yy = min(max(cy + k / 3 - 1, 0), h - 1)
                            let dd = pp[k] - yp[yy * w + xx]; d2 += dd * dd
                        }
                        d2 *= (1.0 / 9.0)
                        let wgt = exp(-max(d2 - nz, 0) * invH2)
                        acc += wgt * yp[cy * w + cx]; ws += wgt
                    } }
                    let nl = acc / ws
                    o[py * w + px] = c + p.nlmBlend * (nl - c)
                }
            }
        } } }
        return out
    }

    /// Replaces the luma of `img` by the denoised luma plus noise-cored unsharp detail.
    static func lumaFinish(_ img: RGBAImage, denoised yd: FloatPlane, params p: Params) -> RGBAImage {
        var out = img
        let w = img.width, h = img.height
        let k: [Float] = [1, 4, 6, 4, 1]
        img.data.withUnsafeBufferPointer { d in yd.data.withUnsafeBufferPointer { yp in out.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let yOrig = luma(d[i], d[i + 1], d[i + 2])
                    var ynew = yp[y * w + x]
                    if p.sharpAmount > 0 {
                        var blur: Float = 0
                        for dy in -2...2 {
                            let yy = min(max(y + dy, 0), h - 1)
                            for dx in -2...2 {
                                let xx = min(max(x + dx, 0), w - 1)
                                blur += k[dy + 2] * k[dx + 2] * yp[yy * w + xx]
                            }
                        }
                        blur *= (1.0 / 256.0)
                        let detail = yp[y * w + x] - blur
                        let t = p.coring * d[i + 3]
                        let core = detail * detail / (detail * detail + t * t + 1e-20)
                        ynew += p.sharpAmount * core * detail
                    }
                    let dY = ynew - yOrig
                    o[i] = d[i] + dY; o[i + 1] = d[i + 1] + dY; o[i + 2] = d[i + 2] + dY; o[i + 3] = d[i + 3]
                }
            }
        } } }
        return out
    }

    /// Chroma, then luma (denoise + sharpen).
    static func denoise(_ img: RGBAImage, params rp: RenderParams) -> RGBAImage {
        let p = Params(rp)
        let chroma = chromaDenoise(img, params: rp)
        if rp.lumaStrength <= 0.001 && rp.sharpness <= 0.001 { return chroma }
        let yd = rp.lumaStrength > 0.001 ? lumaNLM(extractLuma(chroma), sigma: chroma, params: p) : extractLuma(chroma)
        return lumaFinish(chroma, denoised: yd, params: p)
    }
}
