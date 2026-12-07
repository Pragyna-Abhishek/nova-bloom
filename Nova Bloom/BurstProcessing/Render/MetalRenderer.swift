//
//  MetalRenderer.swift
//  Nova Bloom
//
//  GPU path of the Phase 6 renderer: demosaic -> chroma denoise -> luma denoise/sharpen -> tone,
//  one command buffer per stage (short GPU jobs, no watchdog trouble) with intermediates released as
//  soon as they are consumed. Peak GPU memory at 12 MP is about 4 x 97 MB (rgba16Float) + 2 x 48 MB
//  (mosaic, variance) during demosaic, ~490 MB with the two 16-bit outputs.
//

import Foundation
import Metal

private struct RDDemosaicParams {
    var offsets: SIMD4<Float>
    var gains: SIMD4<Float>
    var pos: SIMD4<Int32>
    var dims: SIMD4<Int32>
    var misc: SIMD4<Float>
}

private struct RDDenoiseParams {
    var chroma: SIMD4<Float>
    var luma: SIMD4<Float>
    var scale: SIMD4<Float>
    var dims: SIMD4<Int32>
}

private struct RDLowLightParams {
    var mix: SIMD4<Float>
    var chromaOff: SIMD4<Float>
    var misc: SIMD4<Float>
    var keep: SIMD4<Float>
    var dims: SIMD4<Int32>
}

private struct RDToneParams {
    var row0: SIMD4<Float>
    var row1: SIMD4<Float>
    var row2: SIMD4<Float>
    var luma: SIMD4<Float>
    var curve: SIMD4<Float>
    var dims: SIMD4<Int32>
}

final class MetalRenderer {
    private let ctx: MetalContext

    init(context: MetalContext) { ctx = context }

    private func error(_ message: String) -> NSError {
        NSError(domain: "MetalRenderer", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func encode(_ cb: MTLCommandBuffer, kernel: String, width: Int, height: Int,
                        textures: [MTLTexture], params: UnsafeRawPointer, paramsLength: Int) throws {
        guard let enc = cb.makeComputeCommandEncoder() else { throw error("No compute encoder") }
        let pipeline = try ctx.pipeline(named: kernel)
        enc.setComputePipelineState(pipeline)
        for (i, t) in textures.enumerated() { enc.setTexture(t, index: i) }
        if paramsLength > 0 { enc.setBytes(params, length: paramsLength, index: 0) }
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: min(th, 8), depth: 1))
        enc.endEncoding()
    }

    private func pass<P>(_ kernel: String, width: Int, height: Int, textures: [MTLTexture], params: P) async throws {
        guard let cb = ctx.queue.makeCommandBuffer() else { throw error("No command buffer") }
        var p = params
        try withUnsafeBytes(of: &p) { raw in
            try encode(cb, kernel: kernel, width: width, height: height, textures: textures,
                       params: raw.baseAddress!, paramsLength: MemoryLayout<P>.size)
        }
        try await ctx.run(cb)
    }

    private func tex(_ w: Int, _ h: Int, _ f: MTLPixelFormat) throws -> MTLTexture {
        guard let t = ctx.makeTexture(width: w, height: h, format: f) else { throw error("Cannot allocate \(w)x\(h) texture") }
        return t
    }

    private func lowLight(_ work: MTLTexture, w: Int, h: Int, rp: RenderParams) async throws -> MTLTexture {
        let B = LowLight.block
        let lw = (w + B - 1) / B, lh = (h + B - 1) / B
        var lp = RDLowLightParams(mix: SIMD4(rp.lowLight, 0, 1, 1), chromaOff: .zero, misc: .zero, keep: SIMD4(0.5, 2.5, 1.5, 6),
                                  dims: SIMD4(Int32(w), Int32(h), Int32(lw), Int32(lh)))
        let rawTex = try tex(lw, lh, .rgba32Float)
        try await pass("rd_ll_down", width: lw, height: lh, textures: [work, rawTex], params: lp)
        var raw = [Float](repeating: 0, count: lw * lh * 4)
        raw.withUnsafeMutableBytes {
            rawTex.getBytes($0.baseAddress!, bytesPerRow: lw * 16, from: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: 0)
        }
        let a = LowLightCPU.analyse(low: raw, lw: lw, lh: lh, strength: rp.lowLight, exposureCompensation: rp.exposureEV)
        lp.mix = SIMD4(rp.lowLight, a.pedestal * rp.lowLightGrade, 1 + rp.lowLightGrade * (a.gain - 1), LowLightCPU.ApplyParams(strength: 0, pedestal: 0, gain: 1).chromaScale)
        lp.chromaOff = a.chromaFit
        let sc = LowLightCPU.ApplyParams(strength: 0, pedestal: 0, gain: 1).shadowChroma
        lp.misc = SIMD4(a.meanY, sc.x, sc.y, LowLightCPU.blockSigmaRatio)
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            let n = lw * lh
            let ys = (0..<n).map { raw[$0 * 4] }, ds = (0..<n).map { a.denoised[$0 * 4] }, al = (0..<n).map { raw[$0 * 4 + 3] }
            let medA = LowLightCPU.percentile(al, 0.5)
            let d = zip(ys, ds).map { $0 - $1 }
            let dm = LowLightCPU.percentile(d, 0.5)
            let mad = LowLightCPU.percentile(d.map { abs($0 - dm) }, 0.5) * 1.4826
            print(String(format: "lowlight s=%.2f ped %.5f gain %.2f | alpha(median) %.5f naive blk sigma %.5f | raw-minus-denoised MAD %.5f | Y p2 %.5f p50 %.5f p98 %.5f",
                         rp.lowLight, a.pedestal, a.gain, medA, medA / 8, mad, LowLightCPU.percentile(ds, 0.02), LowLightCPU.percentile(ds, 0.5), LowLightCPU.percentile(ds, 0.98)))
        }
        let dnTex = try tex(lw, lh, .rgba32Float)
        a.denoised.withUnsafeBytes {
            dnTex.replace(region: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: lw * 16)
        }
        let next = try tex(w, h, .rgba16Float)
        try await pass("rd_ll_apply", width: w, height: h, textures: [work, rawTex, dnTex, next], params: lp)
        return next
    }

    private func chromaNoise(_ work: MTLTexture, w: Int, h: Int, strength: Float, overshrink: Float) async throws -> MTLTexture {
        let B = ChromaNoise.block
        let lw = (w + B - 1) / B, lh = (h + B - 1) / B
        var lp = RDLowLightParams(mix: SIMD4(strength, 0, 0, 0), chromaOff: .zero, misc: .zero,
                                  keep: SIMD4(ChromaNoise.shadowLo, ChromaNoise.shadowHi, 0, 0),
                                  dims: SIMD4(Int32(w), Int32(h), Int32(lw), Int32(lh)))
        let rawTex = try tex(lw, lh, .rgba32Float)
        try await pass("rd_ll_down", width: lw, height: lh, textures: [work, rawTex], params: lp)
        var raw = [Float](repeating: 0, count: lw * lh * 4)
        raw.withUnsafeMutableBytes {
            rawTex.getBytes($0.baseAddress!, bytesPerRow: lw * 16, from: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: 0)
        }
        let a = ChromaNoiseCPU.analyse(low: raw, lw: lw, lh: lh, strength: strength, overshrink: overshrink)
        lp.mix.y = a.evidenceFloor
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            print(String(format: "chroma noise s=%.2f band factors %@", strength,
                         a.bandFactors.map { String(format: "%.2f", $0) }.joined(separator: " ")))
        }
        a.correction.withUnsafeBytes {
            rawTex.replace(region: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: lw * 16)
        }
        let next = try tex(w, h, .rgba16Float)
        try await pass("rd_cn_apply", width: w, height: h, textures: [work, rawTex, next], params: lp)
        return next
    }

    /// `superRes`: optional multi-frame super-resolution result (SuperResolution.swift) mixed into the
    /// MHC demosaic by its per-colour trust; colour, denoise and tone stages run unchanged on top.
    func render(samples: [Float], variance: [Float], plan: RenderPlan, params rp: RenderParams,
                superRes: SuperResResult? = nil) async throws -> (tone: PixelBuffer16, linear: PixelBuffer16) {
        let w = plan.width, h = plan.height
        var mosaic: MTLTexture? = try tex(w, h, .r32Float)
        var varTex: MTLTexture? = try tex(w, h, .r32Float)
        samples.withUnsafeBytes { mosaic!.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                                                  withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        if variance.count >= w * h {
            variance.withUnsafeBytes { varTex!.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                                                       withBytes: $0.baseAddress!, bytesPerRow: w * 4) }
        }

        // Demosaic.
        var work: MTLTexture = try tex(w, h, .rgba16Float)
        try await pass("rd_demosaic", width: w, height: h, textures: [mosaic!, varTex!, work],
                       params: RDDemosaicParams(offsets: plan.offsets, gains: plan.gains, pos: plan.pos,
                                                dims: SIMD4(Int32(w), Int32(h), 0, 0),
                                                misc: SIMD4(RenderConstants.lumaSigmaScale, 0, 0, 0)))
        mosaic = nil; varTex = nil
        if let superRes { work = try await SuperResolution.blend(superRes, mhc: work, plan: plan, context: ctx) }

        // Very low SNR: multi-scale denoise on a block-averaged copy, then recombine (LowLight.swift).
        if rp.lowLight > 0.001 {
            work = try await lowLight(work, w: w, h: h, rp: rp)
        }
        // Moderately dark: coarse colour blotches (ChromaNoise.swift).
        if rp.chromaNoise > 0.001 {
            work = try await chromaNoise(work, w: w, h: h, strength: rp.chromaNoise, overshrink: rp.chromaOvershrink)
        }

        // Experimental learned denoiser: replaces the strong classic stages (which then run lighter).
        // Any failure other than "GPU not permitted" keeps the classic denoiser on the untouched demosaic output.
        var rp = rp
        if rp.mlMix > 0.001, let ml = LearnedDenoiser.make(context: ctx) {
            do {
                let denoised = try await ml.denoise(work)
                let t = min(rp.mlMix, 1)
                if t < 0.999 {
                    let mixed = try tex(w, h, .rgba16Float)
                    let mp = RDDenoiseParams(chroma: .zero, luma: .zero, scale: SIMD4(0, 0, t, 0), dims: SIMD4(Int32(w), Int32(h), 0, 0))
                    try await pass("rd_mix", width: w, height: h, textures: [work, denoised, mixed], params: mp)
                    work = mixed
                } else {
                    work = denoised
                }
                rp = LearnedDenoiser.classicParams(after: rp, mix: t)
            } catch {
                if AppActivity.isGPUNotPermitted(error) || error is CancellationError { throw error }
                NSLog("Learned denoiser failed, using the classic denoiser: \(error.localizedDescription)")
            }
        }

        let dp = DenoiseCPU.Params(rp)
        let lw = (w + 3) / 4, lh = (h + 3) / 4
        let dn = RDDenoiseParams(chroma: SIMD4(dp.spatialSigma, dp.chromaTolerance, dp.lumaGuide, dp.upsampleBlend),
                                 luma: SIMD4(dp.nlmH, dp.nlmBlend, dp.sharpAmount, dp.coring),
                                 scale: SIMD4(RenderConstants.chromaLowSigmaScale, RenderConstants.lumaLowOverChromaLow, 0, 0),
                                 dims: SIMD4(Int32(w), Int32(h), Int32(lw), Int32(lh)))

        // Chroma.
        if rp.chromaStrength > 0.001 {
            var lowA: MTLTexture? = try tex(lw, lh, .rgba32Float)
            var lowB: MTLTexture? = try tex(lw, lh, .rgba32Float)
            try await pass("rd_chroma_down", width: lw, height: lh, textures: [work, lowA!], params: dn)
            for _ in 0..<DenoiseCPU.chromaPasses {
                try await pass("rd_chroma_bilateral", width: lw, height: lh, textures: [lowA!, lowB!], params: dn)
                swap(&lowA, &lowB)
            }
            let next = try tex(w, h, .rgba16Float)
            try await pass("rd_chroma_apply", width: w, height: h, textures: [work, lowA!, next], params: dn)
            work = next
            lowA = nil; lowB = nil
        }

        // Luma.
        if rp.lumaStrength > 0.001 || rp.sharpness > 0.001 {
            var yTex: MTLTexture? = try tex(w, h, .r32Float)
            try await pass("rd_extract_luma", width: w, height: h, textures: [work, yTex!], params: UInt32(0))
            if rp.lumaStrength > 0.001 {
                let y2 = try tex(w, h, .r32Float)
                try await pass("rd_luma_nlm", width: w, height: h, textures: [yTex!, work, y2], params: dn)
                yTex = y2
            }
            let next = try tex(w, h, .rgba16Float)
            try await pass("rd_luma_finish", width: w, height: h, textures: [work, yTex!, next], params: dn)
            work = next
            yTex = nil
        }

        // Tone planning on the CPU from a low-res luminance grid.
        let B = RenderConstants.toneBlock
        let tw = (w + B - 1) / B, th = (h + B - 1) / B
        let m = plan.camToP3
        let ky = DNGColor.p3Luma.map { Float($0) }
        let knee = 0.75 - 0.35 * rp.highlights
        var tp = RDToneParams(row0: SIMD4(m[0], m[1], m[2], 0), row1: SIMD4(m[3], m[4], m[5], 0), row2: SIMD4(m[6], m[7], m[8], 0),
                              luma: SIMD4(ky[0], ky[1], ky[2], 0), curve: SIMD4(knee, rp.sContrast, rp.dither, 0),
                              dims: SIMD4(Int32(w), Int32(h), Int32(tw), Int32(th)))
        let lowTex = try tex(tw, th, .r32Float)
        try await pass("rd_low_luma", width: tw, height: th, textures: [work, lowTex], params: tp)
        var low = FloatPlane(width: tw, height: th)
        low.data.withUnsafeMutableBytes {
            lowTex.getBytes($0.baseAddress!, bytesPerRow: tw * 4, from: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0)
        }
        let gain = TonePlanner.gainMap(low: low, params: rp)
        tp.curve.w = TonePlanner.blackPoint(low: low, floor: rp.blackFloor, lowKey: rp.lowKey)
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            print(String(format: "black point %.6f (floor %.6f) low-res luma p0.2 %.6f p50 %.6f", tp.curve.w, rp.blackFloor, LowLightCPU.percentile(low.data, 0.002), LowLightCPU.percentile(low.data, 0.5)))
        }
        let gainTex = try tex(tw, th, .r32Float)
        gain.data.withUnsafeBytes {
            gainTex.replace(region: MTLRegionMake2D(0, 0, tw, th), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: tw * 4)
        }

        // Tone + outputs.
        let toneTex = try tex(w, h, .rgba16Unorm)
        let linTex = try tex(w, h, .rgba16Unorm)
        try await pass("rd_tone", width: w, height: h, textures: [work, gainTex, toneTex, linTex], params: tp)
        let tone = PixelBuffer16(width: w, height: h), lin = PixelBuffer16(width: w, height: h)
        toneTex.getBytes(tone.pointer, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        linTex.getBytes(lin.pointer, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return (tone, lin)
    }
}
