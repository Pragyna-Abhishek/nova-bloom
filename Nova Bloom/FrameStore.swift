//
//  FrameStore.swift
//  Nova Bloom
//
//  Disk layout and path handling for captured bursts.
//
//  Documents/captures/<burst-uuid>/
//      manifest.json        capture manifest (plan vs. actual, per-frame diagnostics)
//      scene.json           user-editable scene metadata (name, lux, tripod, ...)
//      motion.json          gyro/attitude samples
//      frame_000.dng        archival DNG
//      frame_000.cfa        raw Bayer plane, 16-bit little endian, tightly packed
//      frame_000.json       per-frame sidecar
//
//  Core Data stores paths *relative to Documents* because the sandbox container
//  path changes between installs. Legacy absolute paths are still resolved.
//

import Foundation
import CoreData

enum FrameStore {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }

    static var capturesRoot: URL {
        documents.appendingPathComponent("captures", isDirectory: true)
    }

    static func burstDirectory(id: UUID) -> URL {
        capturesRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func frameBaseName(index: Int) -> String {
        String(format: "frame_%03d", index)
    }

    @discardableResult
    static func ensureDirectory(_ url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Paths

    /// Path relative to Documents, suitable for persisting.
    static func relativePath(for url: URL) -> String {
        let docs = documents.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(docs + "/") {
            return String(path.dropFirst(docs.count + 1))
        }
        return path
    }

    /// Resolves a stored path (relative, or legacy absolute) to a file URL in the current container.
    static func resolve(_ stored: String) -> URL {
        let fm = FileManager.default
        if !stored.hasPrefix("/") {
            return documents.appendingPathComponent(stored)
        }
        let absolute = URL(fileURLWithPath: stored)
        if fm.fileExists(atPath: absolute.path) { return absolute }

        // The container UUID changes between installs: re-anchor on "captures/..." or the filename.
        if let range = stored.range(of: "/captures/") {
            let tail = String(stored[range.upperBound...])
            let candidate = capturesRoot.appendingPathComponent(tail)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        let filename = absolute.lastPathComponent
        let inCaptures = capturesRoot.appendingPathComponent(filename)
        if fm.fileExists(atPath: inCaptures.path) { return inCaptures }
        let inRoot = documents.appendingPathComponent(filename)
        if fm.fileExists(atPath: inRoot.path) { return inRoot }
        return absolute
    }

    /// Rewrites legacy absolute paths in Core Data as relative paths where the file still exists.
    /// Returns the number of rows updated.
    @discardableResult
    static func migrateToRelativePaths(in context: NSManagedObjectContext) -> Int {
        var updated = 0
        context.performAndWait {
            let request = NSFetchRequest<CapturedPhoto>(entityName: "CapturedPhoto")
            guard let photos = try? context.fetch(request) else { return }
            for photo in photos {
                if let stored = photo.fileURL, stored.hasPrefix("/") {
                    let resolved = resolve(stored)
                    if FileManager.default.fileExists(atPath: resolved.path) {
                        photo.fileURL = relativePath(for: resolved)
                        updated += 1
                    }
                }
                if let stored = photo.previewURL, stored.hasPrefix("/") {
                    let resolved = resolve(stored)
                    if FileManager.default.fileExists(atPath: resolved.path) {
                        photo.previewURL = relativePath(for: resolved)
                    }
                }
            }
            if context.hasChanges { try? context.save() }
        }
        return updated
    }

    // MARK: - Deletion

    /// Removes every file belonging to a burst (frames, sidecars, processed outputs).
    /// Call before deleting the managed object.
    static func deleteFiles(for burst: BurstSession) {
        let fm = FileManager.default
        if let id = burst.id {
            try? fm.removeItem(at: burstDirectory(id: id))
        }
        for photo in (burst.photos as? Set<CapturedPhoto>) ?? [] {
            if let stored = photo.fileURL { try? fm.removeItem(at: resolve(stored)) }
            if let stored = photo.previewURL { try? fm.removeItem(at: resolve(stored)) }
        }
        for output in (burst.processedOutputs as? Set<ProcessedOutput>) ?? [] {
            for stored in [output.previewURL, output.linearOutputURL, output.toneMappedURL] {
                if let stored { try? fm.removeItem(at: resolve(stored)) }
            }
        }
    }
}
