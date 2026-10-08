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

    // MARK: - Bursts being captured

    private static let activeLock = NSLock()
    private static var activeBursts: Set<UUID> = []

    /// Marks a burst as capturing/saving (from `prepareBurstSession` until its save group has drained).
    /// Processing waits on it and launch-time recovery skips it.
    static func beginCapturing(burstID: UUID) {
        activeLock.lock(); activeBursts.insert(burstID); activeLock.unlock()
    }

    static func endCapturing(burstID: UUID) {
        activeLock.lock(); activeBursts.remove(burstID); activeLock.unlock()
    }

    static func isCapturing(burstID: UUID) -> Bool {
        activeLock.lock(); defer { activeLock.unlock() }
        return activeBursts.contains(burstID)
    }

    /// True while any burst is being captured or saved.
    static var isAnyBurstCapturing: Bool {
        activeLock.lock(); defer { activeLock.unlock() }
        return !activeBursts.isEmpty
    }

    static func isCapturing(burstDirectory dir: URL) -> Bool {
        UUID(uuidString: dir.lastPathComponent).map(isCapturing(burstID:)) ?? false
    }

    /// Suspends until the burst's capture and all frame writes are done (polls; at most `timeout`).
    static func waitUntilSaved(burstID: UUID, timeout: TimeInterval = 600) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while isCapturing(burstID: burstID), Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    // MARK: - Recovery

    /// Reads `manifest.json` of a burst folder, nil when absent or unreadable.
    static func readManifest(in dir: URL) -> BurstManifest? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(BurstManifest.self, from: data)
    }

    /// Number of frames with a sidecar (the commit marker) in a burst folder.
    static func sidecarCount(in dir: URL) -> Int {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { BurstStorage.frameBase(of: $0) != nil && $0.hasSuffix(".json") }.count
    }

    /// Cleans one burst folder that is not being captured: a manifest still saying `capturing` becomes
    /// `interrupted` (with the frames that really have sidecars), raw files without a sidecar are deleted,
    /// and leftover raw files of a burst whose raw frames were removed are deleted. Returns what was done.
    @discardableResult
    static func recoverBurstFolder(_ dir: URL) -> (interrupted: Bool, freedBytes: Int64) {
        var interrupted = false
        if var m = readManifest(in: dir), m.burstStatus == .capturing {
            m.status = BurstStatus.interrupted.rawValue
            m.updatedAt = Date()
            let saved = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            m.frames = m.frames.filter { saved.contains(FrameStore.frameBaseName(index: $0.index) + ".json") }
            CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json"))
            interrupted = true
        }
        var freed = BurstStorage.deleteOrphanRawFiles(in: dir)
        if BurstStorage.rawFramesRemoved(in: dir) {
            for url in BurstStorage.rawFrameFiles(in: dir) {
                let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
                if (try? FileManager.default.removeItem(at: url)) != nil { freed += size }
            }
        }
        return (interrupted, freed)
    }

    /// Launch/gallery-time recovery over every burst folder except those being captured. Interrupted
    /// bursts also get `BurstSession.totalFrames` corrected to the frames that really exist.
    static func recoverBursts(in context: NSManagedObjectContext) {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: capturesRoot, includingPropertiesForKeys: nil)) ?? [])
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        for dir in dirs {
            guard let id = UUID(uuidString: dir.lastPathComponent), !isCapturing(burstID: id) else { continue }
            let result = recoverBurstFolder(dir)
            guard result.interrupted else { continue }
            let count = sidecarCount(in: dir)
            context.performAndWait {
                let request = NSFetchRequest<BurstSession>(entityName: "BurstSession")
                request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
                if let burst = (try? context.fetch(request))?.first {
                    burst.totalFrames = Int32(count)
                    try? context.save()
                }
            }
        }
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
