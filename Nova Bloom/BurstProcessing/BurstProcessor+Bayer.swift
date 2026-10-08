//
//  BurstProcessor+Bayer.swift
//  Nova Bloom
//
//  App-side wrapper around `BayerPipeline`: resolves the burst's frames from Core Data, runs the
//  pipeline and records the outputs as ProcessedOutput rows.
//

import Foundation
import CoreImage
import CoreData

extension BurstProcessor {
    /// Loads sidecars next to the frames. Frames without a sidecar or raw plane (.cfa, or .lsb + DNG) are skipped.
    static func loadBayerFrames(from samples: [FrameSample]) -> [BayerBurstFrame] {
        BayerPipeline.loadFrames(samples: samples.map { ($0.index, $0.url) })
    }

    /// Returns nil when the burst has no usable Bayer frames (caller falls back to the legacy path).
    func processBayer(burst: BurstSession,
                      samples: [FrameSample],
                      settings: ProcessingSettings,
                      alignmentProvider: BayerAlignmentProvider?,
                      progress: ((BurstProcessingProgress) -> Void)?) async throws -> BurstProcessingResult? {
        let frames = Self.loadBayerFrames(from: samples)
        let directory = try Self.processedDirectory()
        guard let output = try await BayerPipeline.run(frames: frames, settings: settings,
                                                       calibration: NoiseCalibration.load(),
                                                       profiler: profiler, directory: directory,
                                                       alignmentProvider: alignmentProvider,
                                                       progress: progress) else { return nil }

        progress?(.message("Saving output", stage: .saving))
        if let stack = output.stack {
            // Decided before the rows are written so a kept raw burst says why in the output notes.
            let rawDecision = rawDeletionDecision(samples: samples, stack: stack, mergedDNG: output.mergedDNG, settings: settings)
            var stackNotes = output.notes
            if case .keep(let reason) = rawDecision, BurstStorage.deleteRawAfterProcessing {
                stackNotes += "; raw frames kept: \(reason)"
                NSLog("BurstProcessor: raw frames kept after processing: %@", reason)
            }
            try context.performAndWait {
                if let single = output.single {
                    let row = try ProcessedOutput.insert(in: context, previewURL: single.previewURL,
                                                         linearURL: single.linearURL,
                                                         toneMappedURL: single.toneMappedURL,
                                                         settings: settings, burst: burst)
                    row.notes = "Single-frame baseline (same renderer)"
                    try context.save()
                }
                let row = try ProcessedOutput.insert(in: context, previewURL: stack.previewURL,
                                                     linearURL: stack.linearURL,
                                                     toneMappedURL: stack.toneMappedURL,
                                                     settings: settings, burst: burst)
                row.notes = stackNotes
                try context.save()
            }
            // The camera-like last step: the stacked photo goes to the Photos library (Settings > Save to Photos).
            await PhotosExport.saveIfEnabled(url: stack.toneMappedURL)
            if rawDecision == .delete, let dir = samples.first?.url.deletingLastPathComponent() {
                // Every raw file of the burst goes, including frames that were not merged and orphans: the
                // burst cannot be reprocessed afterwards anyway (raw_removed.json), so leftovers only waste space.
                BurstStorage.deleteRawFrames(in: dir)
            }
            progress?(.message("Completed", stage: .completed))
            let shown = stack.previewURL ?? stack.toneMappedURL
            let ci = shown.flatMap { CIImage(contentsOf: $0, options: [.applyOrientationProperty: true]) } ?? CIImage.empty()
            return BurstProcessingResult(previewURL: stack.previewURL, linearOutputURL: stack.linearURL,
                                         toneMappedURL: stack.toneMappedURL, renderedCIImage: ci, settings: settings)
        }

        guard let half = output.halfRes else { return nil }
        try context.performAndWait {
            _ = try ProcessedOutput.insert(in: context, previewURL: half.previewURL, linearURL: half.linearURL,
                                           toneMappedURL: half.toneMappedURL, settings: settings, burst: burst)
        }
        progress?(.message("Completed", stage: .completed))
        let orientation = RawRenderer.orientation(ofImageAt: output.reference.dngURL)
        let ci = CIImage(cgImage: half.cgImage).oriented(forExifOrientation: orientation)
        return BurstProcessingResult(previewURL: half.previewURL, linearOutputURL: half.linearURL,
                                     toneMappedURL: half.toneMappedURL, renderedCIImage: ci, settings: settings)
    }

    /// "Free space after processing": once the rendered image (and the merged DNG, when requested) are
    /// on disk and recorded, deletes ALL of the burst's per-frame raw files (.dng/.lsb/.cfa). Kept: merged DNG,
    /// HEIC/TIFF/JPEG outputs, manifest.json, frame_NNN.json, motion.json, scene.json.
    private func rawDeletionDecision(samples: [FrameSample], stack: FullResRenderOutput, mergedDNG: URL?,
                                     settings: ProcessingSettings) -> RawDeletionDecision {
        let dir = samples.first?.url.deletingLastPathComponent()
        return BurstStorage.rawDeletionDecision(
            settingEnabled: BurstStorage.deleteRawAfterProcessing,
            directoryKnown: dir != nil,
            stillCapturing: dir.map { FrameStore.isCapturing(burstDirectory: $0) } ?? false,
            renderedImageConfirmed: BurstStorage.outputsConfirmed([stack.previewURL, stack.toneMappedURL]),
            mergedDNGRequired: settings.writeMergedDNG,
            mergedDNGConfirmed: BurstStorage.outputsConfirmed([mergedDNG]))
    }

    static func processedDirectory() throws -> URL {
        let dir = FrameStore.documents.appendingPathComponent("processed", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
