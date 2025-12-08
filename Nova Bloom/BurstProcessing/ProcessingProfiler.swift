//
//  ProcessingProfiler.swift
//  Nova Bloom
//

import Foundation
import os.signpost

final class ProcessingProfiler {
    enum Stage: String {
        case load
        case normalize
        case align
        case fuse
        case finish
        case render
    }

    private let log = OSLog(subsystem: "com.abhititty.Nova-Bloom", category: "BurstProcessing")
    private let lock = NSLock()
    private var seconds: [String: Double] = [:]

    /// Wall-clock seconds spent per stage so far (summed over calls).
    var totals: [String: Double] {
        lock.lock(); defer { lock.unlock() }
        return seconds
    }

    private func record(_ stage: Stage, since start: Date) {
        lock.lock(); seconds[stage.rawValue, default: 0] += Date().timeIntervalSince(start); lock.unlock()
    }

    func measure<T>(_ stage: Stage, block: () throws -> T) rethrows -> T {
        let signpostID = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: stage.signpostName, signpostID: signpostID)
        let start = Date()
        defer {
            os_signpost(.end, log: log, name: stage.signpostName, signpostID: signpostID)
            record(stage, since: start)
        }
        return try block()
    }

    func measureAsync<T>(_ stage: Stage, block: () async throws -> T) async rethrows -> T {
        let signpostID = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: stage.signpostName, signpostID: signpostID)
        let start = Date()
        defer {
            os_signpost(.end, log: log, name: stage.signpostName, signpostID: signpostID)
            record(stage, since: start)
        }
        return try await block()
    }
}

private extension ProcessingProfiler.Stage {
    var signpostName: StaticString {
        switch self {
        case .load: return "LoadFrames"
        case .normalize: return "NormalizeFrames"
        case .align: return "AlignFrames"
        case .fuse: return "FuseFrames"
        case .finish: return "FinishPipeline"
        case .render: return "RenderBayer"
        }
    }
}


