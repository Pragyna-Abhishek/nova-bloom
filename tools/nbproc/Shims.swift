//
//  Shims.swift
//  nbproc
//
//  Stand-ins for app types the pipeline touches but which pull in Core Data / UIKit in the app.
//

import Foundation

enum FrameStore {
    /// Mirrors the app's Documents folder: tools/pull-bursts.sh lays out devdata/ the same way.
    static var documents: URL {
        if let path = ProcessInfo.processInfo.environment["NOVA_DOCUMENTS"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    static func burstDirectory(id: UUID) -> URL {
        documents.appendingPathComponent("captures/\(id.uuidString)", isDirectory: true)
    }

    @discardableResult
    static func ensureDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil
    }
}
