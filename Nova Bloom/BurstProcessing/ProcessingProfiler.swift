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
    }

    private let log = OSLog(subsystem: "com.abhititty.Nova-Bloom", category: "BurstProcessing")

    func measure<T>(_ stage: Stage, block: () throws -> T) rethrows -> T {
        let signpostID = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: stage.signpostName, signpostID: signpostID)
        defer { os_signpost(.end, log: log, name: stage.signpostName, signpostID: signpostID) }
        return try block()
    }

    func measureAsync<T>(_ stage: Stage, block: () async throws -> T) async rethrows -> T {
        let signpostID = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: stage.signpostName, signpostID: signpostID)
        defer { os_signpost(.end, log: log, name: stage.signpostName, signpostID: signpostID) }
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
        }
    }
}


