//
//  BayerStacker.swift
//  Nova Bloom
//
//  Streaming full-resolution decode + robust inverse-variance merge. `MetalBayerStacker` runs the
//  kernels in BayerKernels.metal; `CPUBayerStacker` runs the pure-Swift reference (fallback and
//  tests). Usage: `setReference` first (decoded at exposure gain 1 and kept resident for the
//  outlier test), then `add` for every other frame, then `finalize`.
//
//  Memory at 4032x3024 (12.2 MP, 4 B per site, ~48 MB per buffer): reference, decoded frame
//  (reused for the outlier map), warped frame and three accumulators = 6 float32 buffers (~290 MB),
//  plus the 25 MB CFA upload. Everything except the two output buffers is released before the
//  result is read back.
//

import Foundation
import Metal

enum BayerStackError: LocalizedError {
    case invalidFrame(String)
    var errorDescription: String? {
        if case .invalidFrame(let m) = self { return "Invalid Bayer frame: \(m)" }
        return nil
    }
}

protocol BayerStacker: AnyObject {
    /// Decodes and adds the reference frame (exposure gain 1, identity alignment). Call first.
    func setReference(cfa: Data, info: BayerFrameInfo) async throws
    /// Decodes `cfa` (tightly packed UInt16 words, bufferWidth x bufferHeight) and merges it.
    /// `gain` = reference scale / frame scale; `field` aligns it to the reference (nil = identity);
    /// `robustness` is the outlier threshold k in sigma (nil disables the outlier test).
    func add(cfa: Data, info: BayerFrameInfo, gain: Double, field: AlignmentField?, robustness: Double?) async throws
    func finalize() async throws -> MergedCFA
}

// MARK: - CPU

final class CPUBayerStacker: BayerStacker {
    private let calibration: NoiseCalibration?
    private var accumulator: CPUFullResAccumulator?
    private var hotMask: HotPixelMask?
    private var pattern = ""

    init(calibration: NoiseCalibration? = nil) {
        self.calibration = calibration
    }

    private func decode(cfa: Data, info: BayerFrameInfo, gain: Double) throws -> (frame: [Float], noise: MergeNoise) {
        guard cfa.count >= info.bufferWidth * info.bufferHeight * 2,
              CFALayout.offsets(pattern: info.pattern) != nil else {
            throw BayerStackError.invalidFrame("size or pattern mismatch")
        }
        let params = BayerDecodeParams.make(info: info, calibration: calibration, gain: gain)
        let noise = MergeNoise.make(info: info, calibration: calibration, gain: gain)
        let frame: [Float] = cfa.withUnsafeBytes { raw in
            BayerCPU.decodeFull(cfa: raw.bindMemory(to: UInt16.self), info: info, params: params, hotPixels: hotMask)
        }
        return (frame, noise)
    }

    func setReference(cfa: Data, info: BayerFrameInfo) async throws {
        if let cal = calibration, cal.width == info.bufferWidth, cal.height == info.bufferHeight, !cal.hotPixels.isEmpty {
            hotMask = HotPixelMask(indices: cal.hotPixels, width: cal.width, height: cal.height)
        }
        let (frame, noise) = try decode(cfa: cfa, info: info, gain: 1)
        let acc = CPUFullResAccumulator(width: info.activeWidth, height: info.activeHeight, pattern: info.pattern)
        acc.setReference(frame: frame, noise: noise)
        accumulator = acc
        pattern = info.pattern
    }

    func add(cfa: Data, info: BayerFrameInfo, gain: Double, field: AlignmentField?, robustness: Double?) async throws {
        guard let accumulator, accumulator.width == info.activeWidth, accumulator.height == info.activeHeight,
              info.pattern == pattern else {
            throw BayerStackError.invalidFrame("frame geometry differs from the reference (or no reference set)")
        }
        let (frame, noise) = try decode(cfa: cfa, info: info, gain: gain)
        accumulator.add(frame: frame, noise: noise, field: field, robustness: robustness.map(Float.init))
    }

    func finalize() async throws -> MergedCFA {
        guard let accumulator else { throw BayerStackError.invalidFrame("no frames were added") }
        return accumulator.finalize(pattern: pattern)
    }
}

// MARK: - Metal

/// Layouts match the structs in BayerKernels.metal (4-byte scalars only).
private struct MetalDecodeParams {
    var bufferWidth: UInt32, bufferHeight: UInt32, cropX: UInt32, cropY: UInt32
    var width: UInt32, height: UInt32
    var black0: Float, black1: Float, black2: Float, black3: Float
    var invRange0: Float, invRange1: Float, invRange2: Float, invRange3: Float
    var gain: Float
    var hasHotMask: UInt32
}

private struct MetalNoiseParams {
    var gain: Float, shotS: Float
    var readVar0: Float, readVar1: Float, readVar2: Float, readVar3: Float
}

private struct MetalFieldParams {
    var hasField: UInt32 = 0, tileSize: UInt32 = 1, tilesX: UInt32 = 1, tilesY: UInt32 = 1
}

private struct MetalWarpParams {
    var width: UInt32, height: UInt32
    var satThreshold: Float
    var pad: UInt32 = 0
    var field: MetalFieldParams
}

private struct MetalOutlierParams {
    var width: UInt32, height: UInt32
    var pad0: UInt32 = 0, pad1: UInt32 = 0
    var ref: MetalNoiseParams
    var frame: MetalNoiseParams
}

private struct MetalAccumParams {
    var width: UInt32, height: UInt32
    var satThreshold: Float
    var hasReject: UInt32
    var rejectK: Float
    var pad0: UInt32 = 0, pad1: UInt32 = 0, pad2: UInt32 = 0
    var field: MetalFieldParams
    var noise: MetalNoiseParams
}

private struct MetalFinalizeParams {
    var width: UInt32, height: UInt32
    var pad0: UInt32 = 0, pad1: UInt32 = 0
    var ref: MetalNoiseParams
}

final class MetalBayerStacker: BayerStacker {
    private let ctx: MetalContext
    private let calibration: NoiseCalibration?

    private var width = 0, height = 0, bufferWidth = 0, bufferHeight = 0
    private var pattern = ""
    private var positions: [Int] = []
    private var refBuffer: MTLBuffer?
    private var scratch: MTLBuffer?       // decoded frame, then the outlier map
    private var warped: MTLBuffer?
    private var sumWX: MTLBuffer?, sumW: MTLBuffer?, sumA2V: MTLBuffer?
    private var hotBuffer: MTLBuffer?
    private var hasHot = false
    private var refNoise: MetalNoiseParams?
    private var frames = 0

    init(context: MetalContext, calibration: NoiseCalibration? = nil) {
        self.ctx = context
        self.calibration = calibration
    }

    private func sharedBuffer(bytes: Int, zero: Bool) throws -> MTLBuffer {
        guard let buf = ctx.device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw BayerStackError.invalidFrame("unable to allocate \(bytes / 1_048_576) MB GPU buffer")
        }
        if zero { memset(buf.contents(), 0, bytes) }
        return buf
    }

    private func allocate(for info: BayerFrameInfo) throws {
        width = info.activeWidth; height = info.activeHeight
        bufferWidth = info.bufferWidth; bufferHeight = info.bufferHeight
        pattern = info.pattern
        positions = CFALayout.positionIndices(pattern: info.pattern) ?? [0, 1, 2, 3]
        let bytes = width * height * MemoryLayout<Float>.stride
        refBuffer = try sharedBuffer(bytes: bytes, zero: false)
        scratch = try sharedBuffer(bytes: bytes, zero: false)
        warped = try sharedBuffer(bytes: bytes, zero: false)
        sumWX = try sharedBuffer(bytes: bytes, zero: true)
        sumW = try sharedBuffer(bytes: bytes, zero: true)
        sumA2V = try sharedBuffer(bytes: bytes, zero: true)

        if let cal = calibration, cal.width == bufferWidth, cal.height == bufferHeight, !cal.hotPixels.isEmpty {
            let mask = HotPixelMask(indices: cal.hotPixels, width: bufferWidth, height: bufferHeight)
            hotBuffer = mask.bits.withUnsafeBytes {
                ctx.device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
            hasHot = hotBuffer != nil
        }
        if hotBuffer == nil { hotBuffer = ctx.device.makeBuffer(length: 16, options: .storageModeShared) }
    }

    private func noiseParams(_ noise: MergeNoise) -> MetalNoiseParams {
        // Kernel read noise is indexed by 2x2 position, the model's by channel.
        var rv = [Float](repeating: 0, count: 4)
        for c in 0..<4 { rv[positions[c]] = noise.readVar[c] }
        return MetalNoiseParams(gain: noise.gain, shotS: noise.shotS,
                                readVar0: rv[0], readVar1: rv[1], readVar2: rv[2], readVar3: rv[3])
    }

    private func uploadField(_ field: AlignmentField?) -> (MetalFieldParams, MTLBuffer?, MTLBuffer?) {
        guard let field, field.tilesX > 0, field.tilesY > 0, field.vectors.count >= field.tilesX * field.tilesY else {
            return (MetalFieldParams(), nil, nil)
        }
        let n = field.tilesX * field.tilesY
        var conf = field.confidence
        if conf.count < n { conf = [Float](repeating: 1, count: n) }
        let v = field.vectors.withUnsafeBytes {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: n * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
        }
        let c = conf.withUnsafeBytes {
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: n * 4, options: .storageModeShared)
        }
        guard let v, let c else { return (MetalFieldParams(), nil, nil) }
        return (MetalFieldParams(hasField: 1, tileSize: UInt32(field.tileSize),
                                 tilesX: UInt32(field.tilesX), tilesY: UInt32(field.tilesY)), v, c)
    }

    /// Encodes decodeFull of `cfa` into `target`.
    private func encodeDecode(_ enc: MTLComputeCommandEncoder, cfaBuffer: MTLBuffer, info: BayerFrameInfo,
                              gain: Double, target: MTLBuffer) throws {
        let dp = BayerDecodeParams.make(info: info, calibration: calibration, gain: gain)
        let black = dp.byPosition(dp.black, positions: positions)
        let inv = dp.byPosition(dp.invRange, positions: positions)
        var params = MetalDecodeParams(
            bufferWidth: UInt32(bufferWidth), bufferHeight: UInt32(bufferHeight),
            cropX: UInt32(info.cropX), cropY: UInt32(info.cropY),
            width: UInt32(width), height: UInt32(height),
            black0: black[0], black1: black[1], black2: black[2], black3: black[3],
            invRange0: inv[0], invRange1: inv[1], invRange2: inv[2], invRange3: inv[3],
            gain: dp.gain, hasHotMask: hasHot ? 1 : 0)
        let pipe = try ctx.pipeline(named: "decodeFull")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(cfaBuffer, offset: 0, index: 0)
        enc.setBuffer(hotBuffer, offset: 0, index: 1)
        enc.setBytes(&params, length: MemoryLayout<MetalDecodeParams>.stride, index: 2)
        enc.setBuffer(target, offset: 0, index: 3)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: Self.threadgroup(for: pipe))
    }

    private func uploadCFA(_ cfa: Data, info: BayerFrameInfo) throws -> MTLBuffer {
        let byteCount = info.bufferWidth * info.bufferHeight * 2
        guard cfa.count >= byteCount, CFALayout.positionIndices(pattern: info.pattern) != nil else {
            throw BayerStackError.invalidFrame("size or pattern mismatch")
        }
        guard let buffer = cfa.withUnsafeBytes({
            ctx.device.makeBuffer(bytes: $0.baseAddress!, length: byteCount, options: .storageModeShared)
        }) else { throw BayerStackError.invalidFrame("unable to upload CFA") }
        return buffer
    }

    func setReference(cfa: Data, info: BayerFrameInfo) async throws {
        let cfaBuffer = try uploadCFA(cfa, info: info)
        try allocate(for: info)
        guard let refBuffer, let scratch, let sumWX, let sumW, let sumA2V, let hotBuffer else {
            throw BayerStackError.invalidFrame("allocation failed")
        }
        let noise = MergeNoise.make(info: info, calibration: calibration, gain: 1)
        refNoise = noiseParams(noise)
        guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw BayerStackError.invalidFrame("unable to create command buffer")
        }
        try encodeDecode(enc, cfaBuffer: cfaBuffer, info: info, gain: 1, target: refBuffer)

        // The reference is accumulated straight from its decoded buffer (identity, no outlier test).
        var ap = MetalAccumParams(width: UInt32(width), height: UInt32(height), satThreshold: noise.satThreshold,
                                  hasReject: 0, rejectK: 3, field: MetalFieldParams(), noise: refNoise!)
        let pipe = try ctx.pipeline(named: "accumulateFrame")
        enc.setComputePipelineState(pipe)
        enc.setBuffer(refBuffer, offset: 0, index: 0)
        enc.setBuffer(scratch, offset: 0, index: 1)
        enc.setBuffer(sumWX, offset: 0, index: 2)
        enc.setBuffer(sumW, offset: 0, index: 3)
        enc.setBuffer(sumA2V, offset: 0, index: 4)
        enc.setBuffer(hotBuffer, offset: 0, index: 5)      // unused dummies
        enc.setBuffer(hotBuffer, offset: 0, index: 6)
        enc.setBytes(&ap, length: MemoryLayout<MetalAccumParams>.stride, index: 7)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: Self.threadgroup(for: pipe))
        enc.endEncoding()
        try await ctx.run(cb)
        frames = 1
    }

    func add(cfa: Data, info: BayerFrameInfo, gain: Double, field: AlignmentField?, robustness: Double?) async throws {
        guard frames > 0, info.activeWidth == width, info.activeHeight == height,
              info.bufferWidth == bufferWidth, info.bufferHeight == bufferHeight, info.pattern == pattern,
              let refBuffer, let scratch, let warped, let sumWX, let sumW, let sumA2V, let hotBuffer, let refNoise else {
            throw BayerStackError.invalidFrame("frame geometry differs from the reference (or no reference set)")
        }
        let cfaBuffer = try uploadCFA(cfa, info: info)
        let noise = MergeNoise.make(info: info, calibration: calibration, gain: gain)
        let frameNoise = noiseParams(noise)
        let (fieldParams, vectorBuffer, confidenceBuffer) = uploadField(field)
        let k = robustness.map { max(Float($0), BayerMerge.minRobustness) }

        guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw BayerStackError.invalidFrame("unable to create command buffer")
        }
        let grid = MTLSize(width: width, height: height, depth: 1)
        try encodeDecode(enc, cfaBuffer: cfaBuffer, info: info, gain: gain, target: scratch)

        var wp = MetalWarpParams(width: UInt32(width), height: UInt32(height), satThreshold: noise.satThreshold, field: fieldParams)
        let warpPipe = try ctx.pipeline(named: "warpFrame")
        enc.setComputePipelineState(warpPipe)
        enc.setBuffer(scratch, offset: 0, index: 0)
        enc.setBuffer(warped, offset: 0, index: 1)
        enc.setBuffer(vectorBuffer ?? hotBuffer, offset: 0, index: 2)
        enc.setBuffer(confidenceBuffer ?? hotBuffer, offset: 0, index: 3)
        enc.setBytes(&wp, length: MemoryLayout<MetalWarpParams>.stride, index: 4)
        enc.dispatchThreads(grid, threadsPerThreadgroup: Self.threadgroup(for: warpPipe))

        if k != nil {
            var op = MetalOutlierParams(width: UInt32(width), height: UInt32(height), ref: refNoise, frame: frameNoise)
            let pipe = try ctx.pipeline(named: "outlierZ2")
            enc.setComputePipelineState(pipe)
            enc.setBuffer(warped, offset: 0, index: 0)
            enc.setBuffer(refBuffer, offset: 0, index: 1)
            enc.setBuffer(scratch, offset: 0, index: 2)        // decoded frame no longer needed
            enc.setBytes(&op, length: MemoryLayout<MetalOutlierParams>.stride, index: 3)
            enc.dispatchThreads(grid, threadsPerThreadgroup: Self.threadgroup(for: pipe))
        }

        var ap = MetalAccumParams(width: UInt32(width), height: UInt32(height), satThreshold: noise.satThreshold,
                                  hasReject: k != nil ? 1 : 0, rejectK: k ?? 3, field: fieldParams, noise: frameNoise)
        let accPipe = try ctx.pipeline(named: "accumulateFrame")
        enc.setComputePipelineState(accPipe)
        enc.setBuffer(warped, offset: 0, index: 0)
        enc.setBuffer(scratch, offset: 0, index: 1)
        enc.setBuffer(sumWX, offset: 0, index: 2)
        enc.setBuffer(sumW, offset: 0, index: 3)
        enc.setBuffer(sumA2V, offset: 0, index: 4)
        enc.setBuffer(vectorBuffer ?? hotBuffer, offset: 0, index: 5)
        enc.setBuffer(confidenceBuffer ?? hotBuffer, offset: 0, index: 6)
        enc.setBytes(&ap, length: MemoryLayout<MetalAccumParams>.stride, index: 7)
        enc.dispatchThreads(grid, threadsPerThreadgroup: Self.threadgroup(for: accPipe))
        enc.endEncoding()

        try await ctx.run(cb)
        frames += 1
    }

    func finalize() async throws -> MergedCFA {
        guard frames > 0, let refBuffer, let sumWX, let sumW, let sumA2V, let refNoise else {
            throw BayerStackError.invalidFrame("no frames were added")
        }
        let pipe = try ctx.pipeline(named: "finalizeFull")
        guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
            throw BayerStackError.invalidFrame("unable to create command buffer")
        }
        var fp = MetalFinalizeParams(width: UInt32(width), height: UInt32(height), ref: refNoise)
        enc.setComputePipelineState(pipe)
        enc.setBuffer(sumWX, offset: 0, index: 0)
        enc.setBuffer(sumW, offset: 0, index: 1)
        enc.setBuffer(sumA2V, offset: 0, index: 2)
        enc.setBuffer(refBuffer, offset: 0, index: 3)
        enc.setBytes(&fp, length: MemoryLayout<MetalFinalizeParams>.stride, index: 4)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: Self.threadgroup(for: pipe))
        enc.endEncoding()
        try await ctx.run(cb)

        // Drop everything the result doesn't need before copying it out.
        self.refBuffer = nil; scratch = nil; warped = nil
        let count = width * height
        let neffStride = 13
        var neff: Double = 0, neffN = 0
        let neffPtr = sumA2V.contents().bindMemory(to: Float.self, capacity: count)
        for i in stride(from: 0, to: count, by: neffStride) { neff += Double(neffPtr[i]); neffN += 1 }
        let samples = Array(UnsafeBufferPointer(start: sumWX.contents().bindMemory(to: Float.self, capacity: count), count: count))
        let variance = Array(UnsafeBufferPointer(start: sumW.contents().bindMemory(to: Float.self, capacity: count), count: count))
        let effN: [Float]? = BayerDebug.dumpEffN != nil
            ? Array(UnsafeBufferPointer(start: neffPtr, count: count)) : nil
        self.sumWX = nil; self.sumW = nil; self.sumA2V = nil
        return MergedCFA(width: width, height: height, pattern: pattern, samples: samples, variance: variance,
                         meanEffectiveN: Float(neff / Double(max(1, neffN))), framesMerged: frames, effectiveN: effN)
    }

    private static func threadgroup(for pipe: MTLComputePipelineState) -> MTLSize {
        let w = 16
        let h = max(1, min(16, pipe.maxTotalThreadsPerThreadgroup / w))
        return MTLSize(width: w, height: h, depth: 1)
    }
}
