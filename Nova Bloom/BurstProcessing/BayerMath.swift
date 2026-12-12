//
//  BayerMath.swift
//  Nova Bloom
//
//  Pure-Swift reference implementation of the sensor-domain decode and robust merge (Phases 3-5).
//  The Metal kernels in Metal/BayerKernels.metal mirror these functions line by line; this code is
//  what the unit tests exercise (iOS simulators are not available, and it is the CPU fallback when
//  no Metal device exists).
//
//  Conventions
//  - Full-resolution mosaic: one float per CFA site over the active area (e.g. 4032 x 3024), row
//    major, in the pattern of the cropped buffer. Position index = (y & 1) * 2 + (x & 1).
//  - Decoded values are linear, black-subtracted, divided by (white - black) and multiplied by
//    the exposure gain that maps the frame to the reference exposure scale. They are NOT clamped
//    at zero: clipping noise would bias the mean.
//  - Noise: var = S*signal + O for signal in 0...1 normalized units (DNG NoiseProfile). After a
//    gain g the variance is g*S*x' + g^2*O (x' = g*x).
//
//  Merge (per CFA site, full resolution)
//  - Alignment vectors are in half-resolution pixels. A full-resolution site (X, Y) of colour
//    parity (px, py) = (X & 1, Y & 1) is merged with the SAME-COLOUR lattice of the moving frame:
//    the sites (px + 2i, py + 2j). The sample position in lattice units is
//    (X >> 1, Y >> 1) + vector, and the value is the bilinear interpolation of the 4 surrounding
//    same-colour sites. This is exactly "shift by 2*vector full-res pixels, sampled on the
//    same-colour lattice", so an integer half-res vector reproduces the site exactly while a
//    fractional vector averages same-colour sites 2 px apart (a mild low-pass of the moving frame;
//    sub-lattice detail is only recovered by super-resolution, which is future work).
//  - Per sample: weight = tileConfidence * outlierWeight / variance. Clipped taps are excluded
//    (weight 0). Where no frame has a valid sample the reference value is used.
//  - Outlier weight (frames other than the reference): z^2 = (frame - ref)^2 / (var_ref + var_frame)
//    pooled over a (2R+1)^2 window of valid sites (also over the 3x3 window, the larger mean wins), t = sqrt(mean z^2); weight 1 for t <= k, smooth
//    falloff to 0 at t >= 2k, with k = ProcessingSettings.motionRobustness.
//  - Merged variance = sum(a^2 / var) / (sum(a / var))^2 with a = confidence * outlierWeight.
//

import Foundation

// MARK: - CFA layout

enum CFALayout {
    /// Offsets (x, y) of the channels R, G1, G2, B inside a 2x2 block of the buffer, for a
    /// pattern string such as "RGGB" or "BGGR" (row-major order of the block). G1 is the green
    /// that shares a row with red. Returns nil for an invalid pattern.
    static func offsets(pattern: String) -> [(x: Int, y: Int)]? {
        let letters = Array(pattern.uppercased())
        guard letters.count == 4, letters.filter({ $0 == "R" }).count == 1,
              letters.filter({ $0 == "B" }).count == 1, letters.filter({ $0 == "G" }).count == 2 else { return nil }
        var r = (x: 0, y: 0), g1 = (x: 0, y: 0), g2 = (x: 0, y: 0), b = (x: 0, y: 0)
        for i in 0..<4 {
            let pos = (x: i % 2, y: i / 2)
            switch letters[i] {
            case "R": r = pos
            case "B": b = pos
            default:
                let partner = letters[pos.y * 2 + (pos.x ^ 1)]
                if partner == "R" { g1 = pos } else { g2 = pos }
            }
        }
        return [r, g1, g2, b]
    }

    /// Index `y*2+x` of the 2x2 position of each output channel (R, G1, G2, B).
    static func positionIndices(pattern: String) -> [Int]? {
        offsets(pattern: pattern)?.map { $0.y * 2 + $0.x }
    }
}

// MARK: - Hot pixels

/// Bitmap of defective pixels in *buffer* coordinates (index = y * width + x).
struct HotPixelMask {
    let width: Int
    let height: Int
    private(set) var bits: [UInt32]

    init(indices: [Int], width: Int, height: Int) {
        self.width = width
        self.height = height
        bits = [UInt32](repeating: 0, count: (width * height + 31) / 32 + 1)
        for i in indices where i >= 0 && i < width * height {
            bits[i >> 5] |= UInt32(1) << UInt32(i & 31)
        }
    }

    func contains(_ index: Int) -> Bool {
        (bits[index >> 5] >> UInt32(index & 31)) & 1 != 0
    }
}

// MARK: - Decode

struct BayerDecodeParams {
    /// Black level per output channel (R, G1, G2, B), in stored word units.
    var black: [Float]
    /// 1 / (white - black) per output channel.
    var invRange: [Float]
    /// Exposure normalization: reference scale / frame scale (scale = shutter * ISO).
    var gain: Float

    /// Builds decode parameters. `calibration` (lens-covered table) refines the black level per
    /// CFA channel when it is close to the DNG value (within 3% of the range); otherwise the DNG
    /// BlackLevel is used.
    static func make(info: BayerFrameInfo, calibration: NoiseCalibration?, gain: Double) -> BayerDecodeParams {
        var black = [Double](repeating: info.blackLevel, count: 4)
        if let cal = calibration, let blacks = cal.blackOffset(iso: info.iso, shutter: info.exposure), blacks.count == 4,
           let pos = CFALayout.positionIndices(pattern: info.pattern) {
            let tolerance = 0.03 * (info.whiteLevel - info.blackLevel)
            for c in 0..<4 where abs(blacks[pos[c]] - info.blackLevel) <= tolerance {
                black[c] = blacks[pos[c]]
            }
        }
        if let over = info.blackOverride, over.count == 4, let pos = CFALayout.positionIndices(pattern: info.pattern) {
            for c in 0..<4 { black[c] = over[pos[c]] }
        }
        return BayerDecodeParams(black: black.map(Float.init),
                                 invRange: black.map { Float(1.0 / max(1, info.whiteLevel - $0)) },
                                 gain: Float(gain))
    }

    /// Values indexed by 2x2 position (y * 2 + x) instead of by channel; `positions` is
    /// `CFALayout.positionIndices` (position of R, G1, G2, B).
    func byPosition(_ perChannel: [Float], positions: [Int]) -> [Float] {
        var out = [Float](repeating: 0, count: 4)
        for c in 0..<4 { out[positions[c]] = perChannel[c] }
        return out
    }
}

extension CFALayout {
    /// Channel (0 R, 1 G1, 2 G2, 3 B) at each 2x2 position index (y * 2 + x).
    static func channelOfPosition(pattern: String) -> [Int]? {
        guard let pos = positionIndices(pattern: pattern) else { return nil }
        var out = [Int](repeating: 0, count: 4)
        for c in 0..<4 { out[pos[c]] = c }
        return out
    }
}

enum BayerCPU {
    /// CPU mirror of the `decodeFull` kernel: UInt16 CFA buffer -> full-resolution active-area
    /// mosaic of normalised, exposure-scaled floats (`activeWidth * activeHeight`).
    static func decodeFull(cfa: UnsafeBufferPointer<UInt16>,
                           info: BayerFrameInfo,
                           params: BayerDecodeParams,
                           hotPixels: HotPixelMask? = nil) -> [Float] {
        let w = info.activeWidth, h = info.activeHeight
        var out = [Float](repeating: 0, count: w * h)
        guard let channelOfPos = CFALayout.channelOfPosition(pattern: info.pattern),
              cfa.count >= info.bufferWidth * info.bufferHeight else { return out }
        let bw = info.bufferWidth, bh = info.bufferHeight
        let neighbours = [(-2, 0), (2, 0), (0, -2), (0, 2)]
        for y in 0..<h {
            for x in 0..<w {
                let c = channelOfPos[(y & 1) * 2 + (x & 1)]
                let bx = info.cropX + x, by = info.cropY + y
                let idx = by * bw + bx
                var raw = Float(cfa[idx])
                if let hot = hotPixels, hot.contains(idx) {
                    var sum: Float = 0, n: Float = 0
                    for (dx, dy) in neighbours {
                        let nx = bx + dx, ny = by + dy
                        if nx < 0 || ny < 0 || nx >= bw || ny >= bh { continue }
                        let nidx = ny * bw + nx
                        if hot.contains(nidx) { continue }
                        sum += Float(cfa[nidx]); n += 1
                    }
                    if n > 0 { raw = sum / n }
                }
                out[y * w + x] = (raw - params.black[c]) * params.invRange[c] * params.gain
            }
        }
        return out
    }
}

// MARK: - Merge noise model

struct MergeNoise {
    /// Shot-noise slope S in normalized units of the frame (before the exposure gain).
    var shotS: Float
    /// Read-noise variance per channel (R, G1, G2, B) in normalized units (before the gain).
    var readVar: [Float]
    var gain: Float
    /// Samples at or above `satLevel * gain` (decoded units) are treated as clipped.
    var satLevel: Float = 0.98

    var satThreshold: Float { satLevel * gain }

    /// Variance of a decoded sample (reference exposure scale) of channel `c` with the given signal.
    /// Mirrors `sampleVariance` in the Metal kernel.
    func variance(signal: Float, channel c: Int) -> Float {
        max(gain * shotS * max(signal, 0) + gain * gain * readVar[c], 1e-12)
    }

    /// Per-frame noise parameters. Priority: calibration read noise (per channel, converted to
    /// normalized units) > DNG NoiseProfile O > a rough ISO-scaled fallback.
    static func make(info: BayerFrameInfo, calibration: NoiseCalibration?, gain: Double) -> MergeNoise {
        let isoScale = max(0.25, info.iso / 100.0)
        let s = info.noiseS ?? 3e-4 * isoScale
        let o = info.noiseO ?? 1e-6 * isoScale * isoScale
        var readVar = [Double](repeating: o, count: 4)
        if let cal = calibration, let rv = cal.readNoiseVariance(iso: info.iso, shutter: info.exposure), rv.count == 4,
           let pos = CFALayout.positionIndices(pattern: info.pattern) {
            let range = max(1, info.whiteLevel - info.blackLevel)
            for c in 0..<4 {
                let v = rv[pos[c]] / (range * range)
                if v > 0 { readVar[c] = v }
            }
        }
        return MergeNoise(shotS: Float(s), readVar: readVar.map(Float.init), gain: Float(gain))
    }
}

// MARK: - Alignment field sampling

extension AlignmentField {
    /// Bilinear interpolation of the vectors and confidences between tile centres, for the
    /// half-res pixel (x, y). Mirrors `sampleField` in the Metal kernel.
    func sample(x: Int, y: Int) -> (vector: SIMD2<Float>, confidence: Float) {
        guard tilesX > 0, tilesY > 0, vectors.count >= tilesX * tilesY else { return (.zero, 1) }
        let gx = (Float(x) + 0.5) / Float(tileSize) - 0.5
        let gy = (Float(y) + 0.5) / Float(tileSize) - 0.5
        let fx0 = gx.rounded(.down), fy0 = gy.rounded(.down)
        let fx = gx - fx0, fy = gy - fy0
        let x0 = Int(fx0), y0 = Int(fy0)
        let xa = min(max(x0, 0), tilesX - 1), xb = min(max(x0 + 1, 0), tilesX - 1)
        let ya = min(max(y0, 0), tilesY - 1), yb = min(max(y0 + 1, 0), tilesY - 1)
        let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy
        func at(_ tx: Int, _ ty: Int) -> Int { ty * tilesX + tx }
        var v = vectors[at(xa, ya)] * w00 + vectors[at(xb, ya)] * w10
        v += vectors[at(xa, yb)] * w01 + vectors[at(xb, yb)] * w11
        var c: Float = 0
        if confidence.count >= tilesX * tilesY {
            c = confidence[at(xa, ya)] * w00 + confidence[at(xb, ya)] * w10
            c += confidence[at(xa, yb)] * w01 + confidence[at(xb, yb)] * w11
        } else {
            c = 1
        }
        return (v, min(max(c, 0), 1))
    }
}


// MARK: - Merge result (half-resolution view)

/// Half-resolution RGGB view of a merged mosaic, used by the preview renderer (`RawRenderer`).
struct MergedBayer {
    let width: Int
    let height: Int
    /// Merged linear RGGB planes (reference exposure scale), interleaved, 4 floats per pixel.
    var planes: [Float]
    var framesMerged: Int = 0
}

extension MergedCFA {
    /// Collapses the full-resolution mosaic to half-resolution R, G1, G2, B planes (each plane is
    /// simply the samples of that CFA site; no averaging).
    func halfResPlanes() -> MergedBayer? {
        guard let offsets = CFALayout.offsets(pattern: pattern) else { return nil }
        let hw = width / 2, hh = height / 2
        var planes = [Float](repeating: 0, count: hw * hh * 4)
        for y in 0..<hh {
            for x in 0..<hw {
                for c in 0..<4 {
                    planes[(y * hw + x) * 4 + c] = samples[(y * 2 + offsets[c].y) * width + x * 2 + offsets[c].x]
                }
            }
        }
        return MergedBayer(width: hw, height: hh, planes: planes, framesMerged: framesMerged)
    }
}

// MARK: - Robust merge kernels (CPU reference)

enum BayerMerge {
    /// Marks "no valid sample" in warped buffers (clipped or outside the frame).
    static let invalid: Float = -1e9
    static let invalidThreshold: Float = -1e8
    /// Outlier statistics are pooled over a (2 * poolRadius + 1)^2 window of sites.
    static let poolRadius = 2
    /// Lower bound for k: below this, pure noise would be down-weighted.
    static let minRobustness: Float = 1.5

    /// Smooth outlier weight: 1 for rms z <= k, 0 for rms z >= 2k, smoothstep in between.
    static func outlierWeight(rmsZ t: Float, k: Float) -> Float {
        if t <= k { return 1 }
        if t >= 2 * k { return 0 }
        let s = (t - k) / k
        return 1 - s * s * (3 - 2 * s)
    }

    /// Samples `frame` (full-res mosaic) on the same-colour lattice at (X>>1, Y>>1) + field vector
    /// (half-res units). Clipped (>= satThreshold) and out-of-frame taps are excluded and the
    /// remaining bilinear weights renormalised; sites without any valid tap get `invalid`.
    static func warp(frame: [Float], width: Int, height: Int, field: AlignmentField?,
                     satThreshold: Float) -> [Float] {
        var out = [Float](repeating: invalid, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                var vec = SIMD2<Float>.zero
                if let field { vec = field.sample(x: x >> 1, y: y >> 1).vector }
                let u = Float(x >> 1) + vec.x, v = Float(y >> 1) + vec.y
                let fu = u.rounded(.down), fv = v.rounded(.down)
                let fx = u - fu, fy = v - fv
                let i0 = Int(fu), j0 = Int(fv)
                let px = x & 1, py = y & 1
                var covered: Float = 0, accum: Float = 0
                for dj in 0...1 {
                    for di in 0...1 {
                        let wt = (di == 0 ? 1 - fx : fx) * (dj == 0 ? 1 - fy : fy)
                        if wt <= 1e-6 { continue }
                        let tx = px + 2 * (i0 + di), ty = py + 2 * (j0 + dj)
                        if tx < 0 || ty < 0 || tx >= width || ty >= height { continue }
                        let s = frame[ty * width + tx]
                        if s >= satThreshold { continue }
                        covered += wt
                        accum += wt * s
                    }
                }
                if covered >= 1e-3 { out[y * width + x] = accum / covered }
            }
        }
        return out
    }

    /// z^2 = (warped - ref)^2 / (var_ref + var_frame) per site, -1 where either sample is invalid
    /// or the reference is clipped. The signal for both variances is the mean of the two samples.
    static func outlierZ2(warped: [Float], ref: [Float], width: Int, height: Int,
                          channelOfPosition: [Int], refNoise: MergeNoise, noise: MergeNoise) -> [Float] {
        var out = [Float](repeating: -1, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let m = warped[i], r = ref[i]
                if m < invalidThreshold || r >= refNoise.satThreshold { continue }
                let c = channelOfPosition[(y & 1) * 2 + (x & 1)]
                let signal = 0.5 * (m + r)
                let v = refNoise.variance(signal: signal, channel: c) + noise.variance(signal: signal, channel: c)
                let d = m - r
                out[i] = d * d / v
            }
        }
        return out
    }

    /// Outlier weight at a site from the pooled z^2 map (1 when the window has no valid sample). The statistic is the
    /// larger of the 5x5 mean and the 3x3 mean: a displaced contour that covers only a few sites is not diluted by
    /// agreeing neighbours (noise alone keeps both means near 1, far below k^2 >= 2.25).
    static func pooledOutlierWeight(z2: [Float], width: Int, height: Int, x: Int, y: Int, k: Float) -> Float {
        var sum: Float = 0, n: Float = 0
        var sum3: Float = 0, n3: Float = 0
        let r = poolRadius
        for yy in max(0, y - r)...min(height - 1, y + r) {
            for xx in max(0, x - r)...min(width - 1, x + r) {
                let z = z2[yy * width + xx]
                if z >= 0 {
                    sum += z; n += 1
                    if abs(xx - x) <= 1 && abs(yy - y) <= 1 { sum3 += z; n3 += 1 }
                }
            }
        }
        if n == 0 { return 1 }
        var m = sum / n
        if n3 > 0 { m = max(m, sum3 / n3) }
        return outlierWeight(rmsZ: m.squareRoot(), k: k)
    }
}

// MARK: - CPU streaming merge

/// Streaming robust inverse-variance merge at full resolution. Call `setReference` first, then
/// `add` for every other frame. Accumulators: sum(w x), sum(w), sum(a^2 / var).
final class CPUFullResAccumulator {
    let width: Int
    let height: Int
    let channelOfPosition: [Int]
    private(set) var sumWX: [Float]
    private(set) var sumW: [Float]
    private(set) var sumA2V: [Float]
    private var ref: [Float] = []
    private var refNoise: MergeNoise?
    private(set) var framesMerged = 0

    init(width: Int, height: Int, pattern: String) {
        self.width = width
        self.height = height
        self.channelOfPosition = CFALayout.channelOfPosition(pattern: pattern) ?? [0, 1, 2, 3]
        sumWX = [Float](repeating: 0, count: width * height)
        sumW = sumWX
        sumA2V = sumWX
    }

    /// Adds the reference frame (identity alignment, exposure gain 1). Must be the first call.
    func setReference(frame: [Float], noise: MergeNoise) {
        precondition(frame.count == width * height && ref.isEmpty)
        ref = frame
        refNoise = noise
        let warped = BayerMerge.warp(frame: frame, width: width, height: height, field: nil,
                                     satThreshold: noise.satThreshold)
        accumulate(warped: warped, z2: nil, field: nil, noise: noise, robustness: nil)
        framesMerged += 1
    }

    /// Adds a frame already decoded onto the reference exposure scale. `robustness` is k
    /// (nil disables the outlier test).
    func add(frame: [Float], noise: MergeNoise, field: AlignmentField? = nil, robustness: Float? = nil) {
        precondition(frame.count == width * height && !ref.isEmpty, "setReference first")
        let warped = BayerMerge.warp(frame: frame, width: width, height: height, field: field,
                                     satThreshold: noise.satThreshold)
        var z2: [Float]?
        if robustness != nil, let refNoise {
            z2 = BayerMerge.outlierZ2(warped: warped, ref: ref, width: width, height: height,
                                      channelOfPosition: channelOfPosition, refNoise: refNoise, noise: noise)
        }
        accumulate(warped: warped, z2: z2, field: field, noise: noise,
                   robustness: robustness.map { max($0, BayerMerge.minRobustness) })
        framesMerged += 1
    }

    private func accumulate(warped: [Float], z2: [Float]?, field: AlignmentField?, noise: MergeNoise, robustness: Float?) {
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let value = warped[i]
                if value < BayerMerge.invalidThreshold || value >= noise.satThreshold { continue }
                var a: Float = 1
                if let field { a = field.sample(x: x >> 1, y: y >> 1).confidence }
                if let z2, let k = robustness {
                    a *= BayerMerge.pooledOutlierWeight(z2: z2, width: width, height: height, x: x, y: y, k: k)
                }
                if a <= 0 { continue }
                let w0 = sumW[i]
                let signal = w0 > 0 ? max(sumWX[i] / w0, 0) : max(value, 0)
                let c = channelOfPosition[(y & 1) * 2 + (x & 1)]
                let variance = noise.variance(signal: signal, channel: c)
                let w = a / variance
                sumWX[i] += w * value
                sumW[i] += w
                sumA2V[i] += a * a / variance
            }
        }
    }

    /// Merged mosaic. Sites without any valid sample take the reference value and variance.
    func finalize(pattern: String) -> MergedCFA {
        var samples = [Float](repeating: 0, count: sumW.count)
        var variance = samples
        var neffSum: Double = 0
        var effN: [Float]? = BayerDebug.dumpEffN != nil ? [Float](repeating: 0, count: samples.count) : nil
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let c = channelOfPosition[(y & 1) * 2 + (x & 1)]
                let refVar = refNoise?.variance(signal: ref.isEmpty ? 0 : ref[i], channel: c) ?? 1
                if sumW[i] > 0 {
                    samples[i] = sumWX[i] / sumW[i]
                    variance[i] = max(sumA2V[i] / (sumW[i] * sumW[i]), 1e-14)
                } else {
                    samples[i] = ref.isEmpty ? 0 : ref[i]
                    variance[i] = refVar
                }
                neffSum += Double(refVar / variance[i])
                effN?[i] = refVar / variance[i]
            }
        }
        return MergedCFA(width: width, height: height, pattern: pattern, samples: samples, variance: variance,
                         meanEffectiveN: Float(neffSum / Double(max(1, samples.count))), framesMerged: framesMerged,
                         effectiveN: effN)
    }
}
