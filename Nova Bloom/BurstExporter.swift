//
//  BurstExporter.swift
//  Nova Bloom
//

import Foundation
import UIKit
import CoreData

enum BurstExportError: LocalizedError {
    case missingFiles
    case unableToCreateFolder

    var errorDescription: String? {
        switch self {
        case .missingFiles:
            return "One or more burst files could not be located on disk (raw frames are removed after processing when \"Free space after processing\" is on)."
        case .unableToCreateFolder:
            return "Failed to create export folder."
        }
    }
}

struct BurstExporter {
    struct FrameRecord: Codable {
        let index: Int
        let filename: String
        let iso: Double
        let exposure: Double
        let evBias: Double
        let isRaw: Bool
        let focusDistance: Double
        let role: String
    }

    struct PlanRecord: Codable {
        let index: Int
        let evBias: Double
        let iso: Double
        let shutter: Double
        let role: String
    }

    struct Manifest: Codable {
        let burstID: UUID
        let timestamp: Date
        let deviceModel: String?
        let totalFrames: Int
        let highlightFrames: Int
        let highlightExposureBias: Double
        let manualISO: Double?
        let manualShutter: Double?
        let darkFrameFilename: String?
        let motionLogFilename: String?
        let frames: [FrameRecord]
        let exposurePlan: [PlanRecord]?
    }

    static func prepareFolder(for session: BurstSession,
                              in context: NSManagedObjectContext) async throws -> URL {
        let snapshot = try await context.perform {
            try makeSnapshot(for: session)
        }
        return try writeSnapshot(snapshot)
    }

    private struct BurstSnapshot {
        let id: UUID
        let timestamp: Date
        let deviceModel: String?
        let totalFrames: Int
        let highlightFrames: Int
        let highlightExposureBias: Double
        let manualISO: Double?
        let manualShutter: Double?
        let darkFrameURL: String?
        let motionLog: String?
        let captureMode: String?
        let notes: String?
        let evSchedule: String?
        let exposurePlanJSON: String?
        let frames: [FrameSnapshot]
        let plan: [PlanRecord]?
    }

    private struct FrameSnapshot {
        let index: Int
        let sourceURL: URL
        let iso: Double
        let exposure: Double
        let evBias: Double
        let isRaw: Bool
        let focusDistance: Double
        let role: String
        let timestamp: Date?
    }

    private struct ExportPlanSnapshot: Codable {
        let index: Int
        let evBias: Double
        let iso: Double
        let shutter: Double
        let role: String
    }

    private static func makeSnapshot(for session: BurstSession) throws -> BurstSnapshot {
        let set = (session.photos as? Set<CapturedPhoto>) ?? []
        let frames = set
            .sorted { $0.sequenceIndex < $1.sequenceIndex }
            .compactMap { photo -> FrameSnapshot? in
                guard let path = photo.fileURL, !path.isEmpty else { return nil }
                let url = FrameStore.resolve(path)
                let role = photo.captureRole ?? "anchor"
                return FrameSnapshot(index: Int(photo.sequenceIndex),
                                     sourceURL: url,
                                     iso: photo.iso,
                                     exposure: photo.exposure,
                                     evBias: photo.evBias,
                                     isRaw: photo.isRaw,
                                     focusDistance: photo.focusDistance,
                                     role: role,
                                     timestamp: photo.timestamp)
            }
        guard let burstID = session.id,
              let timestamp = session.timestamp else {
            throw BurstExportError.missingFiles
        }
        let planRecords: [PlanRecord]?
        if let planString = session.exposurePlan,
           let data = planString.data(using: .utf8) {
            planRecords = try? JSONDecoder().decode([ExportPlanSnapshot].self, from: data).map {
                PlanRecord(index: $0.index,
                           evBias: $0.evBias,
                           iso: $0.iso,
                           shutter: $0.shutter,
                           role: $0.role)
            }
        } else {
            planRecords = nil
        }
        return BurstSnapshot(id: burstID,
                             timestamp: timestamp,
                             deviceModel: session.deviceModel,
                             totalFrames: Int(session.totalFrames),
                             highlightFrames: Int(session.highlightFrames),
                             highlightExposureBias: session.highlightExposureBias,
                             manualISO: session.manualISO > 0 ? session.manualISO : nil,
                             manualShutter: session.manualShutter > 0 ? session.manualShutter : nil,
                             darkFrameURL: session.darkFrameURL,
                             motionLog: session.motionLog,
                             captureMode: session.captureMode,
                             notes: session.notes,
                             evSchedule: session.evSchedule,
                             exposurePlanJSON: session.exposurePlan,
                             frames: frames,
                             plan: planRecords)
    }

    private static func writeSnapshot(_ snapshot: BurstSnapshot) throws -> URL {
        let fm = FileManager.default
        // Exports are full copies of the burst (hundreds of MB): drop leftovers of earlier exports
        // and never leave a half-written folder behind.
        for name in (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? [] where name.hasPrefix("Burst-") {
            try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name))
        }
        let baseDir = fm.temporaryDirectory.appendingPathComponent("Burst-\(snapshot.id.uuidString)")
        do {
            return try writeSnapshot(snapshot, into: baseDir)
        } catch {
            try? fm.removeItem(at: baseDir)
            throw error
        }
    }

    private static func writeSnapshot(_ snapshot: BurstSnapshot, into baseDir: URL) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: baseDir.path) {
            try fm.removeItem(at: baseDir)
        }
        do {
            try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        } catch {
            throw BurstExportError.unableToCreateFolder
        }

        for frame in snapshot.frames {
            guard fm.fileExists(atPath: frame.sourceURL.path) else {
                throw BurstExportError.missingFiles
            }
            let ext = frame.sourceURL.pathExtension
            let filename = String(format: "frame_%03d.%@", frame.index, ext.isEmpty ? "dng" : ext)
            let destination = baseDir.appendingPathComponent(filename)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: frame.sourceURL, to: destination)

            // Raw plane (.cfa, or .lsb residual that completes the DNG) and per-frame JSON sidecar, when present.
            let base = frame.sourceURL.deletingPathExtension()
            let destBase = destination.deletingPathExtension()
            for sidecarExt in [RawFrameCodec.legacyExtension, RawFrameCodec.residualExtension, "json"] {
                let src = base.appendingPathExtension(sidecarExt)
                if fm.fileExists(atPath: src.path) {
                    let dst = destBase.appendingPathExtension(sidecarExt)
                    try? fm.removeItem(at: dst)
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }

        var darkFrameFilename: String?
        if let darkPath = snapshot.darkFrameURL {
            let source = FrameStore.resolve(darkPath)
            if fm.fileExists(atPath: source.path) {
                let ext = source.pathExtension.isEmpty ? "dng" : source.pathExtension
                let destination = baseDir.appendingPathComponent("dark_frame.\(ext)")
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.copyItem(at: source, to: destination)
                darkFrameFilename = destination.lastPathComponent
            }
        }

        var motionLogFilename: String?
        if let log = snapshot.motionLog,
           let data = log.data(using: .utf8) {
            let destination = baseDir.appendingPathComponent("motion_log.json")
            try data.write(to: destination)
            motionLogFilename = destination.lastPathComponent
        }

        let manifest = Manifest(burstID: snapshot.id,
                                timestamp: snapshot.timestamp,
                                deviceModel: snapshot.deviceModel,
                                totalFrames: snapshot.totalFrames,
                                highlightFrames: snapshot.highlightFrames,
                                highlightExposureBias: snapshot.highlightExposureBias,
                                manualISO: snapshot.manualISO,
                                manualShutter: snapshot.manualShutter,
                                darkFrameFilename: darkFrameFilename,
                                motionLogFilename: motionLogFilename,
                                frames: snapshot.frames.map { frame in
                                    FrameRecord(index: frame.index,
                                                filename: String(format: "frame_%03d.%@", frame.index, frame.sourceURL.pathExtension.isEmpty ? "dng" : frame.sourceURL.pathExtension),
                                                iso: frame.iso,
                                                exposure: frame.exposure,
                                                evBias: frame.evBias,
                                                isRaw: frame.isRaw,
                                                focusDistance: frame.focusDistance,
                                                role: frame.role)
                                },
                                exposurePlan: snapshot.plan)
        let manifestURL = baseDir.appendingPathComponent("manifest.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL)
        try appendCorpusFiles(snapshot, to: baseDir)
        return baseDir
    }

    // MARK: - Corpus export (index, scene.json, baselines, capture manifest)

    /// Row-level description of a burst, used by `BurstImporter` to recreate Core Data rows.
    struct ExportIndex: Codable {
        struct Photo: Codable {
            let index: Int
            let filename: String
            let iso: Double
            let exposure: Double
            let evBias: Double
            let isRaw: Bool
            let focusDistance: Double
            let role: String
            let timestamp: Date?
        }
        var version: Int = 1
        let burstID: UUID
        let timestamp: Date
        let deviceModel: String?
        let totalFrames: Int
        let highlightFrames: Int
        let highlightExposureBias: Double
        let manualISO: Double?
        let manualShutter: Double?
        let captureMode: String?
        let notes: String?
        let evSchedule: String?
        let exposurePlan: String?
        let motionLog: String?
        let photos: [Photo]
    }

    static let indexFilename = "export_index.json"

    private static func appendCorpusFiles(_ snapshot: BurstSnapshot, to baseDir: URL) throws {
        let fm = FileManager.default
        let burstDir = FrameStore.burstDirectory(id: snapshot.id)

        // Prefer the capture-side manifest.json / scene.json / motion.json when they exist.
        for name in ["manifest.json", "scene.json", "motion.json"] {
            let src = burstDir.appendingPathComponent(name)
            if fm.fileExists(atPath: src.path) {
                let dst = baseDir.appendingPathComponent(name)
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
            }
        }
        let baselines = SceneCorpus.baselinesDirectory(burstID: snapshot.id)
        if fm.fileExists(atPath: baselines.path) {
            let dst = baseDir.appendingPathComponent("baselines", isDirectory: true)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: baselines, to: dst)
        }

        let photos = snapshot.frames.map { frame -> ExportIndex.Photo in
            let ext = frame.sourceURL.pathExtension.isEmpty ? "dng" : frame.sourceURL.pathExtension
            return ExportIndex.Photo(index: frame.index,
                                     filename: String(format: "frame_%03d.%@", frame.index, ext),
                                     iso: frame.iso,
                                     exposure: frame.exposure,
                                     evBias: frame.evBias,
                                     isRaw: frame.isRaw,
                                     focusDistance: frame.focusDistance,
                                     role: frame.role,
                                     timestamp: frame.timestamp)
        }
        let index = ExportIndex(burstID: snapshot.id,
                                timestamp: snapshot.timestamp,
                                deviceModel: snapshot.deviceModel,
                                totalFrames: snapshot.totalFrames,
                                highlightFrames: snapshot.highlightFrames,
                                highlightExposureBias: snapshot.highlightExposureBias,
                                manualISO: snapshot.manualISO,
                                manualShutter: snapshot.manualShutter,
                                captureMode: snapshot.captureMode,
                                notes: snapshot.notes,
                                evSchedule: snapshot.evSchedule,
                                exposurePlan: snapshot.exposurePlanJSON,
                                motionLog: snapshot.motionLog,
                                photos: photos)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(index).write(to: baseDir.appendingPathComponent(indexFilename))
    }
}
