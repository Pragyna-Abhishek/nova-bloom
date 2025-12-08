//
//  LumaPyramid.swift
//  Nova Bloom
//
//  Phase 4: half-resolution luminance image built straight from 2x2 Bayer neighborhoods,
//  plus a box-filtered pyramid. Pure Swift (no Metal), unit-testable.
//

import Foundation

/// Single-channel Float image, row-major, normalized so that 0 = black level and 1 = white level.
struct LumaImage {
    var width: Int
    var height: Int
    var data: [Float]

    init(width: Int, height: Int, data: [Float]) {
        precondition(data.count == width * height)
        self.width = width; self.height = height; self.data = data
    }

    init(width: Int, height: Int, fill: Float = 0) {
        self.init(width: width, height: height, data: [Float](repeating: fill, count: width * height))
    }

    /// 2x2 box average (variance of independent noise drops by 4).
    func downsampled() -> LumaImage {
        let w2 = width / 2, h2 = height / 2
        var out = [Float](repeating: 0, count: w2 * h2)
        let w = width
        data.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for y in 0..<h2 {
                    let r0 = (2 * y) * w, r1 = r0 + w
                    for x in 0..<w2 {
                        let s = src[r0 + 2 * x] + src[r0 + 2 * x + 1] + src[r1 + 2 * x] + src[r1 + 2 * x + 1]
                        dst[y * w2 + x] = s * 0.25
                    }
                }
            }
        }
        return LumaImage(width: w2, height: h2, data: out)
    }

    var mean: Float {
        guard !data.isEmpty else { return 0 }
        var s = 0.0
        for v in data { s += Double(v) }
        return Float(s / Double(data.count))
    }
}

/// Luminance pyramid; `levels[0]` is half-resolution of the sensor (about 2016x1512), each next level halves.
struct LumaPyramid {
    var levels: [LumaImage]

    var base: LumaImage { levels[0] }
    var width: Int { levels[0].width }
    var height: Int { levels[0].height }

    static let defaultLevelCount = 4

    init(levels: [LumaImage]) { self.levels = levels }

    init(base: LumaImage, levelCount: Int = LumaPyramid.defaultLevelCount) {
        var l = [base]
        while l.count < levelCount, let last = l.last, last.width >= 32, last.height >= 32 {
            l.append(last.downsampled())
        }
        self.levels = l
    }

    // MARK: Building from a CFA plane

    /// Builds the half-resolution luma image from a tightly packed UInt16 CFA buffer
    /// (`info.bufferWidth` x `info.bufferHeight`). Each output pixel is the mean of one 2x2 Bayer cell
    /// (R+G+G+B, no white balance), black-subtracted and scaled to 0-1. The crop offsets are even, so
    /// every 2x2 cell is a complete Bayer quad whatever the pattern.
    static func lumaImage(cfa: UnsafeBufferPointer<UInt16>, info: BayerFrameInfo) -> LumaImage {
        let hw = info.halfWidth, hh = info.halfHeight
        var out = [Float](repeating: 0, count: hw * hh)
        let bw = info.bufferWidth
        let black = Float(info.blackLevel)
        let inv = 1 / (4 * Float(max(1, info.whiteLevel - info.blackLevel)))
        let off = 4 * black
        let cropX = info.cropX, cropY = info.cropY
        out.withUnsafeMutableBufferPointer { dst in
            let dstBase = dst.baseAddress!
            let chunk = 32
            let chunks = (hh + chunk - 1) / chunk
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                let yEnd = min(hh, (c + 1) * chunk)
                for y in (c * chunk)..<yEnd {
                    let r0 = (cropY + 2 * y) * bw + cropX
                    let r1 = r0 + bw
                    let o = dstBase + y * hw
                    for x in 0..<hw {
                        let s = Float(cfa[r0 + 2 * x]) + Float(cfa[r0 + 2 * x + 1])
                              + Float(cfa[r1 + 2 * x]) + Float(cfa[r1 + 2 * x + 1])
                        o[x] = (s - off) * inv
                    }
                }
            }
        }
        return LumaImage(width: hw, height: hh, data: out)
    }

    static func make(cfa: UnsafeBufferPointer<UInt16>, info: BayerFrameInfo,
                     levelCount: Int = defaultLevelCount) -> LumaPyramid {
        LumaPyramid(base: lumaImage(cfa: cfa, info: info), levelCount: levelCount)
    }

    static func make(cfa: [UInt16], info: BayerFrameInfo, levelCount: Int = defaultLevelCount) -> LumaPyramid {
        cfa.withUnsafeBufferPointer { make(cfa: $0, info: info, levelCount: levelCount) }
    }

    /// `.cfa` file bytes (little-endian UInt16, tightly packed). Returns nil if the size does not match.
    static func make(cfaData: Data, info: BayerFrameInfo, levelCount: Int = defaultLevelCount) -> LumaPyramid? {
        guard cfaData.count >= info.bufferWidth * info.bufferHeight * 2 else { return nil }
        let count = info.bufferWidth * info.bufferHeight
        // Copy to guarantee alignment (Data slices need not be 2-byte aligned).
        var words = [UInt16](repeating: 0, count: count)
        words.withUnsafeMutableBytes { _ = cfaData.copyBytes(to: $0, count: count * 2) }
        return make(cfa: words, info: info, levelCount: levelCount)
    }

    /// Expected variance of a base-level luma pixel (normalized units) from the DNG NoiseProfile
    /// (var(raw) = S*x + O, x = normalized signal). Luma is a mean of 4 raw pixels, so var/4.
    /// `signal` defaults to the image mean.
    func expectedNoiseVariance(info: BayerFrameInfo, signal: Float? = nil) -> Float {
        let x = max(0, signal ?? base.mean)
        let s = Float(info.noiseS ?? 1e-3), o = Float(info.noiseO ?? 1e-5)
        return max(1e-9, (s * x + o) / 4)
    }
}
