//
//  BurstProcessor.swift
//  Nova Bloom
//

import Foundation
import CoreData
import CoreImage
import UniformTypeIdentifiers

struct FrameSample: Identifiable {
    let id: UUID
    let index: Int
    let url: URL
    let iso: Double
    let exposure: Double
    let evBias: Double
    let role: String
    let isRaw: Bool
    let focusDistance: Double

    init(photo: CapturedPhoto) throws {
        guard let path = photo.fileURL else {
            throw NSError(domain: "BurstProcessor", code: -1, userInfo: [NSLocalizedDescriptionKey: "Missing file URL for photo \(photo.id?.uuidString ?? "")"])
        }
        
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: url.path) {
            self.url = url
        } else {
            // Fallback: Try to find in current Documents directory
            let filename = url.lastPathComponent
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let fallbackURL = docs.appendingPathComponent("captures", isDirectory: true).appendingPathComponent(filename)
            
            if FileManager.default.fileExists(atPath: fallbackURL.path) {
                self.url = fallbackURL
            } else {
                // Final attempt: check root documents
                let rootURL = docs.appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: rootURL.path) {
                    self.url = rootURL
                } else {
                    // Keep original URL so error messages are informative about the expected path
                    self.url = url
                }
            }
        }
        
        self.id = photo.id ?? UUID()
        self.index = Int(photo.sequenceIndex)
        self.iso = photo.iso
        self.exposure = photo.exposure
        self.evBias = photo.evBias
        self.role = photo.captureRole ?? "anchor"
        self.isRaw = photo.isRaw
        self.focusDistance = photo.focusDistance
    }
}

struct ExposureParams: Codable, Equatable {
    let exposureSeconds: Double
    let iso: Double
    let evBias: Double

    var radiometricScale: Double {
        max(1e-6, exposureSeconds * iso)
    }
}

struct VSTParameters: Codable, Equatable {
    let alpha: Double
    let beta: Double
}

struct RadiometricFrame {
    let sample: FrameSample
    let image: CIImage
    let mask: CIImage?
    let scaleFactor: Double
    let varianceGain: Double
    let vst: VSTParameters
}

struct AlignedFrame {
    let frame: RadiometricFrame
    let warpedImage: CIImage
    let confidenceMap: CIImage?
}

struct BurstProcessingResult {
    let previewURL: URL?
    let linearOutputURL: URL?
    let toneMappedURL: URL?
    let renderedCIImage: CIImage
    let settings: ProcessingSettings
}

final class BurstProcessor {
    private let context: NSManagedObjectContext
    private let normalizer: RadiometricNormalizer
    private let aligner: FrameAligner
    private let noiseModel: NoiseModel
    private let fusionEngine: BurstFusionEngine
    private let finisher: RawFinishingPipeline
    private let profiler = ProcessingProfiler()

    init(context: NSManagedObjectContext,
         normalizer: RadiometricNormalizer = RadiometricNormalizer(),
         aligner: FrameAligner = FrameAligner(),
         noiseModel: NoiseModel = NoiseModel(),
         fusionEngine: BurstFusionEngine = BurstFusionEngine(),
         finisher: RawFinishingPipeline = RawFinishingPipeline()) {
        self.context = context
        self.normalizer = normalizer
        self.aligner = aligner
        self.noiseModel = noiseModel
        self.fusionEngine = fusionEngine
        self.finisher = finisher
    }

    func process(burst: BurstSession,
                 settings: ProcessingSettings = .default,
                 progress: ((BurstProcessingProgress) -> Void)? = nil) async throws -> BurstProcessingResult {
        progress?(.message("Loading frames", stage: .loading))
        let samples = try profiler.measure(.load) {
            try loadSamples(from: burst, settings: settings)
        }
        guard !samples.isEmpty else {
            throw NSError(domain: "BurstProcessor", code: -2, userInfo: [NSLocalizedDescriptionKey: "Burst has no frames"])
        }

        // For now, use a robust single-frame baseline: develop the reference
        // frame with a high-quality RAW finishing pipeline. Multi-frame
        // normalization/alignment/fusion are kept in the project, but are
        // disabled until they are numerically tuned to avoid artifacts.
        let clampedReference = settings.referenceExposureIndex.clamped(max: samples.count - 1)
        let referenceSample = samples[clampedReference]
        progress?(.message("Preparing reference frame", stage: .normalizing(0.2)))

        guard let baseImage = CIImage(contentsOf: referenceSample.url,
                                      options: [.applyOrientationProperty: true]) else {
            throw NSError(domain: "BurstProcessor",
                          code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Unable to load reference image"])
        }

        progress?(.message("Finishing RAW", stage: .finishing))
        let result = try profiler.measure(.finish) {
            try finisher.finish(image: baseImage,
                                referenceSample: referenceSample,
                                settings: settings)
        }

        progress?(.message("Saving output", stage: .saving))
        try context.performAndWait {
            _ = try ProcessedOutput.insert(in: context,
                                           previewURL: result.previewURL,
                                           linearURL: result.linearOutputURL,
                                           toneMappedURL: result.toneMappedURL,
                                           settings: settings,
                                           burst: burst)
        }

        progress?(.message("Completed", stage: .completed))
        return result
    }

    private func loadSamples(from burst: BurstSession,
                             settings: ProcessingSettings) throws -> [FrameSample] {
        guard let set = burst.photos as? Set<CapturedPhoto> else { return [] }
        let sorted = set.sorted { $0.sequenceIndex < $1.sequenceIndex }
        let limited = sorted.prefix(settings.maxFrameCount)
        return try limited.map { try FrameSample(photo: $0) }
    }
}

private extension Int {
    func clamped(min: Int = 0, max: Int) -> Int {
        if self < min { return min }
        if self > max { return max }
        return self
    }
}

