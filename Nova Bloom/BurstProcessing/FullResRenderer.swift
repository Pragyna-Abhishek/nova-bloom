//
//  FullResRenderer.swift
//  Nova Bloom
//
//  Phase 6 entry point: merged full-resolution CFA -> demosaic -> colour/WB -> denoise -> tone ->
//  16-bit Display P3 HEIC/JPEG/TIFF (+ optional Photos). Stages live in Render/.
//

import Foundation

enum FullResRenderer {
    /// Synchronous entry point (signature fixed by the merge). Uses Metal when possible by bridging to
    /// the async path from a background thread; on the main thread (where waiting would deadlock the
    /// app-active check) it renders on the CPU. Prefer `renderAsync` from async code.
    static func render(merged: MergedCFA,
                       info: BayerFrameInfo,
                       settings: ProcessingSettings,
                       orientation: Int32,
                       directory: URL,
                       label: String) throws -> FullResRenderOutput {
        if Thread.isMainThread || MetalContext.shared == nil {
            return try renderCPU(merged: merged, info: info, settings: settings, orientation: orientation,
                                 directory: directory, label: label)
        }
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                box.result = .success(try await renderAsync(merged: merged, info: info, settings: settings,
                                                            orientation: orientation, directory: directory, label: label))
            } catch { box.result = .failure(error) }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.result!.get()
    }

    private final class ResultBox: @unchecked Sendable { var result: Result<FullResRenderOutput, Error>? }

    static func renderAsync(merged: MergedCFA,
                            info: BayerFrameInfo,
                            settings: ProcessingSettings,
                            orientation: Int32,
                            directory: URL,
                            label: String,
                            superRes: SuperResResult? = nil) async throws -> FullResRenderOutput {
        let (plan, params) = try prepare(merged: merged, info: info, settings: settings)
        let merged = despeckled(merged, plan: plan)
        var images: RenderedImages?
        if let ctx = MetalContext.shared {
            do {
                let out = try await MetalRenderer(context: ctx).render(samples: merged.samples, variance: merged.variance,
                                                                         plan: plan, params: params, superRes: superRes)
                images = RenderedImages(width: plan.width, height: plan.height, tone: out.tone, linear: out.linear, plan: plan)
            } catch {
                if AppActivity.isGPUNotPermitted(error) || error is CancellationError { throw error }
                images = nil     // fall back to the CPU reference
            }
        }
        if images == nil {
            images = RenderPipelineCPU.render(samples: merged.samples, variance: merged.variance, plan: plan, params: params,
                                              superRes: superRes?.planes())
        }
        return try finalize(images!, settings: settings, orientation: orientation, directory: directory, label: label)
    }

    static func renderCPU(merged: MergedCFA, info: BayerFrameInfo, settings: ProcessingSettings,
                          orientation: Int32, directory: URL, label: String) throws -> FullResRenderOutput {
        let (plan, params) = try prepare(merged: merged, info: info, settings: settings)
        let merged = despeckled(merged, plan: plan)
        let images = RenderPipelineCPU.render(samples: merged.samples, variance: merged.variance, plan: plan, params: params)
        return try finalize(images, settings: settings, orientation: orientation, directory: directory, label: label)
    }

    /// Night look only (`plan.lowKey` > 0): bright scenes are untouched.
    private static func despeckled(_ merged: MergedCFA, plan: RenderPlan) -> MergedCFA {
        guard plan.lowKey > 0.001, ProcessInfo.processInfo.environment["NOVA_NO_SPECK"] == nil else { return merged }
        let r = SpeckFilter.apply(samples: merged.samples, variance: merged.variance, width: merged.width, height: merged.height)
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil { print("speck filter: replaced \(r.replaced) samples") }
        var m = merged
        m.samples = r.samples
        return m
    }

    private static func prepare(merged: MergedCFA, info: BayerFrameInfo,
                                settings: ProcessingSettings) throws -> (RenderPlan, RenderParams) {
        guard let plan = RenderAnalysis.plan(samples: merged.samples, variance: merged.variance,
                                             width: merged.width, height: merged.height, pattern: merged.pattern,
                                             asShotNeutral: info.asShotNeutral,
                                             colorMatrix1: info.colorMatrix1, colorMatrix2: info.colorMatrix2,
                                             settings: settings) else {
            throw NSError(domain: "FullResRenderer", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid merged mosaic (pattern \(merged.pattern), \(merged.width)x\(merged.height))"])
        }
        if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
            print(String(format: "render plan: asShot %@ -> neutral %@ (%.0f K), offsets %@, auto gain %.1f, gain %.1f, snr %.3f, lowLight %.2f",
                         info.asShotNeutral.map { String(format: "%.4f", $0) }.joined(separator: ","),
                         plan.neutral.map { String(format: "%.4f", $0) }.joined(separator: ","), plan.temperature,
                         plan.blackOffsets.map { String(format: "%.5f", $0) }.joined(separator: ","),
                         plan.autoExposureGain, plan.exposureGain, plan.snr, plan.lowLight))
        }
        var params = RenderParams(settings: settings)
        params.lowLight = settings.lowLightDenoise ? plan.lowLight : 0
        params.lowLightGrade = plan.lowLightGrade
        if let f = ProcessInfo.processInfo.environment["NOVA_FORCE_LOWLIGHT"], let v = Float(f) { params.lowLight = v }   // debug
        // Scaled by the user's chroma-denoise setting (full at the default 0.8). Not reduced by the low-light
        // stage: that stage only averages 8x8 blocks, the 10-60 px colour blotches of a merged dark stack
        // survive it (chroma blotch std 1.8 vs 1.1 for the stock Night shot of the same scene), so the coarse
        // stage also runs at full strength there, and shrinks harder as the low-light strength grows.
        params.chromaNoise = plan.chromaNoise * min(params.chromaStrength / 0.8, 1)
        params.chromaOvershrink = ChromaNoiseCPU.overshrink + ChromaNoiseCPU.lowLightOvershrink * max(params.lowLight, plan.lowKey)
        params.applyLowKey(plan.lowKey)
        params.exposureBoost = plan.exposureBoost
        params.mlMix = max(params.mlMix, plan.exposureBoost)
        // Photon-starved: the learned denoiser takes a larger share (0.7 -> 0.9 at low-light strength 1); the classic
        // luma stages left a crust of 3-10 px grain (high-pass luma std 1.0 vs 0.65 with the learned denoiser).
        params.mlMix = max(params.mlMix, (RenderParams.lowKeyMLMix + 0.2 * params.lowLight) * plan.lowKey * (params.lowLight > 0 ? 1 : 0))
        params.blackFloor = Float(plan.noiseSigma) * plan.chromaNoise * RenderConstants.blackFloorSigmas
        return (plan, params)
    }

    private static func finalize(_ images: RenderedImages, settings: ProcessingSettings, orientation: Int32,
                                 directory: URL, label: String) throws -> FullResRenderOutput {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = try OutputWriter.writeAll(images, settings: settings, orientation: orientation,
                                               directory: directory, label: label)
        // Saving to Photos is the app's job (BurstProcessor+Bayer, `PhotosExport`), not the renderer's.
        return output
    }
}

/// CPU reference of the whole chain (also the fallback without Metal).
enum RenderPipelineCPU {
    static func render(samples: [Float], variance: [Float], plan: RenderPlan, params: RenderParams,
                       superRes: SRPlanes? = nil) -> RenderedImages {
        var demosaiced = DemosaicCPU.run(samples: samples, variance: variance, plan: plan)
        if let superRes { SuperResolution.blend(&demosaiced, with: superRes, plan: plan) }
        if params.lowLight > 0.001 { demosaiced = LowLightCPU.run(demosaiced, strength: params.lowLight, grade: params.lowLightGrade, exposureCompensation: params.exposureEV) }
        if params.chromaNoise > 0.001 { demosaiced = ChromaNoiseCPU.run(demosaiced, strength: params.chromaNoise, overshrink: params.chromaOvershrink) }
        let denoised = DenoiseCPU.denoise(demosaiced, params: params)
        let low = TonePlanner.lowLuma(denoised, matrix: plan.camToP3)
        let gain = TonePlanner.gainMap(low: low, params: params)
        var params = params
        params.blackPoint = TonePlanner.blackPoint(low: low, floor: params.blackFloor, lowKey: params.lowKey)
        let tone = PixelBuffer16(width: plan.width, height: plan.height)
        let lin = PixelBuffer16(width: plan.width, height: plan.height)
        TonePlanner.apply(denoised, matrix: plan.camToP3, gainMap: gain, params: params, tone: tone, linear: lin)
        return RenderedImages(width: plan.width, height: plan.height, tone: tone, linear: lin, plan: plan)
    }
}
