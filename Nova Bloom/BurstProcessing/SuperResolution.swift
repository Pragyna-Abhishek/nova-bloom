//
//  SuperResolution.swift
//  Nova Bloom
//
//  Experimental handheld multi-frame super-resolution / joint demosaic (Wronski et al. 2019),
//  behind `ProcessingSettings.superResolution`. Instead of merging every frame on the Bayer lattice
//  (which only averages same-colour sites and low-passes sub-pixel shifts), the raw samples of every
//  frame are splatted through their alignment into a full-resolution *RGB* accumulator with
//  anisotropic Gaussian kernel regression. Hand shake gives each frame a different sub-pixel phase,
//  so together the frames sample every colour at (nearly) every output pixel and no demosaic
//  interpolation is needed where enough frames agree.
//
//  Simplifications of the paper
//  - Kernel covariance comes from the structure tensor of the *reference* only, on its 2x2 binned
//    half-resolution luma (gradient noise removed), switched between "detail" (narrow across edges,
//    stretched along them) and "flat" (wide) by the edge SNR. No separate denoise term.
//  - Robustness compares 3x3-blurred half-resolution colour bins of the aligned frame and the
//    reference in units of their noise, plus an allowance proportional to the reference gradient
//    (alignment error) - same smooth outlier weight and k (`motionRobustness`) as the Bayer merge.
//  - Where fewer than a few frames' worth of kernel support reached a pixel (motion, clipping, hot
//    pixels, frame borders) the result falls back to the MHC demosaic of the normal merge: the
//    renderer mixes the two by the per-colour trust computed in the finalize step.
//  - Sample weights are inverse-variance relative to the reference level (v0 / v_sample), with the
//    signal taken from the blurred reference so weights do not bias towards low noisy samples.
//
//  Outputs (`SuperResResult`): per colour plane (R, G, B) value, trust 0...1 and variance, in the
//  merged mosaic's units (black-subtracted, normalised, exposure-normalised, vignette gain applied
//  the same way as `VignetteRadial.apply`). The renderer takes them in place of the MHC demosaic
//  (`FullResRenderer.renderAsync(superRes:)`).
//
//  Layout: `SuperResCPU` is the pure-Swift reference (tests, any size); `MetalSuperResolver` runs
//  the kernels of Metal/SuperResKernels.metal frame by frame (streaming, one decoded frame resident).
//  GPU memory at 12 MP: 3 x 146 MB accumulators + decoded frame 48 MB + 4 half-res float4 buffers
//  (~190 MB) + 25 MB CFA upload.
//

import Foundation
import Metal
import simd

// MARK: - Shared parameter types

/// Tunables of the kernel shape, robustness and trust ramp (units: full-resolution pixels unless noted).
struct SRConfig {
    var sigmaDetail: Float = 0.45
    var sigmaFlat: Float = 0.8
    var stretch: Float = 1.5
    var shrink: Float = 0.5
    var edgeLo: Float = 1.0
    var edgeHi: Float = 3.0
    /// Misalignment allowance of the robustness test: fraction of the half-res reference gradient.
    var tolerance: Float = 0.35
    /// Trust ramp on kernel support (single reference frame is about 1, N aligned frames about N).
    var betaLo: Float = 1.5
    var betaHi: Float = 4.0
    var radius: Int = 3
    var maxDist2: Float = 12
    /// Kernel area factor (sigma^2 ratio) of R and B relative to G: they are sampled at half the density,
    /// and the renderer low-passes chroma anyway.
    var chromaScale2: Float = 2

    static let standard = SRConfig.tuned()

    /// Defaults, overridable from the environment for tuning on the Mac (`NOVA_SR_SIGMADETAIL=0.5`,
    /// keys are the property names upper-cased). Never set in the app.
    private static func tuned() -> SRConfig {
        var c = SRConfig()
        let env = ProcessInfo.processInfo.environment
        func f(_ key: String, _ v: inout Float) { if let s = env["NOVA_SR_" + key], let x = Float(s) { v = x } }
        f("SIGMADETAIL", &c.sigmaDetail); f("SIGMAFLAT", &c.sigmaFlat); f("STRETCH", &c.stretch); f("SHRINK", &c.shrink)
        f("EDGELO", &c.edgeLo); f("EDGEHI", &c.edgeHi); f("TOLERANCE", &c.tolerance)
        f("BETALO", &c.betaLo); f("BETAHI", &c.betaHi); f("MAXDIST2", &c.maxDist2); f("CHROMASCALE2", &c.chromaScale2)
        if let s = env["NOVA_SR_RADIUS"], let x = Int(s) { c.radius = x }
        return c
    }
}

/// Radial vignette gain evaluated exactly like the kernels (Float Horner form).
struct SRVignette {
    var enabled: UInt32 = 0
    var k0: Float = 0, k1: Float = 0, k2: Float = 0, k3: Float = 0, k4: Float = 0
    var cx: Float = 0, cy: Float = 0, invM2: Float = 1, strength: Float = 1

    static let none = SRVignette()

    init() {}
    init(_ v: VignetteRadial?, width: Int, height: Int) {
        guard let v, v.k.count >= 5 else { return }
        enabled = 1
        k0 = Float(v.k[0]); k1 = Float(v.k[1]); k2 = Float(v.k[2]); k3 = Float(v.k[3]); k4 = Float(v.k[4])
        let w = Double(width), h = Double(height)
        let cxp = v.cx * w, cyp = v.cy * h
        let m = max(hypot(cxp, cyp), hypot(w - cxp, cyp), hypot(cxp, h - cyp), hypot(w - cxp, h - cyp))
        cx = Float(cxp); cy = Float(cyp)
        invM2 = Float(1 / (m * m))
        strength = Float(v.strength)
    }

    func gain(x: Float, y: Float) -> Float {
        if enabled == 0 { return 1 }
        let dx = x - cx, dy = y - cy
        let r2 = (dx * dx + dy * dy) * invM2
        let g = 1 + r2 * (k0 + r2 * (k1 + r2 * (k2 + r2 * (k3 + r2 * k4))))
        return strength == 1 ? g : powf(max(g, 1e-3), strength)
    }
}

/// Noise of one frame (mirrors `MergeNoise`; read noise per colour with the two greens averaged).
struct SRNoise {
    var shotS: Float
    var readR: Float, readG: Float, readB: Float
    var gain: Float

    init(shotS: Float, readR: Float, readG: Float, readB: Float, gain: Float) {
        self.shotS = shotS; self.readR = readR; self.readG = readG; self.readB = readB; self.gain = gain
    }

    init(_ n: MergeNoise) {
        let rv = n.readVar.count >= 4 ? n.readVar : [0, 0, 0, 0]
        self.init(shotS: n.shotS, readR: rv[0], readG: 0.5 * (rv[1] + rv[2]), readB: rv[3], gain: n.gain)
    }

    /// Mirrors `srVar` in the kernel.
    func variance(effGain: Float, signal: Float, channel: Int) -> Float {
        let rv = channel == 0 ? readR : (channel == 1 ? readG : readB)
        return max(effGain * shotS * max(signal, 0) + effGain * effGain * rv, 1e-12)
    }
}

/// CPU form of a result: three planes (R, G, B) back to back for each of value, trust, variance.
struct SRPlanes {
    var width: Int
    var height: Int
    var value: [Float]
    var trust: [Float]
    var variance: [Float]
    /// Pedestal correction per colour (see `SuperResResult.matchPedestal`), subtracted from `value`.
    var bias = SIMD3<Float>(repeating: 0)
}

/// Super-resolution output handed to the renderer: GPU buffers (Metal path) or CPU planes.
final class SuperResResult {
    let width: Int
    let height: Int
    let frames: Int
    private(set) var cpu: SRPlanes?
    let gpu: (value: MTLBuffer, trust: MTLBuffer, variance: MTLBuffer)?

    init(planes: SRPlanes, frames: Int) {
        width = planes.width; height = planes.height; self.frames = frames
        cpu = planes; gpu = nil
    }

    init(width: Int, height: Int, frames: Int, value: MTLBuffer, trust: MTLBuffer, variance: MTLBuffer) {
        self.width = width; self.height = height; self.frames = frames
        cpu = nil; gpu = (value, trust, variance)
    }

    /// Per-colour (R, G, B) offset of the SR values relative to the Bayer merge, see `matchPedestal`.
    private(set) var bias = SIMD3<Float>(repeating: 0)

    /// The render plan's black offsets are estimated on the merged mosaic. The two estimators differ by
    /// a tiny constant per colour (hot-pixel treatment, outlier handling; ~0.1 raw code, which is up to
    /// several percent of a very dark scene), so the mean difference at the sites of each colour (not
    /// near clipping) is measured here and removed in `blend`.
    func matchPedestal(to merged: MergedCFA) {
        guard merged.width == width, merged.height == height, merged.samples.count == width * height else { return }
        let n = width * height
        let colourOfPos = srColourOfPosition(pattern: merged.pattern)
        var sum = [Double](repeating: 0, count: 3), count = [Double](repeating: 0, count: 3)
        func accumulate(_ values: UnsafePointer<Float>) {
            var i = 0
            while i < n {
                let m = merged.samples[i]
                if m < 0.5 {
                    let c = colourOfPos[((i / width) & 1) * 2 + (i & 1)]
                    sum[c] += Double(values[c * n + i] - m)
                    count[c] += 1
                }
                i += 5
            }
        }
        if let gpu { accumulate(UnsafePointer(gpu.value.contents().bindMemory(to: Float.self, capacity: n * 3))) }
        else if let cpu { cpu.value.withUnsafeBufferPointer { accumulate($0.baseAddress!) } }
        bias = SIMD3((0..<3).map { count[$0] > 0 ? Float(sum[$0] / count[$0]) : 0 })
        cpu?.bias = bias
    }

    /// CPU planes (copies out of the GPU buffers on first use).
    func planes() -> SRPlanes {
        if let cpu { return cpu }
        let n = width * height * 3
        func copy(_ b: MTLBuffer) -> [Float] {
            Array(UnsafeBufferPointer(start: b.contents().bindMemory(to: Float.self, capacity: n), count: n))
        }
        let p = SRPlanes(width: width, height: height, value: copy(gpu!.value), trust: copy(gpu!.trust),
                         variance: copy(gpu!.variance), bias: bias)
        cpu = p
        return p
    }
}

private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
}

/// Colour code (0 R, 1 G, 2 B) at each 2x2 position (y * 2 + x) of the pattern.
func srColourOfPosition(pattern: String) -> [Int] {
    let channels = CFALayout.channelOfPosition(pattern: pattern) ?? [0, 1, 2, 3]
    return channels.map { $0 == 0 ? 0 : ($0 == 3 ? 2 : 1) }
}

/// White-balance gains (R, G, B) from the DNG AsShotNeutral, normalised to green.
func srWhiteBalance(_ info: BayerFrameInfo) -> SIMD3<Float> {
    let n = info.asShotNeutral
    guard n.count == 3, n.allSatisfy({ $0 > 0.01 }) else { return SIMD3(1, 1, 1) }
    return SIMD3(Float(n[1] / n[0]), 1, Float(n[1] / n[2]))
}

// MARK: - CPU reference

enum SuperResCPU {
    static let invalid: Float = -1e9
    static let invalidThreshold: Float = -1e8

    /// Mirrors `srDecode`: black level, exposure gain, vignette gain; hot pixels (buffer coordinates)
    /// and clipped samples become `invalid`.
    static func decode(cfa: UnsafeBufferPointer<UInt16>, info: BayerFrameInfo, params: BayerDecodeParams,
                       noise: MergeNoise, hotPixels: HotPixelMask?, vignette: SRVignette) -> [Float] {
        let w = info.activeWidth, h = info.activeHeight
        var out = [Float](repeating: invalid, count: w * h)
        guard let channelOfPos = CFALayout.channelOfPosition(pattern: info.pattern),
              cfa.count >= info.bufferWidth * info.bufferHeight else { return out }
        let sat = noise.satThreshold
        for y in 0..<h {
            for x in 0..<w {
                let c = channelOfPos[(y & 1) * 2 + (x & 1)]
                let idx = (info.cropY + y) * info.bufferWidth + info.cropX + x
                if let hot = hotPixels, hot.contains(idx) { continue }
                let v = (Float(cfa[idx]) - params.black[c]) * params.invRange[c] * params.gain
                if v >= sat { continue }
                out[y * w + x] = v * vignette.gain(x: Float(x) + 0.5, y: Float(y) + 0.5)
            }
        }
        return out
    }

    /// Mirrors `srBin`.
    static func bin(frame: [Float], width: Int, height: Int, colourOfPos: [Int]) -> [SIMD4<Float>] {
        let hw = width / 2, hh = height / 2
        var out = [SIMD4<Float>](repeating: .zero, count: hw * hh)
        out.withUnsafeMutableBufferPointer { o in
            frame.withUnsafeBufferPointer { f in
                DispatchQueue.concurrentPerform(iterations: hh) { j in
                    for i in 0..<hw {
                        var sum: [Float] = [0, 0, 0], n: [Float] = [0, 0, 0]
                        var valid = true
                        for dy in 0..<2 {
                            for dx in 0..<2 {
                                let v = f[(j * 2 + dy) * width + i * 2 + dx]
                                if v < invalidThreshold { valid = false; continue }
                                let c = colourOfPos[dy * 2 + dx]
                                sum[c] += v; n[c] += 1
                            }
                        }
                        if valid { o[j * hw + i] = SIMD4(sum[0] / n[0], sum[1] / n[1], sum[2] / n[2], 1) }
                    }
                }
            }
        }
        return out
    }

    /// Mirrors `srBlur`. `vignette` is used in reference mode (w = vignette gain at the block centre).
    static func blur(bins: [SIMD4<Float>], hw: Int, hh: Int, reference: Bool, vignette: SRVignette) -> [SIMD4<Float>] {
        var out = [SIMD4<Float>](repeating: .zero, count: hw * hh)
        out.withUnsafeMutableBufferPointer { o in
            bins.withUnsafeBufferPointer { b in
                DispatchQueue.concurrentPerform(iterations: hh) { j in
                    for i in 0..<hw {
                        var sum = SIMD3<Float>.zero
                        var n: Float = 0
                        for dy in -1...1 {
                            for dx in -1...1 {
                                let x = i + dx, y = j + dy
                                if x < 0 || y < 0 || x >= hw || y >= hh { continue }
                                let v = b[y * hw + x]
                                if v.w < 0.5 { continue }
                                sum += SIMD3(v.x, v.y, v.z)
                                n += 1
                            }
                        }
                        let mean = n > 0 ? sum / n : SIMD3<Float>.zero
                        let w = reference ? vignette.gain(x: Float(i) * 2 + 1, y: Float(j) * 2 + 1) : n / 9
                        o[j * hw + i] = SIMD4(mean, w)
                    }
                }
            }
        }
        return out
    }

    /// Mirrors `srTensor`: inverse covariance (a, b, c) and kernel area per half-res block.
    static func tensor(bins: [SIMD4<Float>], sig: [SIMD4<Float>], hw: Int, hh: Int, wb: SIMD3<Float>,
                       noise: SRNoise, config: SRConfig) -> [SIMD4<Float>] {
        func luma(_ x: Int, _ y: Int) -> Float {
            let b = bins[min(max(y, 0), hh - 1) * hw + min(max(x, 0), hw - 1)]
            return b.w < 0.5 ? 0 : 0.25 * wb.x * b.x + 0.5 * wb.y * b.y + 0.25 * wb.z * b.z
        }
        var out = [SIMD4<Float>](repeating: .zero, count: hw * hh)
        out.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: hh) { cy in
                for cx in 0..<hw {
                    var ixx: Float = 0, ixy: Float = 0, iyy: Float = 0
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let x = cx + dx, y = cy + dy
                            let gx = (luma(x + 1, y - 1) + 2 * luma(x + 1, y) + luma(x + 1, y + 1)
                                      - luma(x - 1, y - 1) - 2 * luma(x - 1, y) - luma(x - 1, y + 1)) * 0.125
                            let gy = (luma(x - 1, y + 1) + 2 * luma(x, y + 1) + luma(x + 1, y + 1)
                                      - luma(x - 1, y - 1) - 2 * luma(x, y - 1) - luma(x + 1, y - 1)) * 0.125
                            ixx += gx * gx; ixy += gx * gy; iyy += gy * gy
                        }
                    }
                    ixx /= 9; ixy /= 9; iyy /= 9
                    let s = sig[cy * hw + cx]
                    let g = s.w
                    let vy = 0.0625 * wb.x * wb.x * noise.variance(effGain: g, signal: s.x, channel: 0)
                        + 0.125 * wb.y * wb.y * noise.variance(effGain: g, signal: s.y, channel: 1)
                        + 0.0625 * wb.z * wb.z * noise.variance(effGain: g, signal: s.z, channel: 2)
                    let vg = 0.1875 * vy
                    ixx -= vg; iyy -= vg

                    let tr = ixx + iyy
                    let disc = (0.25 * (ixx - iyy) * (ixx - iyy) + ixy * ixy).squareRoot()
                    let l1 = max(0.5 * tr + disc, 0)
                    let l2 = max(0.5 * tr - disc, 0)
                    let edge = smoothstep(config.edgeLo, config.edgeHi, (l1 / max(vg, 1e-20)).squareRoot())
                    let an: Float = l1 > 0 ? (max(l1 - l2, 0) / (l1 + l2 + 1e-30)).squareRoot() : 0

                    var e1 = SIMD2<Float>(ixy, l1 - ixx)
                    if simd_dot(e1, e1) < 1e-30 { e1 = ixx >= iyy ? SIMD2(1, 0) : SIMD2(0, 1) }
                    e1 = simd_normalize(e1)
                    let sp = config.sigmaFlat + (config.sigmaDetail / (1 + config.shrink * an) - config.sigmaFlat) * edge
                    let sq = config.sigmaFlat + (config.sigmaDetail * (1 + config.stretch * an) - config.sigmaFlat) * edge
                    let ip = 1 / (sp * sp), iq = 1 / (sq * sq)
                    o[cy * hw + cx] = SIMD4(e1.x * e1.x * ip + e1.y * e1.y * iq,
                                            e1.x * e1.y * (ip - iq),
                                            e1.y * e1.y * ip + e1.x * e1.x * iq,
                                            6.2831853 * sp * sq)
                }
            }
        }
        return out
    }

    /// Mirrors `srRobust`: weight 0...1 per half-res block.
    static func robustness(refSig: [SIMD4<Float>], moving: [SIMD4<Float>], hw: Int, hh: Int,
                           field: AlignmentField?, noise: SRNoise, k: Float, tolerance: Float) -> [Float] {
        var out = [Float](repeating: 0, count: hw * hh)
        out.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: hh) { j in
                for i in 0..<hw {
                    let vec = field?.sample(x: i, y: j).vector ?? .zero
                    let u = Float(i) + vec.x, v = Float(j) + vec.y
                    let fu = u.rounded(.down), fv = v.rounded(.down)
                    let fx = u - fu, fy = v - fv
                    var m = SIMD3<Float>.zero
                    var cov: Float = 0
                    for dj in 0...1 {
                        for di in 0...1 {
                            let wt = (di == 0 ? 1 - fx : fx) * (dj == 0 ? 1 - fy : fy)
                            let tx = Int(fu) + di, ty = Int(fv) + dj
                            if wt <= 1e-6 || tx < 0 || ty < 0 || tx >= hw || ty >= hh { continue }
                            let b = moving[ty * hw + tx]
                            if b.w < 0.5 { continue }
                            m += wt * SIMD3(b.x, b.y, b.z)
                            cov += wt
                        }
                    }
                    if cov < 0.5 { continue }
                    m /= cov
                    let r = refSig[j * hw + i]
                    let xl = max(i - 1, 0), xr = min(i + 1, hw - 1), yu = max(j - 1, 0), yd = min(j + 1, hh - 1)
                    let gx = (refSig[j * hw + xr] - refSig[j * hw + xl]) * 0.5
                    let gy = (refSig[yd * hw + i] - refSig[yu * hw + i]) * 0.5
                    let rc = [r.x, r.y, r.z], mc = [m.x, m.y, m.z]
                    let gm = [(gx.x * gx.x + gy.x * gy.x).squareRoot(), (gx.y * gx.y + gy.y * gy.y).squareRoot(),
                              (gx.z * gx.z + gy.z * gy.z).squareRoot()]
                    var t2: Float = 0
                    for c in 0..<3 {
                        let vref = noise.variance(effGain: r.w, signal: rc[c], channel: c)
                        let vmov = noise.variance(effGain: noise.gain * r.w, signal: rc[c], channel: c)
                        let variance = (vref + vmov) * (c == 1 ? 0.5 : 1) * (1.0 / 9.0)
                        let tol = tolerance * gm[c]
                        let d = mc[c] - rc[c]
                        t2 += d * d / (variance + tol * tol)
                    }
                    o[j * hw + i] = BayerMerge.outlierWeight(rmsZ: (t2 / 3).squareRoot(), k: k)
                }
            }
        }
        return out
    }
}

// MARK: - CPU streaming resolver

/// Pure-Swift resolver over decoded mosaics (`SuperResCPU.decode`). Mirrors `MetalSuperResolver`
/// pass by pass; fine for test-sized images, far too slow for 12 MP.
final class CPUSuperResolver {
    let width: Int, height: Int
    let config: SRConfig
    private let hw: Int, hh: Int
    private let colourOfPos: [Int]
    private let wb: SIMD3<Float>
    private let vignette: SRVignette
    private var num: [Float], den: [Float], wv: [Float]
    private var refSig: [SIMD4<Float>] = []
    private var tensor: [SIMD4<Float>] = []
    private(set) var frames = 0

    init(width: Int, height: Int, pattern: String, whiteBalance: SIMD3<Float> = SIMD3(1, 1, 1),
         vignette: SRVignette = .none, config: SRConfig = .standard) {
        precondition(width % 2 == 0 && height % 2 == 0)
        self.width = width; self.height = height
        hw = width / 2; hh = height / 2
        colourOfPos = srColourOfPosition(pattern: pattern)
        wb = whiteBalance
        self.vignette = vignette
        self.config = config
        num = [Float](repeating: 0, count: width * height * 3)
        den = num; wv = num
    }

    /// Reference frame: identity alignment, exposure gain 1. Must be the first call.
    func setReference(frame: [Float], noise: MergeNoise) {
        precondition(frames == 0 && frame.count == width * height)
        let n = SRNoise(noise)
        let bins = SuperResCPU.bin(frame: frame, width: width, height: height, colourOfPos: colourOfPos)
        refSig = SuperResCPU.blur(bins: bins, hw: hw, hh: hh, reference: true, vignette: vignette)
        tensor = SuperResCPU.tensor(bins: bins, sig: refSig, hw: hw, hh: hh, wb: wb, noise: n, config: config)
        splat(frame: frame, field: nil, rob: nil, noise: n)
        frames = 1
    }

    /// `frame` is decoded onto the reference exposure scale; `robustness` is k (nil disables the test).
    func add(frame: [Float], noise: MergeNoise, field: AlignmentField? = nil, robustness: Float? = nil) {
        precondition(frames > 0 && frame.count == width * height, "setReference first")
        let n = SRNoise(noise)
        var rob: [Float]?
        if let k = robustness {
            let bins = SuperResCPU.bin(frame: frame, width: width, height: height, colourOfPos: colourOfPos)
            let blurred = SuperResCPU.blur(bins: bins, hw: hw, hh: hh, reference: false, vignette: vignette)
            rob = SuperResCPU.robustness(refSig: refSig, moving: blurred, hw: hw, hh: hh, field: field, noise: n,
                                         k: max(k, BayerMerge.minRobustness), tolerance: config.tolerance)
        }
        splat(frame: frame, field: field, rob: rob, noise: n)
        frames += 1
    }

    /// Mirrors `srSplat`.
    private func splat(frame: [Float], field: AlignmentField?, rob: [Float]?, noise: SRNoise) {
        let w = width, h = height, n = w * h, radius = config.radius
        num.withUnsafeMutableBufferPointer { numP in den.withUnsafeMutableBufferPointer { denP in
        wv.withUnsafeMutableBufferPointer { wvP in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let hi = (y >> 1) * hw + (x >> 1)
                    var a: Float = 1
                    var vec = SIMD2<Float>.zero
                    if let field {
                        let s = field.sample(x: x >> 1, y: y >> 1)
                        vec = s.vector; a = s.confidence
                    }
                    if let rob { a *= rob[hi] }
                    if a <= 1e-4 { continue }
                    let T = tensor[hi], s = refSig[hi]
                    let sg = [s.x, s.y, s.z]
                    let g = s.w
                    let qx = Float(x) + 2 * vec.x, qy = Float(y) + 2 * vec.y
                    let ix = Int(qx.rounded(.toNearestOrEven)), iy = Int(qy.rounded(.toNearestOrEven))
                    var sn: [Float] = [0, 0, 0], sd: [Float] = [0, 0, 0], sv: [Float] = [0, 0, 0]
                    for sy in (iy - radius)...(iy + radius) {
                        if sy < 0 || sy >= h { continue }
                        for sx in (ix - radius)...(ix + radius) {
                            if sx < 0 || sx >= w { continue }
                            let v = frame[sy * w + sx]
                            if v < SuperResCPU.invalidThreshold { continue }
                            let dx = Float(sx) - qx, dy = Float(sy) - qy
                            let c = colourOfPos[(sy & 1) * 2 + (sx & 1)]
                            let d2 = (T.x * dx * dx + 2 * T.y * dx * dy + T.z * dy * dy) / (c == 1 ? 1 : config.chromaScale2)
                            if d2 > config.maxDist2 { continue }
                            let v0 = noise.variance(effGain: g, signal: sg[c], channel: c)
                            let vs = noise.variance(effGain: noise.gain * g, signal: sg[c], channel: c)
                            let wt = expf(-0.5 * d2) * a * (v0 / vs)
                            sn[c] += wt * v; sd[c] += wt; sv[c] += wt * wt * vs
                        }
                    }
                    let i = y * w + x
                    for c in 0..<3 where sd[c] > 0 {
                        numP[c * n + i] += sn[c]; denP[c * n + i] += sd[c]; wvP[c * n + i] += sv[c]
                    }
                }
            }
        } } }
    }

    /// Mirrors `srFinalize`.
    func finalize() -> SRPlanes {
        let n = width * height
        var value = num, trust = den, variance = wv
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let area = tensor[(y >> 1) * hw + (x >> 1)].w
                for c in 0..<3 {
                    let d = den[c * n + i]
                    let density: Float = c == 1 ? 0.5 : 0.25 * config.chromaScale2
                    if d > 1e-9 {
                        value[c * n + i] = num[c * n + i] / d
                        variance[c * n + i] = max(wv[c * n + i] / (d * d), 1e-14)
                        trust[c * n + i] = smoothstep(config.betaLo, config.betaHi, d / (area * density))
                    } else {
                        value[c * n + i] = 0; variance[c * n + i] = 1; trust[c * n + i] = 0
                    }
                }
            }
        }
        return SRPlanes(width: width, height: height, value: value, trust: trust, variance: variance)
    }
}

// MARK: - Renderer hook (CPU)

enum SuperResolution {
    /// Mirrors `srBlend` on the CPU: mixes the SR colours into an MHC-demosaiced image (already
    /// offset-corrected and gain-scaled, alpha = luma noise sigma) by the per-colour trust.
    static func blend(_ image: inout RGBAImage, with planes: SRPlanes, plan: RenderPlan) {
        let w = plan.width, h = plan.height, n = w * h
        guard image.width == w, image.height == h, planes.width == w, planes.height == h else { return }
        let off = SIMD3(plan.offsets[0], plan.offsets[1], plan.offsets[3]) + planes.bias
        let gain = SIMD3(plan.gains[0], plan.gains[1], plan.gains[3])
        image.data.withUnsafeMutableBufferPointer { o in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = y * w + x, p = i * 4
                    let sr = (SIMD3(planes.value[i], planes.value[n + i], planes.value[2 * n + i]) - off) * gain
                    let t = SIMD3(planes.trust[i], planes.trust[n + i], planes.trust[2 * n + i])
                    let m = SIMD3(o[p], o[p + 1], o[p + 2])
                    let rgb = m + (sr - m) * t
                    let vy = 0.0625 * gain.x * gain.x * planes.variance[i]
                        + 0.25 * gain.y * gain.y * planes.variance[n + i]
                        + 0.0625 * gain.z * gain.z * planes.variance[2 * n + i]
                    let sigma = o[p + 3] + (max(vy, 0).squareRoot() - o[p + 3]) * ((t.x + t.y + t.z) / 3)
                    o[p] = rgb.x; o[p + 1] = rgb.y; o[p + 2] = rgb.z; o[p + 3] = sigma
                }
            }
        }
    }

    /// Mirrors `srBlend` on the GPU: returns a new rgba16Float texture, `mhc` can be released afterwards.
    static func blend(_ result: SuperResResult, mhc: MTLTexture, plan: RenderPlan, context ctx: MetalContext) async throws -> MTLTexture {
        guard let gpu = result.gpu, result.width == plan.width, result.height == plan.height,
              let out = ctx.makeTexture(width: plan.width, height: plan.height, format: .rgba16Float),
              let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw NSError(domain: "SuperResolution", code: -3, userInfo: [NSLocalizedDescriptionKey: "Cannot blend super-resolution result"])
        }
        var offsets = plan.offsets
        offsets.x += result.bias.x; offsets.y += result.bias.y; offsets.w += result.bias.z
        var params = SRBlendParams(offsets: offsets, gains: plan.gains,
                                   width: Int32(plan.width), height: Int32(plan.height), pad0: 0, pad1: 0)
        let pipe = try ctx.pipeline(named: "srBlend")
        enc.setComputePipelineState(pipe)
        enc.setTexture(mhc, index: 0)
        enc.setTexture(out, index: 1)
        enc.setBuffer(gpu.value, offset: 0, index: 0)
        enc.setBuffer(gpu.trust, offset: 0, index: 1)
        enc.setBuffer(gpu.variance, offset: 0, index: 2)
        enc.setBytes(&params, length: MemoryLayout<SRBlendParams>.stride, index: 3)
        let tw = pipe.threadExecutionWidth
        enc.dispatchThreads(MTLSize(width: plan.width, height: plan.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: max(1, min(8, pipe.maxTotalThreadsPerThreadgroup / tw)), depth: 1))
        enc.endEncoding()
        try await ctx.run(cb)
        return out
    }
}

// MARK: - Metal

/// Layouts match the structs in SuperResKernels.metal (4-byte scalars only, SIMD4 first in blend).
private struct SRField { var hasField: UInt32 = 0, tileSize: UInt32 = 1, tilesX: UInt32 = 1, tilesY: UInt32 = 1 }

private struct SRDecodeParams {
    var bufferWidth: UInt32, bufferHeight: UInt32, cropX: UInt32, cropY: UInt32, width: UInt32, height: UInt32
    var black0: Float, black1: Float, black2: Float, black3: Float
    var invRange0: Float, invRange1: Float, invRange2: Float, invRange3: Float
    var gain: Float
    var hasHotMask: UInt32
    var satThreshold: Float
    var pad: UInt32 = 0
    var vig: SRVignette
}

private struct SRBinParams { var width: UInt32, height: UInt32, ch0: UInt32, ch1: UInt32, ch2: UInt32, ch3: UInt32 }

private struct SRBlurParams { var hw: UInt32, hh: UInt32, mode: UInt32, pad: UInt32 = 0, vig: SRVignette }

private struct SRTensorParams {
    var hw: UInt32, hh: UInt32
    var wbR: Float, wbG: Float, wbB: Float
    var noise: SRNoise
    var edgeLo: Float, edgeHi: Float, sigmaDetail: Float, sigmaFlat: Float, stretch: Float, shrink: Float
}

private struct SRRobustParams {
    var hw: UInt32, hh: UInt32
    var field: SRField
    var noise: SRNoise
    var k: Float, tolerance: Float
    var pad0: UInt32 = 0, pad1: UInt32 = 0
}

private struct SRSplatParams {
    var width: UInt32, height: UInt32
    var field: SRField
    var hasRob: UInt32
    var ch0: UInt32, ch1: UInt32, ch2: UInt32, ch3: UInt32
    var noise: SRNoise
    var radius: Int32
    var maxDist2: Float
    var chromaScale2: Float
    var pad0: UInt32 = 0
}

private struct SRFinalizeParams {
    var width: UInt32, height: UInt32, betaLo: Float, betaHi: Float, chromaScale2: Float
    var pad0: UInt32 = 0, pad1: UInt32 = 0, pad2: UInt32 = 0
}

private struct SRBlendParams {
    var offsets: SIMD4<Float>
    var gains: SIMD4<Float>
    var width: Int32, height: Int32
    var pad0: Float, pad1: Float
}

enum SuperResError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        if case .invalid(let m) = self { return "Super-resolution: \(m)" }
        return nil
    }
}

/// Streaming GPU resolver. Usage: `setReference` first (decoded at gain 1, its structure tensor and
/// blurred colour bins stay resident), then `add` per frame, then `finalize`.
final class MetalSuperResolver {
    private let ctx: MetalContext
    private let calibration: NoiseCalibration?
    private let config: SRConfig
    private let vignette: VignetteRadial?
    private let extraHot: [Int]

    private var width = 0, height = 0, hw = 0, hh = 0, bufferWidth = 0, bufferHeight = 0
    private var pattern = ""
    private var positions: [Int] = []
    private var colours: [UInt32] = [0, 1, 1, 2]
    private var vig = SRVignette.none
    private var wb = SIMD3<Float>(1, 1, 1)
    private var hasHot = false
    private var hotBuffer: MTLBuffer?
    private var frameBuffer: MTLBuffer?
    private var binBuffer: MTLBuffer?, blurBuffer: MTLBuffer?, robBuffer: MTLBuffer?
    private var sigBuffer: MTLBuffer?, tensorBuffer: MTLBuffer?
    private var numBuffer: MTLBuffer?, denBuffer: MTLBuffer?, wvBuffer: MTLBuffer?
    private var frames = 0

    /// `extraHotPixels`: buffer indices of defects beyond the calibration's list (a more sensitive
    /// per-burst detection: super-resolution shows a warm pixel as a coloured speck where the
    /// Bayer merge only turns it into a grey one).
    init(context: MetalContext, calibration: NoiseCalibration?, vignette: VignetteRadial?,
         extraHotPixels: [Int] = [], config: SRConfig = .standard) {
        ctx = context
        self.extraHot = extraHotPixels
        self.calibration = calibration
        self.vignette = vignette
        self.config = config
    }

    private func buffer(bytes: Int, zero: Bool = false) throws -> MTLBuffer {
        guard let b = ctx.device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw SuperResError.invalid("unable to allocate \(bytes / 1_048_576) MB GPU buffer")
        }
        if zero { memset(b.contents(), 0, bytes) }
        return b
    }

    private func allocate(for info: BayerFrameInfo) throws {
        width = info.activeWidth; height = info.activeHeight
        hw = width / 2; hh = height / 2
        bufferWidth = info.bufferWidth; bufferHeight = info.bufferHeight
        pattern = info.pattern
        positions = CFALayout.positionIndices(pattern: info.pattern) ?? [0, 1, 2, 3]
        colours = srColourOfPosition(pattern: info.pattern).map { UInt32($0) }
        vig = SRVignette(vignette, width: width, height: height)
        wb = srWhiteBalance(info)
        let full = width * height * MemoryLayout<Float>.stride
        let half = hw * hh * MemoryLayout<SIMD4<Float>>.stride
        frameBuffer = try buffer(bytes: full)
        binBuffer = try buffer(bytes: half)
        blurBuffer = try buffer(bytes: half)
        robBuffer = try buffer(bytes: hw * hh * 4)
        sigBuffer = try buffer(bytes: half)
        tensorBuffer = try buffer(bytes: half)
        numBuffer = try buffer(bytes: full * 3, zero: true)
        denBuffer = try buffer(bytes: full * 3, zero: true)
        wvBuffer = try buffer(bytes: full * 3, zero: true)
        var hot = extraHot
        if let cal = calibration, cal.width == bufferWidth, cal.height == bufferHeight { hot += cal.hotPixels }
        if !hot.isEmpty {
            let mask = HotPixelMask(indices: hot, width: bufferWidth, height: bufferHeight)
            hotBuffer = mask.bits.withUnsafeBytes {
                ctx.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
            hasHot = hotBuffer != nil
        }
        if hotBuffer == nil { hotBuffer = ctx.device.makeBuffer(length: 16, options: .storageModeShared) }
    }

    private func uploadCFA(_ cfa: Data, info: BayerFrameInfo) throws -> MTLBuffer {
        let byteCount = info.bufferWidth * info.bufferHeight * 2
        guard cfa.count >= byteCount, CFALayout.positionIndices(pattern: info.pattern) != nil else {
            throw SuperResError.invalid("size or pattern mismatch")
        }
        guard let b = cfa.withUnsafeBytes({
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: byteCount, options: .storageModeShared)
        }) else { throw SuperResError.invalid("unable to upload CFA") }
        return b
    }

    private func uploadField(_ field: AlignmentField?) -> (SRField, MTLBuffer?, MTLBuffer?) {
        guard let field, field.tilesX > 0, field.tilesY > 0, field.vectors.count >= field.tilesX * field.tilesY else {
            return (SRField(), nil, nil)
        }
        let n = field.tilesX * field.tilesY
        var conf = field.confidence
        if conf.count < n { conf = [Float](repeating: 1, count: n) }
        let v = field.vectors.withUnsafeBytes {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: n * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
        }
        let c = conf.withUnsafeBytes { ctx.device.makeBuffer(bytes: $0.baseAddress!, length: n * 4, options: .storageModeShared) }
        guard let v, let c else { return (SRField(), nil, nil) }
        return (SRField(hasField: 1, tileSize: UInt32(field.tileSize), tilesX: UInt32(field.tilesX), tilesY: UInt32(field.tilesY)), v, c)
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipe: MTLComputePipelineState, width w: Int, height h: Int) {
        let tw = 16
        let th = max(1, min(16, pipe.maxTotalThreadsPerThreadgroup / tw))
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    /// Encodes decode -> bin -> blur of `cfa` (frame buffer, bin buffer, `blurTarget`).
    private func encodePrepare(_ enc: MTLComputeCommandEncoder, cfa: MTLBuffer, info: BayerFrameInfo, gain: Double,
                               noise: MergeNoise, reference: Bool, blurTarget: MTLBuffer) throws {
        let dp = BayerDecodeParams.make(info: info, calibration: calibration, gain: gain)
        let black = dp.byPosition(dp.black, positions: positions)
        let inv = dp.byPosition(dp.invRange, positions: positions)
        var decode = SRDecodeParams(bufferWidth: UInt32(bufferWidth), bufferHeight: UInt32(bufferHeight),
                                    cropX: UInt32(info.cropX), cropY: UInt32(info.cropY),
                                    width: UInt32(width), height: UInt32(height),
                                    black0: black[0], black1: black[1], black2: black[2], black3: black[3],
                                    invRange0: inv[0], invRange1: inv[1], invRange2: inv[2], invRange3: inv[3],
                                    gain: dp.gain, hasHotMask: hasHot ? 1 : 0, satThreshold: noise.satThreshold, vig: vig)
        var pipe = try ctx.pipeline(named: "srDecode")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(cfa, offset: 0, index: 0)
        enc.setBuffer(hotBuffer, offset: 0, index: 1)
        enc.setBytes(&decode, length: MemoryLayout<SRDecodeParams>.stride, index: 2)
        enc.setBuffer(frameBuffer, offset: 0, index: 3)
        dispatch(enc, pipe, width: width, height: height)

        var bin = SRBinParams(width: UInt32(width), height: UInt32(height), ch0: colours[0], ch1: colours[1], ch2: colours[2], ch3: colours[3])
        pipe = try ctx.pipeline(named: "srBin")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(frameBuffer, offset: 0, index: 0)
        enc.setBytes(&bin, length: MemoryLayout<SRBinParams>.stride, index: 1)
        enc.setBuffer(binBuffer, offset: 0, index: 2)
        dispatch(enc, pipe, width: hw, height: hh)

        var blur = SRBlurParams(hw: UInt32(hw), hh: UInt32(hh), mode: reference ? 1 : 0, vig: vig)
        pipe = try ctx.pipeline(named: "srBlur")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(binBuffer, offset: 0, index: 0)
        enc.setBytes(&blur, length: MemoryLayout<SRBlurParams>.stride, index: 1)
        enc.setBuffer(blurTarget, offset: 0, index: 2)
        dispatch(enc, pipe, width: hw, height: hh)
    }

    private func encodeSplat(_ enc: MTLComputeCommandEncoder, noise: SRNoise, field: SRField,
                             vectors: MTLBuffer?, confidence: MTLBuffer?, hasRob: Bool) throws {
        var sp = SRSplatParams(width: UInt32(width), height: UInt32(height), field: field, hasRob: hasRob ? 1 : 0,
                               ch0: colours[0], ch1: colours[1], ch2: colours[2], ch3: colours[3],
                               noise: noise, radius: Int32(config.radius), maxDist2: config.maxDist2,
                               chromaScale2: config.chromaScale2)
        let pipe = try ctx.pipeline(named: "srSplat")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(frameBuffer, offset: 0, index: 0)
        enc.setBuffer(sigBuffer, offset: 0, index: 1)
        enc.setBuffer(tensorBuffer, offset: 0, index: 2)
        enc.setBuffer(robBuffer, offset: 0, index: 3)
        enc.setBuffer(vectors ?? hotBuffer, offset: 0, index: 4)
        enc.setBuffer(confidence ?? hotBuffer, offset: 0, index: 5)
        enc.setBuffer(numBuffer, offset: 0, index: 6)
        enc.setBuffer(denBuffer, offset: 0, index: 7)
        enc.setBuffer(wvBuffer, offset: 0, index: 8)
        enc.setBytes(&sp, length: MemoryLayout<SRSplatParams>.stride, index: 9)
        dispatch(enc, pipe, width: width, height: height)
    }

    func setReference(cfa: Data, info: BayerFrameInfo) async throws {
        let cfaBuffer = try uploadCFA(cfa, info: info)
        try allocate(for: info)
        guard let sigBuffer, let tensorBuffer, let binBuffer,
              let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw SuperResError.invalid("allocation failed")
        }
        let mergeNoise = MergeNoise.make(info: info, calibration: calibration, gain: 1)
        let noise = SRNoise(mergeNoise)
        try encodePrepare(enc, cfa: cfaBuffer, info: info, gain: 1, noise: mergeNoise, reference: true, blurTarget: sigBuffer)

        var tp = SRTensorParams(hw: UInt32(hw), hh: UInt32(hh), wbR: wb.x, wbG: wb.y, wbB: wb.z, noise: noise,
                                edgeLo: config.edgeLo, edgeHi: config.edgeHi,
                                sigmaDetail: config.sigmaDetail, sigmaFlat: config.sigmaFlat,
                                stretch: config.stretch, shrink: config.shrink)
        let pipe = try ctx.pipeline(named: "srTensor")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(binBuffer, offset: 0, index: 0)
        enc.setBuffer(sigBuffer, offset: 0, index: 1)
        enc.setBytes(&tp, length: MemoryLayout<SRTensorParams>.stride, index: 2)
        enc.setBuffer(tensorBuffer, offset: 0, index: 3)
        dispatch(enc, pipe, width: hw, height: hh)

        try encodeSplat(enc, noise: noise, field: SRField(), vectors: nil, confidence: nil, hasRob: false)
        enc.endEncoding()
        try await ctx.run(cb)
        frames = 1
    }

    func add(cfa: Data, info: BayerFrameInfo, gain: Double, field: AlignmentField?, robustness: Double?) async throws {
        guard frames > 0, info.activeWidth == width, info.activeHeight == height, info.pattern == pattern,
              info.bufferWidth == bufferWidth, info.bufferHeight == bufferHeight,
              let blurBuffer, let sigBuffer, let robBuffer else {
            throw SuperResError.invalid("frame geometry differs from the reference (or no reference set)")
        }
        let cfaBuffer = try uploadCFA(cfa, info: info)
        let mergeNoise = MergeNoise.make(info: info, calibration: calibration, gain: gain)
        let noise = SRNoise(mergeNoise)
        let (fieldParams, vectors, confidence) = uploadField(field)
        guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw SuperResError.invalid("unable to create command buffer")
        }
        try encodePrepare(enc, cfa: cfaBuffer, info: info, gain: gain, noise: mergeNoise, reference: false, blurTarget: blurBuffer)
        let useRob = robustness != nil
        if let robustness {
            var rp = SRRobustParams(hw: UInt32(hw), hh: UInt32(hh), field: fieldParams, noise: noise,
                                    k: max(Float(robustness), BayerMerge.minRobustness), tolerance: config.tolerance)
            let pipe = try ctx.pipeline(named: "srRobust")
            enc.setComputePipelineState(pipe)
            enc.setBuffer(sigBuffer, offset: 0, index: 0)
            enc.setBuffer(blurBuffer, offset: 0, index: 1)
            enc.setBuffer(vectors ?? hotBuffer, offset: 0, index: 2)
            enc.setBuffer(confidence ?? hotBuffer, offset: 0, index: 3)
            enc.setBytes(&rp, length: MemoryLayout<SRRobustParams>.stride, index: 4)
            enc.setBuffer(robBuffer, offset: 0, index: 5)
            dispatch(enc, pipe, width: hw, height: hh)
        }
        try encodeSplat(enc, noise: noise, field: fieldParams, vectors: vectors, confidence: confidence, hasRob: useRob)
        enc.endEncoding()
        try await ctx.run(cb)
        frames += 1
    }

    func finalize() async throws -> SuperResResult {
        guard frames > 0, let numBuffer, let denBuffer, let wvBuffer, let tensorBuffer,
              let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw SuperResError.invalid("no frames were added")
        }
        var fp = SRFinalizeParams(width: UInt32(width), height: UInt32(height), betaLo: config.betaLo, betaHi: config.betaHi,
                                 chromaScale2: config.chromaScale2)
        let pipe = try ctx.pipeline(named: "srFinalize")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(numBuffer, offset: 0, index: 0)
        enc.setBuffer(denBuffer, offset: 0, index: 1)
        enc.setBuffer(wvBuffer, offset: 0, index: 2)
        enc.setBuffer(tensorBuffer, offset: 0, index: 3)
        enc.setBytes(&fp, length: MemoryLayout<SRFinalizeParams>.stride, index: 4)
        dispatch(enc, pipe, width: width, height: height)
        enc.endEncoding()
        try await ctx.run(cb)
        frameBuffer = nil; binBuffer = nil; blurBuffer = nil; robBuffer = nil; sigBuffer = nil; self.tensorBuffer = nil
        self.numBuffer = nil; self.denBuffer = nil; self.wvBuffer = nil
        return SuperResResult(width: width, height: height, frames: frames, value: numBuffer, trust: denBuffer, variance: wvBuffer)
    }
}
