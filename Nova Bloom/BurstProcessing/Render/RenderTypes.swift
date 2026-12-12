//
//  RenderTypes.swift
//  Nova Bloom
//
//  Phase 6 shared types for the full-resolution renderer. Every stage exists twice: a pure-Swift
//  CPU reference (DemosaicCPU / DenoiseCPU / ToneCPU, used by the unit tests and as the fallback
//  when no Metal device exists) and a Metal kernel in RenderKernels.metal that mirrors it.
//
//  Pipeline (all linear until the last step)
//    merged CFA --analysis--> RenderPlan (black offsets, WB, exposure, camera->P3 matrix)
//    --demosaic (MHC, WB + exposure folded in)--> RGBA (a = per-pixel noise sigma of luma)
//    --chroma denoise (4x downsample, joint bilateral, joint-bilateral upsample)--> RGBA
//    --luma NLM + noise-cored unsharp--> RGBA
//    --low-res P3 luminance--> CPU local tone plan (base/detail gain map)
//    --camera->P3, local gain, highlight roll-off, S-curve, sRGB TRC, dither--> 16-bit P3 (+ linear)
//

import Foundation
import simd

/// Interleaved float image: r, g, b and a = sigma (noise standard deviation of luma, same units).
struct RGBAImage {
    var width: Int
    var height: Int
    var data: [Float]
    init(width: Int, height: Int) {
        self.width = width; self.height = height
        data = [Float](repeating: 0, count: width * height * 4)
    }
}

/// Single-channel float plane.
struct FloatPlane {
    var width: Int
    var height: Int
    var data: [Float]
    init(width: Int, height: Int, fill: Float = 0) {
        self.width = width; self.height = height
        data = [Float](repeating: fill, count: width * height)
    }
}

/// Measured noise relations of the MHC demosaic on white, per-site-independent mosaic noise
/// (see RenderTests: values are from `DemosaicNoiseCalibrationTests`, 4032x3024 synthetic run).
enum RenderConstants {
    /// sigma of the demosaiced luma Y = (R + 2G + B) / 4 divided by the rms mosaic sigma.
    static let lumaSigmaScale: Float = 0.697
    /// sigma of the 4x4-averaged chroma (R-Y, B-Y) divided by the demosaiced luma sigma.
    static let chromaLowSigmaScale: Float = 0.479
    /// sigma of the 4x4-averaged luma divided by sigma of the 4x4-averaged chroma.
    static let lumaLowOverChromaLow: Float = 0.7445
    /// Block size of the chroma low-resolution grid.
    static let chromaBlock = 4
    /// Block size of the tone-planning luminance grid.
    static let toneBlock = 8
    /// Black-point floor in multiples of the merged image's luma sigma (times the chroma-noise strength).
    static let blackFloorSigmas: Float = 0
}

/// Everything the per-pixel stages need, derived once from the merged mosaic by `RenderAnalysis`.
struct RenderPlan {
    var width: Int
    var height: Int
    var pattern: String
    /// Quad position index (y*2+x) of R, G1, G2, B.
    var pos: SIMD4<Int32> = SIMD4(0, 1, 2, 3)
    /// Per-site black-offset residual removed from the (already black-subtracted) samples: R, G1, G2, B.
    var offsets: SIMD4<Float> = .zero
    /// Per-site gain = white-balance gain * exposure gain.
    var gains: SIMD4<Float> = SIMD4(repeating: 1)
    /// White-balanced camera -> linear Display P3, row-major.
    var camToP3: [Float] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    var neutral: [Double] = [1, 1, 1]
    var temperature: Double = 6504
    var autoExposureGain: Double = 1
    var exposureGain: Double = 1
    var blackOffsets: [Double] = [0, 0, 0, 0]
    /// Median signal-to-noise ratio of the merged image (2x2-cell luma over its residual sigma) and the
    /// low-light strength 0...1 derived from it (`LowLight.strength`). 0 = normal scene, stage skipped.
    var snr: Double = 1000
    var lowLight: Float = 0
    /// Share of `lowLight` that comes from the SNR (pedestal removal and exposure boost scale with it); the rest is
    /// denoise-only (`LowLight.noiseStrength`: visible exposed noise on a scene that is not photon-free).
    var lowLightGrade: Float = 1
    /// Coarse chroma-noise strength 0...1 from the same SNR (`ChromaNoise.strength`).
    var chromaNoise: Float = 0
    /// Median 2x2-cell luma sigma of the merged image in exposed units (after the exposure gain).
    var noiseSigma: Double = 0
    /// Night-look weight 0...1 (`RenderAnalysis.lowKey`): lower exposure, no shadow lift, real black point, calmer sharpening.
    var lowKey: Float = 0
    /// 0...1: how much brighter than the base low-key target the exposure was set (`RenderAnalysis.plan`, exposure headroom).
    var exposureBoost: Float = 0

    /// Plan with identity colour handling (tests of individual stages).
    static func identity(width: Int, height: Int, pattern: String) -> RenderPlan {
        var p = RenderPlan(width: width, height: height, pattern: pattern)
        if let idx = CFALayout.positionIndices(pattern: pattern) {
            p.pos = SIMD4(Int32(idx[0]), Int32(idx[1]), Int32(idx[2]), Int32(idx[3]))
        }
        return p
    }
}

/// Look parameters derived from `ProcessingSettings`.
struct RenderParams {
    var chromaStrength: Float = 0.8
    var lumaStrength: Float = 0.5
    var sharpness: Float = 0.3
    var shadowLift: Float = 0.5
    var highlights: Float = 0.25
    /// Contrast of the final S-curve (0 = none); restrained so blacks stay dark.
    var sContrast: Float = 0.18
    /// Dither amplitude in output code units (0...1); about half a 10-bit step by default.
    var dither: Float = 0.5 / 1023
    /// Maximum lift of the darkest regions at shadowLift = 1, in stops.
    var maxShadowLiftEV: Float = 3.0
    /// Black point in exposed linear units, set from the image by the tone planner.
    var blackPoint: Float = 0
    /// Run the learned denoiser (LearnedDenoiser) before the classic stages, which then run lighter.
    var mlDenoise = false
    /// 0...1 share of the learned denoiser mixed with the classic path (1 = `mlDenoise` on: ML alone, then light classic stages;
    /// in between: ML blended with the unfiltered image, classic stages at an interpolated strength). See `applyLowKey`.
    var mlMix: Float = 0
    /// Low-light stage strength (0 = off; from the image's SNR, see LowLight) and the user's exposure compensation (stops).
    var lowLight: Float = 0
    var lowLightGrade: Float = 1
    var exposureEV: Float = 0
    /// Coarse chroma-noise stage strength (0 = off; see ChromaNoise).
    var chromaNoise: Float = 0
    /// Over-shrink factor of the coarse chroma stage (`ChromaNoiseCPU.overshrink`, more at low-light strength).
    var chromaOvershrink: Float = ChromaNoiseCPU.overshrink
    /// Noise floor in exposed linear units; the tone black point is at least this (0 = off, see TonePlanner.blackPoint).
    var blackFloor: Float = 0
    /// Night-look weight 0...1 (`RenderPlan.lowKey`), see `applyLowKey`.
    var lowKey: Float = 0
    /// `RenderPlan.exposureBoost`: the learned denoiser takes the whole image and the classic luma pass stays at full strength.
    var exposureBoost: Float = 0
    /// Learned-denoiser share at full low key when the user did not enable it (partial: full ML looks painterly on flat walls).
    static let lowKeyMLMix: Float = 0.7

    init() {}

    /// Low-key night look, blended in by `k` (0 = untouched, so bright scenes are bit-identical): no shadow lift,
    /// harder S-curve, calmer sharpening (grain is not crunchy), stronger classic luma / chroma denoise and a
    /// real black point (`TonePlanner.blackPoint`).
    mutating func applyLowKey(_ k: Float) {
        guard k > 0.001 else { return }
        lowKey = k
        shadowLift *= 1 - k
        sContrast += (0.6 - sContrast) * k * (sContrast < 0.6 ? 1 : 0)
        sharpness *= 1 - 0.5 * k
        lumaStrength += (max(lumaStrength, 0.8) - lumaStrength) * k
        chromaStrength += (max(chromaStrength, 1.0) - chromaStrength) * k
        mlMix = max(mlMix, RenderParams.lowKeyMLMix * k)
    }
    init(settings: ProcessingSettings) {
        chromaStrength = Float(min(max(settings.chromaDenoise, 0), 1))
        lumaStrength = Float(min(max(settings.lumaDenoise, 0), 1))
        sharpness = Float(min(max(settings.sharpness, 0), 1))
        shadowLift = Float(min(max(settings.shadowLift, 0), 1))
        highlights = Float(min(max(settings.toneMapHighlights, 0), 0.8))
        sContrast = Float(0.6 * min(max(settings.contrast, 0), 1))
        mlDenoise = settings.mlDenoise
        mlMix = settings.mlDenoise ? 1 : 0
        exposureEV = Float(settings.toneMapExposure)
    }
}

/// 16-bit RGBA (alpha = 65535) pixel buffer owned by malloc so image creation needs no copy.
final class PixelBuffer16 {
    let width: Int
    let height: Int
    let pointer: UnsafeMutablePointer<UInt16>
    var count: Int { width * height * 4 }
    var bytesPerRow: Int { width * 8 }

    init(width: Int, height: Int) {
        self.width = width; self.height = height
        pointer = UnsafeMutablePointer<UInt16>.allocate(capacity: width * height * 4)
        pointer.initialize(repeating: 0, count: width * height * 4)
    }
    deinit { pointer.deallocate() }
    var buffer: UnsafeMutableBufferPointer<UInt16> { UnsafeMutableBufferPointer(start: pointer, count: count) }
}

/// Output of the rendering stages before file writing.
struct RenderedImages {
    var width: Int
    var height: Int
    /// Display P3 (sRGB transfer), 16 bits per channel, RGBA.
    var tone: PixelBuffer16
    /// Linear Display P3 after exposure gain, no local tone / curve, 16 bits per channel, clamped 0...1.
    var linear: PixelBuffer16
    var plan: RenderPlan
}
