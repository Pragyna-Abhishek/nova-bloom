//
//  ProcessedOutput.swift
//  Nova Bloom
//

import Foundation
import CoreData

extension ProcessedOutput {

    static func insert(in context: NSManagedObjectContext,
                       previewURL: URL?,
                       linearURL: URL?,
                       toneMappedURL: URL?,
                       settings: ProcessingSettings,
                       burst: BurstSession) throws -> ProcessedOutput {
        let output = ProcessedOutput(context: context)
        output.id = UUID()
        output.createdAt = Date()
        output.previewURL = previewURL.map { FrameStore.relativePath(for: $0) }
        output.linearOutputURL = linearURL.map { FrameStore.relativePath(for: $0) }
        output.toneMappedURL = toneMappedURL.map { FrameStore.relativePath(for: $0) }
        if let data = try? JSONEncoder().encode(settings) {
            output.settingsJSON = String(data: data, encoding: .utf8)
        }
        output.burst = burst
        try context.save()
        return output
    }

    var previewFileURL: URL? {
        previewURL.map { FrameStore.resolve($0) }
    }

    var linearFileURL: URL? {
        linearOutputURL.map { FrameStore.resolve($0) }
    }

    var toneMappedFileURL: URL? {
        toneMappedURL.map { FrameStore.resolve($0) }
    }

    var decodedSettings: ProcessingSettings? {
        guard let json = settingsJSON,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ProcessingSettings.self, from: data)
    }

    var settingsSummary: String {
        guard let settings = decodedSettings else { return "Defaults" }
        return "\(settings.toneCurve.rawValue.capitalized) • \(settings.outputFormat.rawValue.uppercased())"
    }
}

