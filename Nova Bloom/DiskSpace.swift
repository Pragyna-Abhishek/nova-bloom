//
//  DiskSpace.swift
//  Nova Bloom
//
//  Disk-space policy for bursts: per-frame size estimate, the free-space check before a burst,
//  per-burst size on disk, and deleting a burst's raw frames after processing.
//  Foundation only (no Core Data) so the logic is unit-testable with temp directories.
//

import Foundation

enum DiskBudget {
    /// Estimated bytes one captured frame adds to disk: the DNG (about 9.6 MB on iPhone 16 Pro,
    /// more on bright, noisy scenes) plus the 2-bit residual (3.2 MB) and the sidecar. Change here only.
    static let bytesPerFrameEstimate: Int64 = 16_000_000
    /// Free space that must remain after the burst (processing writes about 100-200 MB of outputs).
    static let reserveBytes: Int64 = 1_000_000_000
    /// A burst shorter than this is refused rather than shortened.
    static let minimumFrames = 3
    /// Free bytes below which a running burst ends early (keeping its frames) instead of filling the
    /// disk: processing needs ~100-200 MB for its outputs and Core Data/manifest writes must not fail.
    static let stopBytesDuringBurst: Int64 = 400_000_000

    /// Whether a burst in progress should stop for lack of space (unknown free space never stops it).
    static func shouldStopBurst(available: Int64?, stopBelow: Int64 = stopBytesDuringBurst) -> Bool {
        guard let available else { return false }
        return available < stopBelow
    }

    enum Decision: Equatable {
        /// Capture all `frames` planned frames.
        case proceed(frames: Int)
        /// Capture only `frames` of the `planned` frames.
        case shortened(frames: Int, planned: Int)
        /// Not even `minimumFrames` fit.
        case insufficient(neededBytes: Int64, availableBytes: Int64)
    }

    /// How many frames fit into `available` bytes while keeping `reserve` free.
    static func framesThatFit(available: Int64,
                              perFrame: Int64 = bytesPerFrameEstimate,
                              reserve: Int64 = reserveBytes) -> Int {
        guard perFrame > 0 else { return Int.max }
        return Int(max(0, available - reserve) / perFrame)
    }

    /// Decides whether a burst of `planned` frames can run with `available` free bytes.
    /// `allowShortening` false (calibration grid) turns every shortfall into `.insufficient`.
    static func decide(planned: Int,
                       available: Int64,
                       perFrame: Int64 = bytesPerFrameEstimate,
                       reserve: Int64 = reserveBytes,
                       minimum: Int = minimumFrames,
                       allowShortening: Bool = true) -> Decision {
        let fit = framesThatFit(available: available, perFrame: perFrame, reserve: reserve)
        if fit >= planned { return .proceed(frames: planned) }
        if allowShortening, fit >= min(minimum, planned) { return .shortened(frames: fit, planned: planned) }
        return .insufficient(neededBytes: Int64(min(minimum, planned)) * perFrame + reserve, availableBytes: available)
    }

    /// Bytes available for important data on the volume holding `url` (what the system will free
    /// up for us), or nil when unknown.
    static func availableBytes(at url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) -> Int64? {
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           v > 0 { return v }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber { return free.int64Value }
        return nil
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

enum RawDeletionDecision: Equatable {
    case delete
    case keep(reason: String)
}

enum BurstStorage {
    /// Per-frame raw files: DNG, `.lsb` residual, legacy `.cfa`. Everything else in a burst folder
    /// (manifest, sidecars, motion.json, scene.json, JPEG frames) is kept when freeing raw data.
    static let rawExtensions: Set<String> = ["dng", RawFrameCodec.residualExtension, RawFrameCodec.legacyExtension]

    /// Name of the marker written when raw frames were removed, so the UI can say so.
    static let rawRemovedMarker = "raw_removed.json"

    /// Total bytes of the files directly in `directory` (a burst folder).
    static func sizeOnDisk(of directory: URL) -> Int64 {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var total: Int64 = 0
        for name in names {
            let attrs = try? fm.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            total += (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    /// Total bytes of everything below `directory`, recursively.
    static func recursiveSize(of directory: URL) -> Int64 {
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true else { continue }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }

    /// Raw frame files (`frame_NNN.dng/.lsb/.cfa`) in a burst folder.
    static func rawFrameFiles(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { name in
            name.hasPrefix("frame_") && rawExtensions.contains((name as NSString).pathExtension.lowercased())
        }.sorted().map { directory.appendingPathComponent($0) }
    }

    /// Frame index prefix ("frame_003") of a file name, nil for other files.
    static func frameBase(of name: String) -> String? {
        guard name.hasPrefix("frame_") else { return nil }
        let base = (name as NSString).deletingPathExtension
        let digits = base.dropFirst(6)
        return !digits.isEmpty && digits.allSatisfy(\.isNumber) ? base : nil
    }

    /// Raw frame files with no `frame_NNN.json` sidecar. The sidecar is written last, so such files
    /// belong to a frame whose save never finished (app killed, disk full): they cannot be loaded.
    static func orphanRawFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        return rawFrameFiles(in: directory).filter {
            guard let base = frameBase(of: $0.lastPathComponent) else { return false }
            return !fm.fileExists(atPath: directory.appendingPathComponent(base + ".json").path)
        }
    }

    /// Deletes orphan raw files; returns the number of bytes freed.
    @discardableResult
    static func deleteOrphanRawFiles(in directory: URL) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        for url in orphanRawFiles(in: directory) {
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            if (try? fm.removeItem(at: url)) != nil { freed += size }
        }
        return freed
    }

    /// True once raw frames were deleted from this burst folder.
    static func rawFramesRemoved(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(rawRemovedMarker).path)
    }

    /// Deletes the per-frame raw files and writes the marker. Keeps manifest.json, frame_NNN.json,
    /// motion.json, scene.json and anything else. Returns the number of bytes freed.
    /// `frameBases` (e.g. "frame_003") limits deletion to those frames; nil deletes every raw frame file.
    @discardableResult
    static func deleteRawFrames(in directory: URL, frameBases: Set<String>? = nil) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        let files = rawFrameFiles(in: directory).filter {
            frameBases?.contains($0.deletingPathExtension().lastPathComponent) ?? true
        }
        for url in files {
            let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
            do {
                try fm.removeItem(at: url)
                freed += size?.int64Value ?? 0
            } catch {
                continue
            }
        }
        if !files.isEmpty, directory.lastPathComponent != "captures" {
            let marker = "{\"removedAt\":\"\(ISO8601DateFormatter().string(from: Date()))\",\"files\":\(files.count),\"bytes\":\(freed)}"
            try? marker.data(using: .utf8)?.write(to: directory.appendingPathComponent(rawRemovedMarker), options: .atomic)
        }
        return freed
    }

    /// "Free space after processing" setting (persisted in UserDefaults, default ON).
    static let deleteRawAfterProcessingKey = "nb.deleteRawAfterProcessing"
    static var deleteRawAfterProcessing: Bool {
        get { UserDefaults.standard.object(forKey: deleteRawAfterProcessingKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: deleteRawAfterProcessingKey) }
    }

    /// Pure decision behind "Free space after processing": delete, or keep with the first reason why not.
    static func rawDeletionDecision(settingEnabled: Bool, directoryKnown: Bool, stillCapturing: Bool,
                                    renderedImageConfirmed: Bool, mergedDNGRequired: Bool,
                                    mergedDNGConfirmed: Bool) -> RawDeletionDecision {
        guard settingEnabled else { return .keep(reason: "setting is off") }
        guard directoryKnown else { return .keep(reason: "burst folder unknown") }
        guard !stillCapturing else { return .keep(reason: "burst still marked as capturing") }
        guard renderedImageConfirmed else { return .keep(reason: "rendered image missing or empty") }
        guard !mergedDNGRequired || mergedDNGConfirmed else { return .keep(reason: "merged DNG missing or empty") }
        return .delete
    }

    /// Output files that must exist before raw frames may be deleted: the rendered image(s) and, when
    /// `requireMergedDNG`, the merged DNG.
    static func outputsConfirmed(_ outputs: [URL?], requiredCount: Int = 1) -> Bool {
        let fm = FileManager.default
        let existing = outputs.compactMap { $0 }.filter { url in
            ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0 > 0
        }
        return existing.count >= requiredCount
    }
}
