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
        
        self.url = FrameStore.resolve(path)
        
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

struct BurstProcessingResult {
    let previewURL: URL?
    let linearOutputURL: URL?
    let toneMappedURL: URL?
    let renderedCIImage: CIImage
    let settings: ProcessingSettings
}

final class BurstProcessor {
    let context: NSManagedObjectContext
    private let finisher: RawFinishingPipeline
    let profiler = ProcessingProfiler()

    /// Optional per-frame alignment (Phase 4). Called with the frame's position in the used
    /// sequence and its info; nil result = identity alignment. Not called for the reference frame.
    var alignmentProvider: BayerAlignmentProvider?

    init(context: NSManagedObjectContext,
         finisher: RawFinishingPipeline = RawFinishingPipeline()) {
        self.context = context
        self.finisher = finisher
    }

    func process(burst: BurstSession,
                 settings: ProcessingSettings = .default,
                 alignmentProvider: BayerAlignmentProvider? = nil,
                 progress: ((BurstProcessingProgress) -> Void)? = nil) async throws -> BurstProcessingResult {
        // A burst that is still capturing/saving has half-written frames and a growing frame list:
        // wait for its save group to finish (FrameStore.activeBursts) before reading anything.
        if let id = burst.id, FrameStore.isCapturing(burstID: id) {
            progress?(.message("Waiting for the burst to finish saving", stage: .loading))
            try await FrameStore.waitUntilSaved(burstID: id)
            context.refreshAllObjects()
        }
        progress?(.message("Loading frames", stage: .loading))
        let samples = try profiler.measure(.load) {
            try loadSamples(from: burst, settings: settings)
        }
        guard !samples.isEmpty else {
            throw NSError(domain: "BurstProcessor", code: -2, userInfo: [NSLocalizedDescriptionKey: "Burst has no frames"])
        }

        if let dir = samples.first?.url.deletingLastPathComponent(), BurstStorage.rawFramesRemoved(in: dir),
           !FileManager.default.fileExists(atPath: samples[0].url.path) {
            throw NSError(domain: "BurstProcessor", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "The raw frames of this burst were deleted to free space, so it cannot be processed again."])
        }

        // Sensor-domain path: own decode + robust inverse-variance stack + own render. Returns nil
        // for legacy bursts without .cfa frames (or when disabled), which use the path below.
        if settings.useBayerMerge,
           let result = try await processBayer(burst: burst,
                                               samples: samples,
                                               settings: settings,
                                               alignmentProvider: alignmentProvider ?? self.alignmentProvider,
                                               progress: progress) {
            return result
        }

        // Legacy path (bursts without .cfa frames): single-frame baseline, developing the
        // reference frame with the RAW finishing pipeline.
        let clampedReference = settings.referenceExposureIndex.clamped(max: samples.count - 1)
        let referenceSample = samples[clampedReference]
        progress?(.message("Preparing reference frame", stage: .normalizing(0.2)))

        guard let baseImage = CIImage(contentsOf: referenceSample.url,
                                      options: [.applyOrientationProperty: true]) else {
            throw NSError(domain: "BurstProcessor",
                          code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Unable to load reference image"])
        }

        if settings.debugDumps {
            finisher.writeDebugDump(baseImage, named: "decoded_reference", burstID: burst.id)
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
        // The Bayer merge streams every frame (one mmap'd .cfa at a time), so it merges the whole burst:
        // a 48-60 frame tripod night burst must not be cut to `maxFrameCount`. The limit only applies to
        // the legacy single-frame path, which uses just the reference frame anyway.
        let limited = settings.useBayerMerge ? sorted[...] : sorted.prefix(settings.maxFrameCount)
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

