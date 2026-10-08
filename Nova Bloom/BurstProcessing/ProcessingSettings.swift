//
//  ProcessingSettings.swift
//  Nova Bloom
//

import Foundation

struct ProcessingSettings: Codable, Equatable {
    enum OutputFormat: String, Codable, CaseIterable, Identifiable {
        case heif
        case tiff
        case dng

        var id: String { rawValue }

        var fileExtension: String {
            switch self {
            case .heif: return "heic"
            case .tiff: return "tiff"
            case .dng: return "dng"
            }
        }
    }

    var enableVST: Bool = true
    var referenceExposureIndex: Int = 0
    var maxFrameCount: Int = 12
    var enableLocalAlignment: Bool = true
    var enableIMUSeed: Bool = true
    var denoiseStrength: Double = 0.55
    var motionRejectionThreshold: Double = 0.12
        var toneMapExposure: Double = 0.0
        var toneMapHighlights: Double = 0.25
        var toneMapShadows: Double = 0.15
        var toneCurve: ToneCurve = .linear
    var outputFormat: OutputFormat = .heif
    /// Writes intermediate images (decoded reference, ...) under captures/<burst>/debug/.
    var debugDumps: Bool = false
    /// Sensor-domain Bayer decode + inverse-variance merge (needs .cfa frames); falls back to the
    /// Apple-developed single frame for legacy bursts when false or unavailable.
    var useBayerMerge: Bool = true
    /// Tile-align frames (Bayer-luma pyramid, gyro-seeded) before merging; off = static/tripod identity merge.
    var alignFrames: Bool = true
    /// Merge and render at full resolution (merged CFA + own demosaic) instead of the half-res preview path.
    var fullResolution: Bool = true
    /// Motion robustness k: a pixel differing from the reference by more than k sigma is down-weighted.
    var motionRobustness: Double = 3.0
    /// Also writes a single-frame (reference only) render through the same renderer for A/B comparison.
    var writeSingleFrameBaseline: Bool = false
    /// Residual chroma noise suppression 0...1.
    var chromaDenoise: Double = 0.8
    /// Residual luma noise suppression 0...1 (edge-aware).
    var lumaDenoise: Double = 0.5
    /// Luma sharpening 0...1, applied after denoise.
    var sharpness: Double = 0.3
    /// Shadow lift for the synthetic-exposure tone mapping 0...1.
    var shadowLift: Double = 0.15
    /// Adds the rendered image to the Photos library (add-only access).
    var saveToPhotos: Bool = false
    /// Detects pixels that stay far above all same-colour neighbours across the burst and repairs them.
    var removeHotPixels: Bool = true
    /// Reads the black pedestal from the burst itself and lowers the calibration / DNG level when the data proves it too high.
    var dataBlackLevel: Bool = true
    /// Writes the merged mosaic as a DNG next to the rendered output (editable in Photos/Lightroom).
    var writeMergedDNG: Bool = true
    /// Which renderer develops the merged mosaic.
    var renderEngine: RenderEngine = .nova
    /// Experimental handheld multi-frame super-resolution (needs sub-pixel motion between frames).
    var superResolution: Bool = false
    /// Experimental learned denoiser on the rendered image (only when a model is bundled).
    var mlDenoise: Bool = false
    /// Automatic multi-scale denoise + exposure for scenes whose merged SNR is far below 1 (see Render/LowLight.swift).
    var lowLightDenoise: Bool = true

    /// Share of a warm (low colour temperature) illuminant's colour kept after white balance, 0...1.
    var warmth: Double = 0.5

    /// Final S-curve contrast 0...1 (0.3 = the original restrained curve).
    var contrast: Double = 0.9

    enum RenderEngine: String, Codable, CaseIterable, Identifiable {
        /// Nova Bloom's own demosaic / colour / denoise / tone pipeline.
        case nova
        /// Apple's raw engine (CIRAWFilter) developing the merged DNG.
        case apple

        var id: String { rawValue }
    }

    enum ToneCurve: String, Codable, CaseIterable, Identifiable {
        case filmic
        case reinhard
        case linear

        var id: String { rawValue }
    }

    static let `default` = ProcessingSettings()

    enum CodingKeys: String, CodingKey {
        case enableVST
        case referenceExposureIndex
        case maxFrameCount
        case enableLocalAlignment
        case enableIMUSeed
        case denoiseStrength
        case motionRejectionThreshold
        case toneMapExposure
        case toneMapHighlights
        case toneMapShadows
        case toneCurve
        case outputFormat
        case debugDumps
        case useBayerMerge
        case alignFrames
        case fullResolution
        case motionRobustness
        case writeSingleFrameBaseline
        case chromaDenoise
        case lumaDenoise
        case sharpness
        case shadowLift
        case saveToPhotos
        case removeHotPixels
        case dataBlackLevel
        case writeMergedDNG
        case renderEngine
        case superResolution
        case mlDenoise
        case lowLightDenoise
        case warmth
        case contrast
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enableVST = try container.decodeIfPresent(Bool.self, forKey: .enableVST) ?? true
        referenceExposureIndex = try container.decodeIfPresent(Int.self, forKey: .referenceExposureIndex) ?? 0
        maxFrameCount = try container.decodeIfPresent(Int.self, forKey: .maxFrameCount) ?? 12
        enableLocalAlignment = try container.decodeIfPresent(Bool.self, forKey: .enableLocalAlignment) ?? true
        enableIMUSeed = try container.decodeIfPresent(Bool.self, forKey: .enableIMUSeed) ?? true
        denoiseStrength = try container.decodeIfPresent(Double.self, forKey: .denoiseStrength) ?? 0.55
        motionRejectionThreshold = try container.decodeIfPresent(Double.self, forKey: .motionRejectionThreshold) ?? 0.12
        toneMapExposure = try container.decodeIfPresent(Double.self, forKey: .toneMapExposure) ?? 0.0
        toneMapHighlights = try container.decodeIfPresent(Double.self, forKey: .toneMapHighlights) ?? 0.35
        toneMapShadows = try container.decodeIfPresent(Double.self, forKey: .toneMapShadows) ?? 0.2
        toneCurve = try container.decodeIfPresent(ToneCurve.self, forKey: .toneCurve) ?? .filmic
        outputFormat = try container.decodeIfPresent(OutputFormat.self, forKey: .outputFormat) ?? .heif
        debugDumps = try container.decodeIfPresent(Bool.self, forKey: .debugDumps) ?? false
        useBayerMerge = try container.decodeIfPresent(Bool.self, forKey: .useBayerMerge) ?? true
        alignFrames = try container.decodeIfPresent(Bool.self, forKey: .alignFrames) ?? true
        fullResolution = try container.decodeIfPresent(Bool.self, forKey: .fullResolution) ?? true
        motionRobustness = try container.decodeIfPresent(Double.self, forKey: .motionRobustness) ?? 3.0
        writeSingleFrameBaseline = try container.decodeIfPresent(Bool.self, forKey: .writeSingleFrameBaseline) ?? false
        chromaDenoise = try container.decodeIfPresent(Double.self, forKey: .chromaDenoise) ?? 0.8
        lumaDenoise = try container.decodeIfPresent(Double.self, forKey: .lumaDenoise) ?? 0.5
        sharpness = try container.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0.3
        shadowLift = try container.decodeIfPresent(Double.self, forKey: .shadowLift) ?? 0.15
        saveToPhotos = try container.decodeIfPresent(Bool.self, forKey: .saveToPhotos) ?? false
        removeHotPixels = try container.decodeIfPresent(Bool.self, forKey: .removeHotPixels) ?? true
        dataBlackLevel = try container.decodeIfPresent(Bool.self, forKey: .dataBlackLevel) ?? true
        writeMergedDNG = try container.decodeIfPresent(Bool.self, forKey: .writeMergedDNG) ?? true
        renderEngine = try container.decodeIfPresent(RenderEngine.self, forKey: .renderEngine) ?? .nova
        superResolution = try container.decodeIfPresent(Bool.self, forKey: .superResolution) ?? false
        mlDenoise = try container.decodeIfPresent(Bool.self, forKey: .mlDenoise) ?? false
        lowLightDenoise = try container.decodeIfPresent(Bool.self, forKey: .lowLightDenoise) ?? true
        warmth = try container.decodeIfPresent(Double.self, forKey: .warmth) ?? 0.5
        contrast = try container.decodeIfPresent(Double.self, forKey: .contrast) ?? 0.9
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enableVST, forKey: .enableVST)
        try container.encode(referenceExposureIndex, forKey: .referenceExposureIndex)
        try container.encode(maxFrameCount, forKey: .maxFrameCount)
        try container.encode(enableLocalAlignment, forKey: .enableLocalAlignment)
        try container.encode(enableIMUSeed, forKey: .enableIMUSeed)
        try container.encode(denoiseStrength, forKey: .denoiseStrength)
        try container.encode(motionRejectionThreshold, forKey: .motionRejectionThreshold)
        try container.encode(toneMapExposure, forKey: .toneMapExposure)
        try container.encode(toneMapHighlights, forKey: .toneMapHighlights)
        try container.encode(toneMapShadows, forKey: .toneMapShadows)
        try container.encode(toneCurve, forKey: .toneCurve)
        try container.encode(outputFormat, forKey: .outputFormat)
        try container.encode(debugDumps, forKey: .debugDumps)
        try container.encode(useBayerMerge, forKey: .useBayerMerge)
        try container.encode(alignFrames, forKey: .alignFrames)
        try container.encode(fullResolution, forKey: .fullResolution)
        try container.encode(motionRobustness, forKey: .motionRobustness)
        try container.encode(writeSingleFrameBaseline, forKey: .writeSingleFrameBaseline)
        try container.encode(chromaDenoise, forKey: .chromaDenoise)
        try container.encode(lumaDenoise, forKey: .lumaDenoise)
        try container.encode(sharpness, forKey: .sharpness)
        try container.encode(shadowLift, forKey: .shadowLift)
        try container.encode(saveToPhotos, forKey: .saveToPhotos)
        try container.encode(removeHotPixels, forKey: .removeHotPixels)
        try container.encode(dataBlackLevel, forKey: .dataBlackLevel)
        try container.encode(writeMergedDNG, forKey: .writeMergedDNG)
        try container.encode(renderEngine, forKey: .renderEngine)
        try container.encode(superResolution, forKey: .superResolution)
        try container.encode(mlDenoise, forKey: .mlDenoise)
        try container.encode(lowLightDenoise, forKey: .lowLightDenoise)
        try container.encode(warmth, forKey: .warmth)
        try container.encode(contrast, forKey: .contrast)
    }
}

struct BurstProcessingProgress: Equatable {
    enum Stage: Equatable {
        case idle
        case loading
        case normalizing(Double)
        case aligning(Double)
        case denoising(Double)
        case fusing(Double)
        case finishing
        case saving
        case completed
    }

    let stage: Stage
    let message: String

    static func message(_ text: String, stage: Stage) -> BurstProcessingProgress {
        BurstProcessingProgress(stage: stage, message: text)
    }
}


