//
//  LearnedDenoiser.swift
//  Nova Bloom
//
//  Experimental learned denoiser behind `ProcessingSettings.mlDenoise`. A small noise-level-conditioned
//  CNN (about 50-100k parameters, trained by tools/denoiser/train.py on synthetic Poisson-Gaussian
//  noise) that runs on the demosaiced, white-balanced camera RGB of the renderer, where the classic
//  chroma/luma denoise runs, and predicts the noise residual.
//
//  Topology (all 3x3, zero padding, ReLU; keep in sync with tools/denoiser/common.py):
//    space-to-depth 2x of [R, G, B, sigma] / s_g           -> 16 ch at 1/2 resolution
//    l0 16->c0, l1 c0->c0 (skip a)  ->  l2 c0->c1 stride 2, l3 c1->c1 (skip b)
//      ->  l4 c1->c2 stride 2, l5 c2->c2  ->  l6 (up(l5) ++ b) -> c1  ->  l7 (up(l6) ++ a) -> c0
//      ->  l8 c0->12 -> depth-to-space = RGB residual
//  s_g is the median sigma (alpha) of the tile, so the net is scale equivariant:
//    rgb_out = rgb + s_g * net(...). Input colours are clamped to +-inClamp * s_g (the residual path
//    itself is not).
//
//  Weights: Resources/denoiser.bin (format in tools/denoiser/export.py). They are looked up in the
//  NOVA_DENOISER env var, the app bundle, then repo-relative to the nbproc executable. Without
//  weights or Metal the renderer silently keeps the classic denoiser (`LearnedDenoiser.make` is nil).
//
//  Pieces: `DenoiserWeights` (file format), `LearnedDenoiserCPU` (reference, used by the unit tests
//  and the Mac evaluation tool), `LearnedDenoiser` (Metal, 512 px tiles with a 48 px halo; kernels in
//  DenoiserKernels.metal). The GPU path mirrors the CPU reference.
//

import Foundation
import Metal
import os

// MARK: - Metrics

/// On-device cost of one `LearnedDenoiser.denoise` pass: latency, GPU time, throughput and memory.
/// Each pass emits os_signpost intervals ("LearnedDenoise", "DenoiseTiles") for Instruments, logs one
/// `denoiser-metrics` line (NSLog) and appends a JSON line to `Documents/denoiser_metrics.jsonl`.
struct DenoiserMetrics: Codable {
    var timestamp: Date
    var width: Int, height: Int
    var tiles: Int
    var wallSeconds: Double
    /// Sum of (gpuEndTime - gpuStartTime) over every command buffer of the pass.
    var gpuSeconds: Double
    /// CPU-side per-tile median-sigma selection for all tiles (done up front, in parallel: wall time of that phase).
    var cpuMedianSeconds: Double
    /// Tiles are encoded into a few command buffers that run back to back, so per-tile times cannot be
    /// measured: min / median / max are all the average (tile-phase wall / tiles) and tileGPUMedian is
    /// the summed tile-batch GPU time / tiles.
    var tileWallMin: Double, tileWallMedian: Double, tileWallMax: Double
    var tileGPUMedian: Double
    var megapixelsPerSecond: Double
    /// Process footprint (phys_footprint, MB) before / after / highest sampled (after the tile batches).
    var footprintBeforeMB: Double, footprintAfterMB: Double, footprintPeakMB: Double
    /// MTLDevice.currentAllocatedSize (MB) before / after / highest sampled.
    var gpuAllocBeforeMB: Double, gpuAllocAfterMB: Double, gpuAllocPeakMB: Double
    var outputTextureMB: Double
    var thermalState: String
    var lowPowerMode: Bool
    var device: String

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func thermalName(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    func emit() {
        let f = { (v: Double) in String(format: "%.1f", v) }
        NSLog("denoiser-metrics: %dx%d, %d tiles, wall %.3f s (gpu %.3f s, cpu median %.3f s), tile wall min/med/max %.0f/%.0f/%.0f ms, tile gpu med %.0f ms, %.1f MP/s, footprint %@ -> %@ MB (peak %@), gpu alloc %@ -> %@ MB (peak %@), thermal %@%@",
              width, height, tiles, wallSeconds, gpuSeconds, cpuMedianSeconds,
              tileWallMin * 1000, tileWallMedian * 1000, tileWallMax * 1000, tileGPUMedian * 1000, megapixelsPerSecond,
              f(footprintBeforeMB), f(footprintAfterMB), f(footprintPeakMB), f(gpuAllocBeforeMB), f(gpuAllocAfterMB), f(gpuAllocPeakMB),
              thermalState, lowPowerMode ? " (low power)" : "")
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard var line = try? enc.encode(self) else { return }
        line.append(0x0A)
        let url = docs.appendingPathComponent("denoiser_metrics.jsonl")
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd(); try? h.write(contentsOf: line)
        } else {
            try? line.write(to: url)
        }
    }
}

// MARK: - Weights

struct DenoiserWeights {
    struct Layer {
        var cin: Int, cout: Int, stride: Int
        /// PyTorch OIHW: weights[((o * cin + i) * 3 + ky) * 3 + kx].
        var weights: [Float]
        var bias: [Float]
    }
    var c0: Int
    var c1: Int
    var c2: Int
    var inScale: Float
    var inClamp: Float
    var layers: [Layer]

    enum LoadError: Error { case badFile(String) }

    static func parse(_ data: Data) throws -> DenoiserWeights {
        var off = 0
        func u32() throws -> Int {
            guard off + 4 <= data.count else { throw LoadError.badFile("truncated") }
            let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) }
            off += 4; return Int(UInt32(littleEndian: v))
        }
        func f32() throws -> Float {
            guard off + 4 <= data.count else { throw LoadError.badFile("truncated") }
            let v = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: UInt32.self) }
            off += 4; return Float(bitPattern: UInt32(littleEndian: v))
        }
        func floats(_ n: Int) throws -> [Float] {
            guard n >= 0, off + 4 * n <= data.count else { throw LoadError.badFile("truncated") }
            var out = [Float](repeating: 0, count: n)
            _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0, from: off..<(off + 4 * n)) }
            off += 4 * n
            return out
        }
        guard data.count > 32, String(data: data.prefix(4), encoding: .ascii) == "NBDN" else { throw LoadError.badFile("magic") }
        off = 4
        guard try u32() == 2 else { throw LoadError.badFile("version") }
        let c0 = try u32(), c1 = try u32(), c2 = try u32()
        let inScale = try f32(), inClamp = try f32()
        let n = try u32()
        guard n == 9, c0 % 8 == 0, c1 % 8 == 0, c2 % 8 == 0, c0 > 0, c1 > 0, c2 > 0 else { throw LoadError.badFile("layout") }
        var layers: [Layer] = []
        for _ in 0..<n {
            let cin = try u32(), cout = try u32(), stride = try u32()
            guard cin > 0, cout > 0, stride == 1 || stride == 2 else { throw LoadError.badFile("layer") }
            layers.append(Layer(cin: cin, cout: cout, stride: stride,
                                weights: try floats(cout * cin * 9), bias: try floats(cout)))
        }
        let cins = [16, c0, c0, c1, c1, c2, c2 + c1, c1 + c0, c0], couts = [c0, c0, c1, c1, c2, c2, c1, c0, 12]
        let strides = [1, 1, 2, 1, 2, 1, 1, 1, 1]
        guard (0..<9).allSatisfy({ layers[$0].cin == cins[$0] && layers[$0].cout == couts[$0] && layers[$0].stride == strides[$0] }) else { throw LoadError.badFile("shapes") }
        return DenoiserWeights(c0: c0, c1: c1, c2: c2, inScale: inScale, inClamp: inClamp, layers: layers)
    }

    /// NOVA_DENOISER, the app bundle, or `Nova Bloom/Resources/denoiser.bin` relative to the nbproc binary.
    static func locate() -> URL? {
        let fm = FileManager.default
        if let p = ProcessInfo.processInfo.environment["NOVA_DENOISER"], fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        if let u = Bundle.main.url(forResource: "denoiser", withExtension: "bin") { return u }
        if let exe = Bundle.main.executableURL {
            // tools/nbproc/.build/nbproc -> repository root
            let root = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            let u = root.appendingPathComponent("Nova Bloom/Resources/denoiser.bin")
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    /// Loaded once; nil when no (valid) weights file exists.
    static let shared: DenoiserWeights? = {
        guard let url = locate(), let data = try? Data(contentsOf: url) else { return nil }
        return try? parse(data)
    }()
}

// MARK: - CPU reference

enum LearnedDenoiserCPU {
    /// One 3x3 convolution over NHWC float data. Input = A (optionally nearest-upsampled 2x) ++ B.
    static func conv(a: [Float], cinA: Int, b: [Float]?, cinB: Int, inW: Int, inH: Int, upsampleA: Bool,
                     layer: DenoiserWeights.Layer, relu: Bool) -> (data: [Float], w: Int, h: Int) {
        let s = layer.stride
        let outW = (inW + s - 1) / s, outH = (inH + s - 1) / s
        let cin = cinA + cinB, cout = layer.cout
        var out = [Float](repeating: 0, count: outW * outH * cout)
        a.withUnsafeBufferPointer { ap in layer.weights.withUnsafeBufferPointer { wp in out.withUnsafeMutableBufferPointer { op in
            let bp = b
            DispatchQueue.concurrentPerform(iterations: outH) { y in
                var acc = [Float](repeating: 0, count: cout)
                for x in 0..<outW {
                    for o in 0..<cout { acc[o] = layer.bias[o] }
                    for ty in 0..<3 {
                        let iy = y * s + ty - 1
                        if iy < 0 || iy >= inH { continue }
                        for tx in 0..<3 {
                            let ix = x * s + tx - 1
                            if ix < 0 || ix >= inW { continue }
                            let pa = upsampleA ? (iy >> 1) * (inW >> 1) + (ix >> 1) : iy * inW + ix
                            for ci in 0..<cin {
                                let v: Float = ci < cinA ? ap[pa * cinA + ci] : bp![(iy * inW + ix) * cinB + (ci - cinA)]
                                if v == 0 { continue }
                                for o in 0..<cout { acc[o] += v * wp[((o * cin + ci) * 3 + ty) * 3 + tx] }
                            }
                        }
                    }
                    for o in 0..<cout { op[(y * outW + x) * cout + o] = relu ? max(acc[o], 0) : acc[o] }
                }
            }
        } } }
        return (out, outW, outH)
    }

    /// Network on a space-to-depth input (hw x hh x 16, NHWC); hw, hh must be multiples of 4 (the image is padded to a multiple of 8). Returns the 12-channel residual.
    static func forward(input: [Float], hw: Int, hh: Int, weights w: DenoiserWeights) -> [Float] {
        let L = w.layers
        let a1 = conv(a: input, cinA: 16, b: nil, cinB: 0, inW: hw, inH: hh, upsampleA: false, layer: L[0], relu: true)
        let a = conv(a: a1.data, cinA: w.c0, b: nil, cinB: 0, inW: hw, inH: hh, upsampleA: false, layer: L[1], relu: true)
        let b1 = conv(a: a.data, cinA: w.c0, b: nil, cinB: 0, inW: hw, inH: hh, upsampleA: false, layer: L[2], relu: true)
        let b = conv(a: b1.data, cinA: w.c1, b: nil, cinB: 0, inW: b1.w, inH: b1.h, upsampleA: false, layer: L[3], relu: true)
        let c1 = conv(a: b.data, cinA: w.c1, b: nil, cinB: 0, inW: b.w, inH: b.h, upsampleA: false, layer: L[4], relu: true)
        let c = conv(a: c1.data, cinA: w.c2, b: nil, cinB: 0, inW: c1.w, inH: c1.h, upsampleA: false, layer: L[5], relu: true)
        let d = conv(a: c.data, cinA: w.c2, b: b.data, cinB: w.c1, inW: b.w, inH: b.h, upsampleA: true, layer: L[6], relu: true)
        let e = conv(a: d.data, cinA: w.c1, b: a.data, cinB: w.c0, inW: hw, inH: hh, upsampleA: true, layer: L[7], relu: true)
        return conv(a: e.data, cinA: w.c0, b: nil, cinB: 0, inW: hw, inH: hh, upsampleA: false, layer: L[8], relu: false).data
    }

    /// Lower median (matches torch.median) of the sigma plane, floored.
    static func medianSigma(_ img: RGBAImage) -> Float {
        var s = [Float](repeating: 0, count: img.width * img.height)
        for i in 0..<s.count { s[i] = img.data[i * 4 + 3] }
        s.sort()
        return max(s[(s.count - 1) / 2], 1e-6)
    }

    /// Denoises a whole image as a single tile (small images: tests, evaluation). `sigmaRef` overrides the median sigma.
    static func denoise(_ img: RGBAImage, weights w: DenoiserWeights, sigmaRef: Float? = nil) -> RGBAImage {
        let W = (img.width + 7) / 8 * 8, H = (img.height + 7) / 8 * 8
        let sg = sigmaRef ?? medianSigma(img)
        let inv = 1 / sg
        func refl(_ i: Int, _ n: Int) -> Int { min(max(i < 0 ? -i : (i >= n ? 2 * n - 2 - i : i), 0), n - 1) }
        let hw = W / 2, hh = H / 2
        var input = [Float](repeating: 0, count: hw * hh * 16)
        for y in 0..<hh { for x in 0..<hw { for sy in 0..<2 { for sx in 0..<2 {
            let px = refl(2 * x + sx, img.width), py = refl(2 * y + sy, img.height)
            let i = (py * img.width + px) * 4
            let k = sy * 2 + sx, o = (y * hw + x) * 16
            for c in 0..<3 { input[o + c * 4 + k] = min(max(img.data[i + c] * inv, -w.inClamp), w.inClamp) * w.inScale }
            input[o + 12 + k] = img.data[i + 3] * inv * w.inScale
        } } } }
        let res = forward(input: input, hw: hw, hh: hh, weights: w)
        var out = img
        for y in 0..<img.height { for x in 0..<img.width {
            let k = (y & 1) * 2 + (x & 1), r = ((y >> 1) * hw + (x >> 1)) * 12
            let i = (y * img.width + x) * 4
            for c in 0..<3 { out.data[i + c] += sg * res[r + c * 4 + k] }
        } }
        return out
    }
}

// MARK: - Metal

private struct DNConvParams {
    var dims: SIMD4<Int32>
    var chan: SIMD4<Int32>
    var mode: SIMD4<Int32>
}

private struct DNTileParams {
    var org: SIMD4<Int32>
    var core: SIMD4<Int32>
    var norm: SIMD4<Float>
    var tile: SIMD4<Int32>
}

final class LearnedDenoiser {
    static let tile = 512
    static let halo = 48
    static var coreSize: Int { tile - 2 * halo }
    /// Tiles per command buffer: ~20 ms of GPU each on an iPhone 16 Pro, so ~0.4 s per buffer.
    static let tilesPerCommandBuffer = 20

    private let ctx: MetalContext
    let weights: DenoiserWeights
    private var wBufs: [MTLBuffer] = []
    private var bBufs: [MTLBuffer] = []
    private var bufIn: MTLBuffer!, bufA1: MTLBuffer!, bufA: MTLBuffer!, bufB1: MTLBuffer!, bufB: MTLBuffer!
    private var bufC1: MTLBuffer!, bufC: MTLBuffer!, bufD: MTLBuffer!, bufOut: MTLBuffer!

    /// nil when no weights are available (or buffers cannot be created): callers keep the classic denoiser.
    static func make(context: MetalContext, weights: DenoiserWeights? = DenoiserWeights.shared) -> LearnedDenoiser? {
        guard let weights else { return nil }
        return LearnedDenoiser(context: context, weights: weights)
    }

    private init?(context: MetalContext, weights w: DenoiserWeights) {
        ctx = context; weights = w
        for l in w.layers {
            let groups = (l.cout + 7) / 8
            var packed = [Float](repeating: 0, count: groups * 9 * l.cin * 8)
            for g in 0..<groups { for t in 0..<9 { for ci in 0..<l.cin { for j in 0..<8 {
                let o = g * 8 + j
                if o < l.cout { packed[((g * 9 + t) * l.cin + ci) * 8 + j] = l.weights[(o * l.cin + ci) * 9 + t] }
            } } } }
            var bias = [Float](repeating: 0, count: groups * 8)
            for o in 0..<l.cout { bias[o] = l.bias[o] }
            guard let wb = context.device.makeBuffer(bytes: packed, length: packed.count * 4, options: .storageModeShared),
                  let bb = context.device.makeBuffer(bytes: bias, length: bias.count * 4, options: .storageModeShared) else { return nil }
            wBufs.append(wb); bBufs.append(bb)
        }
        let hp = (Self.tile / 2) * (Self.tile / 2), qp = hp / 4, ep = qp / 4
        func buf(_ n: Int) -> MTLBuffer? { context.device.makeBuffer(length: n * 4, options: .storageModePrivate) }
        guard let i = buf(hp * 16), let a1 = buf(hp * w.c0), let a = buf(hp * w.c0), let b1 = buf(qp * w.c1), let b = buf(qp * w.c1),
              let c1 = buf(ep * w.c2), let c = buf(ep * w.c2), let d = buf(qp * w.c1), let o = buf(hp * 16) else { return nil }
        bufIn = i; bufA1 = a1; bufA = a; bufB1 = b1; bufB = b; bufC1 = c1; bufC = c; bufD = d; bufOut = o
    }

    /// Lower median (element (n-1)/2 of the sorted order, like torch.median) by quickselect; reorders `a`.
    static func lowerMedian(_ a: inout [Float]) -> Float {
        let k = (a.count - 1) / 2
        return a.withUnsafeMutableBufferPointer { p -> Float in
            var lo = 0, hi = p.count - 1
            while lo < hi {
                let pivot = p[(lo + hi) >> 1]
                var i = lo, j = hi
                while i <= j {
                    while p[i] < pivot { i += 1 }
                    while p[j] > pivot { j -= 1 }
                    if i <= j { p.swapAt(i, j); i += 1; j -= 1 }
                }
                if k <= j { hi = j } else if k >= i { lo = i } else { break }
            }
            return p[k]
        }
    }

    private func error(_ m: String) -> NSError { NSError(domain: "LearnedDenoiser", code: -1, userInfo: [NSLocalizedDescriptionKey: m]) }

    private func encodeConv(_ enc: MTLComputeCommandEncoder, layer li: Int, a: MTLBuffer, cinA: Int, b: MTLBuffer?, cinB: Int,
                            inW: Int, inH: Int, out: MTLBuffer, relu: Bool, upsampleA: Bool) throws {
        let l = weights.layers[li]
        let groups = (l.cout + 7) / 8
        let outW = (inW + l.stride - 1) / l.stride, outH = (inH + l.stride - 1) / l.stride
        var p = DNConvParams(dims: SIMD4(Int32(inW), Int32(inH), Int32(outW), Int32(outH)),
                             chan: SIMD4(Int32(cinA), Int32(cinB), Int32(groups * 8), Int32(groups)),
                             mode: SIMD4(Int32(l.stride), upsampleA ? 1 : 0, relu ? 1 : 0, 0))
        let pso = try ctx.pipeline(named: "dn_conv")
        enc.setComputePipelineState(pso)
        enc.setBuffer(a, offset: 0, index: 0)
        enc.setBuffer(b ?? a, offset: 0, index: 1)
        enc.setBuffer(wBufs[li], offset: 0, index: 2)
        enc.setBuffer(bBufs[li], offset: 0, index: 3)
        enc.setBuffer(out, offset: 0, index: 4)
        enc.setBytes(&p, length: MemoryLayout<DNConvParams>.size, index: 5)
        enc.dispatchThreads(MTLSize(width: outW, height: outH, depth: groups), threadsPerThreadgroup: MTLSize(width: 32, height: 4, depth: 1))
    }

    /// Denoises the RGBA working texture (a = luma sigma) and returns a new texture of the same size and format.
    func denoise(_ src: MTLTexture) async throws -> MTLTexture {
        let w = src.width, h = src.height
        let signposter = OSSignposter(subsystem: "com.abhititty.Nova-Bloom", category: "BurstProcessing")
        let passState = signposter.beginInterval("LearnedDenoise")
        defer { signposter.endInterval("LearnedDenoise", passState) }
        let passStart = CFAbsoluteTimeGetCurrent()
        let footprintBefore = DenoiserMetrics.footprintMB()
        let gpuAllocBefore = Double(ctx.device.currentAllocatedSize) / 1_048_576
        var footprintPeak = footprintBefore, gpuAllocPeak = gpuAllocBefore
        var gpuSeconds = 0.0, cpuMedianSeconds = 0.0
        func gpuTime(_ cb: MTLCommandBuffer) -> Double { max(cb.gpuEndTime - cb.gpuStartTime, 0) }
        guard let dst = ctx.makeTexture(width: w, height: h, format: src.pixelFormat) else { throw error("Cannot allocate output") }

        // Sub-sampled sigma grid for the per-tile median.
        let step = 8
        let gw = (w + step - 1) / step, gh = (h + step - 1) / step
        guard let grid = ctx.device.makeBuffer(length: gw * gh * 4, options: .storageModeShared),
              let cb0 = ctx.queue.makeCommandBuffer(), let e0 = cb0.makeComputeCommandEncoder() else { throw error("No command buffer") }
        var gd = SIMD4<Int32>(Int32(gw), Int32(gh), Int32(step), 0)
        e0.setComputePipelineState(try ctx.pipeline(named: "dn_alpha_grid"))
        e0.setTexture(src, index: 0); e0.setBuffer(grid, offset: 0, index: 0)
        e0.setBytes(&gd, length: 16, index: 1)
        e0.dispatchThreads(MTLSize(width: gw, height: gh, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        e0.endEncoding()
        try await ctx.run(cb0)
        gpuSeconds += gpuTime(cb0)
        let alpha = Array(UnsafeBufferPointer(start: grid.contents().assumingMemoryBound(to: Float.self), count: gw * gh))

        let T = Self.tile, H = Self.halo, C = Self.coreSize
        let debug = ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil
        let t0 = Date()

        // Tile origins in raster order, then every tile's median sigma up front (in parallel). Each is the
        // exact lower median of the same samples a full sort would use, so the output does not change.
        var cores: [(x: Int, y: Int)] = []
        for cy in stride(from: 0, to: h, by: C) { for cx in stride(from: 0, to: w, by: C) { cores.append((cx, cy)) } }
        var sigmas = [Float](repeating: 1e-6, count: cores.count)
        let cpuStart = CFAbsoluteTimeGetCurrent()
        sigmas.withUnsafeMutableBufferPointer { out in
            let outp = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: cores.count) { i in
                let ox = cores[i].x - H, oy = cores[i].y - H
                var samples: [Float] = []
                samples.reserveCapacity((T / step + 2) * (T / step + 2))
                for gy in max(0, oy / step)...min(gh - 1, max(0, (oy + T - 1) / step)) {
                    for gx in max(0, ox / step)...min(gw - 1, max(0, (ox + T - 1) / step)) { samples.append(alpha[gy * gw + gx]) }
                }
                outp[i] = max(samples.isEmpty ? 1e-6 : Self.lowerMedian(&samples), 1e-6)
            }
        }
        cpuMedianSeconds = CFAbsoluteTimeGetCurrent() - cpuStart
        let minS = sigmas.min() ?? 0, maxS = sigmas.max() ?? 0

        // Tiles only read `src` and write their own core region of `dst`, so they are independent; they share
        // the scratch buffers, which the serial queue and the in-order encoder keep apart. Tiles go into a few
        // command buffers rather than one, so no buffer runs long enough to risk the GPU watchdog on a
        // throttled device; all are enqueued before any is committed, so the GPU never waits on the CPU.
        let hw = T / 2, qw = T / 4, ew = T / 8
        let c0 = weights.c0, c1 = weights.c1, c2 = weights.c2
        let gatherPSO = try ctx.pipeline(named: "dn_gather"), scatterPSO = try ctx.pipeline(named: "dn_scatter")
        var batches: [MTLCommandBuffer] = []
        for first in stride(from: 0, to: cores.count, by: Self.tilesPerCommandBuffer) {
            guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { throw error("No encoder") }
            for i in first..<min(first + Self.tilesPerCommandBuffer, cores.count) {
                let cx = cores[i].x, cy = cores[i].y, sg = sigmas[i]
                var tp = DNTileParams(org: SIMD4(Int32(cx - H), Int32(cy - H), Int32(w), Int32(h)),
                                      core: SIMD4(Int32(cx), Int32(cy), Int32(min(C, w - cx)), Int32(min(C, h - cy))),
                                      norm: SIMD4(1 / sg, weights.inScale, weights.inClamp, sg),
                                      tile: SIMD4(Int32(T), 0, 0, 0))
                enc.setComputePipelineState(gatherPSO)
                enc.setTexture(src, index: 0); enc.setBuffer(bufIn, offset: 0, index: 0)
                enc.setBytes(&tp, length: MemoryLayout<DNTileParams>.size, index: 1)
                enc.dispatchThreads(MTLSize(width: hw, height: hw, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
                try encodeConv(enc, layer: 0, a: bufIn, cinA: 16, b: nil, cinB: 0, inW: hw, inH: hw, out: bufA1, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 1, a: bufA1, cinA: c0, b: nil, cinB: 0, inW: hw, inH: hw, out: bufA, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 2, a: bufA, cinA: c0, b: nil, cinB: 0, inW: hw, inH: hw, out: bufB1, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 3, a: bufB1, cinA: c1, b: nil, cinB: 0, inW: qw, inH: qw, out: bufB, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 4, a: bufB, cinA: c1, b: nil, cinB: 0, inW: qw, inH: qw, out: bufC1, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 5, a: bufC1, cinA: c2, b: nil, cinB: 0, inW: ew, inH: ew, out: bufC, relu: true, upsampleA: false)
                try encodeConv(enc, layer: 6, a: bufC, cinA: c2, b: bufB, cinB: c1, inW: qw, inH: qw, out: bufD, relu: true, upsampleA: true)
                try encodeConv(enc, layer: 7, a: bufD, cinA: c1, b: bufA, cinB: c0, inW: hw, inH: hw, out: bufA1, relu: true, upsampleA: true)
                try encodeConv(enc, layer: 8, a: bufA1, cinA: c0, b: nil, cinB: 0, inW: hw, inH: hw, out: bufOut, relu: false, upsampleA: false)
                enc.setComputePipelineState(scatterPSO)
                enc.setTexture(src, index: 0); enc.setTexture(dst, index: 1)
                enc.setBuffer(bufOut, offset: 0, index: 0)
                enc.setBytes(&tp, length: MemoryLayout<DNTileParams>.size, index: 1)
                enc.dispatchThreads(MTLSize(width: Int(tp.core.z), height: Int(tp.core.w), depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
            }
            enc.endEncoding()
            cb.enqueue()   // fixes the execution order before any buffer is committed
            batches.append(cb)
        }
        let tilesState = signposter.beginInterval("DenoiseTiles")
        let tilesStart = CFAbsoluteTimeGetCurrent()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for cb in batches { group.addTask { try await self.ctx.run(cb) } }
            try await group.waitForAll()
        }
        let tilesWall = CFAbsoluteTimeGetCurrent() - tilesStart
        signposter.endInterval("DenoiseTiles", tilesState)
        let tilesGPU = batches.reduce(0.0) { $0 + gpuTime($1) }
        gpuSeconds += tilesGPU
        footprintPeak = max(footprintPeak, DenoiserMetrics.footprintMB())
        gpuAllocPeak = max(gpuAllocPeak, Double(ctx.device.currentAllocatedSize) / 1_048_576)
        // Per-tile times are not observable inside a batch: report the averages.
        let tileWallAvg = tilesWall / Double(max(cores.count, 1)), tileGPUAvg = tilesGPU / Double(max(cores.count, 1))
        let wall = CFAbsoluteTimeGetCurrent() - passStart
        let footprintAfter = DenoiserMetrics.footprintMB()
        DenoiserMetrics(timestamp: Date(), width: w, height: h, tiles: cores.count, wallSeconds: wall,
                        gpuSeconds: gpuSeconds, cpuMedianSeconds: cpuMedianSeconds,
                        tileWallMin: tileWallAvg, tileWallMedian: tileWallAvg, tileWallMax: tileWallAvg,
                        tileGPUMedian: tileGPUAvg,
                        megapixelsPerSecond: wall > 0 ? Double(w * h) / 1e6 / wall : 0,
                        footprintBeforeMB: footprintBefore, footprintAfterMB: footprintAfter, footprintPeakMB: max(footprintPeak, footprintAfter),
                        gpuAllocBeforeMB: gpuAllocBefore, gpuAllocAfterMB: Double(ctx.device.currentAllocatedSize) / 1_048_576,
                        gpuAllocPeakMB: gpuAllocPeak, outputTextureMB: Double(dst.allocatedSize) / 1_048_576,
                        thermalState: DenoiserMetrics.thermalName(ProcessInfo.processInfo.thermalState),
                        lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled, device: ctx.device.name).emit()
        if debug {
            print(String(format: "learned denoiser: %dx%d, tile sigma %.5f...%.5f, %.2f s", w, h, minS, maxS, Date().timeIntervalSince(t0)))
        }
        return dst
    }

    /// Convenience for tests and tools: RGBA float image in, denoised image out (GPU, rgba32Float).
    func denoise(_ img: RGBAImage) async throws -> RGBAImage {
        guard let tex = ctx.makeTexture(width: img.width, height: img.height, format: .rgba32Float) else { throw error("texture") }
        img.data.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, img.width, img.height), mipmapLevel: 0,
                                               withBytes: $0.baseAddress!, bytesPerRow: img.width * 16) }
        let out = try await denoise(tex)
        var result = img
        result.data = ctx.readback(out)
        return result
    }

    /// Strengths of the classic stages that follow the learned denoiser: it has already removed most
    /// luma and chroma noise, so only a light chroma pass and the (noise-cored) sharpening remain.
    ///
    /// `mix` < 1 (ML blended with the unfiltered image): strengths are interpolated between the untouched
    /// and the light settings, so the classic NLM still cleans what the partial ML did not.
    static func classicParams(after p: RenderParams, mix: Float = 1) -> RenderParams {
        var q = p
        let t = min(max(mix, 0), 1)
        q.chromaStrength = p.chromaStrength * (1 - 0.65 * t * (1 - p.lowKey))
        q.lumaStrength = p.lumaStrength * (1 - t)
        // Exposed brighter than the base look (`RenderPlan.exposureBoost`): the extra noise is paid for with a full classic
        // luma pass after the learned one.
        q.lumaStrength += (max(p.lumaStrength, 1) - q.lumaStrength) * p.exposureBoost
        return q
    }
}
