//
//  BurstImporter.swift
//  Nova Bloom
//
//  Re-imports a folder produced by `BurstExporter` (export_index.json + frames,
//  scene.json, baselines/) as a BurstSession with CapturedPhoto rows.
//

import Foundation
import CoreData

enum BurstImportError: LocalizedError {
    case notABurstFolder
    case noFrames

    var errorDescription: String? {
        switch self {
        case .notABurstFolder: return "The selected folder is not an exported Nova Bloom burst."
        case .noFrames: return "The exported burst contains no frame files."
        }
    }
}

enum BurstImporter {
    /// Imports an exported burst folder. If a burst with the same id already exists,
    /// the import gets a fresh id so nothing is overwritten.
    @discardableResult
    static func importBurst(from folder: URL,
                            in context: NSManagedObjectContext) throws -> BurstSession {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let indexURL = folder.appendingPathComponent(BurstExporter.indexFilename)
        let index = try loadIndex(folder: folder, indexURL: indexURL)
        guard !index.photos.isEmpty else { throw BurstImportError.noFrames }

        let existing: Bool = try context.performAndWait {
            let req = NSFetchRequest<BurstSession>(entityName: "BurstSession")
            req.predicate = NSPredicate(format: "id == %@", index.burstID as CVarArg)
            req.fetchLimit = 1
            return try context.count(for: req) > 0
        }
        let newID = existing ? UUID() : index.burstID
        let destDir = FrameStore.burstDirectory(id: newID)
        FrameStore.ensureDirectory(FrameStore.capturesRoot)
        if fm.fileExists(atPath: destDir.path) { try fm.removeItem(at: destDir) }
        try fm.copyItem(at: folder, to: destDir)

        return try context.performAndWait {
            let burst = BurstSession(context: context)
            burst.id = newID
            burst.timestamp = index.timestamp
            burst.deviceModel = index.deviceModel
            burst.totalFrames = Int32(index.totalFrames)
            burst.highlightFrames = Int32(index.highlightFrames)
            burst.highlightExposureBias = index.highlightExposureBias
            if let iso = index.manualISO { burst.manualISO = iso }
            if let shutter = index.manualShutter { burst.manualShutter = shutter }
            burst.captureMode = index.captureMode
            burst.notes = index.notes
            burst.evSchedule = index.evSchedule
            burst.exposurePlan = index.exposurePlan
            burst.motionLog = index.motionLog

            for p in index.photos {
                let file = destDir.appendingPathComponent(p.filename)
                guard fm.fileExists(atPath: file.path) else { continue }
                let photo = CapturedPhoto(context: context)
                photo.id = UUID()
                photo.sequenceIndex = Int32(p.index)
                photo.fileURL = FrameStore.relativePath(for: file)
                photo.iso = p.iso
                photo.exposure = p.exposure
                photo.evBias = p.evBias
                photo.isRaw = p.isRaw
                photo.focusDistance = p.focusDistance
                photo.captureRole = p.role
                photo.timestamp = p.timestamp ?? index.timestamp
                photo.burst = burst
            }
            if (burst.photos?.count ?? 0) == 0 {
                context.delete(burst)
                try? fm.removeItem(at: destDir)
                throw BurstImportError.noFrames
            }
            try context.save()
            return burst
        }
    }

    private static func loadIndex(folder: URL, indexURL: URL) throws -> BurstExporter.ExportIndex {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: indexURL),
           let index = try? decoder.decode(BurstExporter.ExportIndex.self, from: data) {
            return index
        }
        throw BurstImportError.notABurstFolder
    }
}
