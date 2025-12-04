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


