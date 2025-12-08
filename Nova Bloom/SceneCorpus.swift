//
//  SceneCorpus.swift
//  Nova Bloom
//
//  Scene metadata (scene.json) and imported baselines for reproducible evaluation.
//  Layout inside Documents/captures/<burst-uuid>/:
//      scene.json
//      baselines/<file>      Apple Night off/on, ProRAW, other reference shots
//

import Foundation

struct BaselineAttachment: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case appleNightOff
        case appleNightOn
        case proRAW
        case other

        var id: String { rawValue }

        var title: String {
            switch self {
            case .appleNightOff: return "Apple Camera (Night off)"
            case .appleNightOn: return "Apple Camera (Night on)"
            case .proRAW: return "ProRAW"
            case .other: return "Other"
            }
        }
    }

    var kind: Kind
    var filename: String

    var id: String { filename }
}

struct SceneInfo: Codable, Equatable {
    var name: String = ""
    var approxLux: Double?
    var tripod: Bool = false
    var hasMotion: Bool = false
    var notes: String = ""
    var baselineFiles: [BaselineAttachment] = []

    init(name: String = "",
         approxLux: Double? = nil,
         tripod: Bool = false,
         hasMotion: Bool = false,
         notes: String = "",
         baselineFiles: [BaselineAttachment] = []) {
        self.name = name
        self.approxLux = approxLux
        self.tripod = tripod
        self.hasMotion = hasMotion
        self.notes = notes
        self.baselineFiles = baselineFiles
    }

    private enum CodingKeys: String, CodingKey {
        case name, approxLux, tripod, hasMotion, notes, baselineFiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        approxLux = try c.decodeIfPresent(Double.self, forKey: .approxLux)
        tripod = try c.decodeIfPresent(Bool.self, forKey: .tripod) ?? false
        hasMotion = try c.decodeIfPresent(Bool.self, forKey: .hasMotion) ?? false
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        baselineFiles = try c.decodeIfPresent([BaselineAttachment].self, forKey: .baselineFiles) ?? []
    }
}

/// Lenient summary of the capture manifest.json written by the capture side.
/// Every field is optional and decoded with `try?`, so schema drift never breaks the UI.
struct CaptureManifestSummary: Decodable {
    struct Frame: Decodable {
        var index: Int?
        var requestedISO: Double?
        var requestedShutter: Double?
        var actualISO: Double?
        var actualExposure: Double?
        var thermalState: String?

        private enum CodingKeys: String, CodingKey {
            case index, requestedISO, requestedShutter, actualISO, actualExposure, thermalState
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            index = try? c.decodeIfPresent(Int.self, forKey: .index)
            requestedISO = try? c.decodeIfPresent(Double.self, forKey: .requestedISO)
            requestedShutter = try? c.decodeIfPresent(Double.self, forKey: .requestedShutter)
            actualISO = try? c.decodeIfPresent(Double.self, forKey: .actualISO)
            actualExposure = try? c.decodeIfPresent(Double.self, forKey: .actualExposure)
            if let s = try? c.decodeIfPresent(String.self, forKey: .thermalState) {
                thermalState = s
            } else if let i = try? c.decodeIfPresent(Int.self, forKey: .thermalState) {
                thermalState = ["nominal", "fair", "serious", "critical"].indices.contains(i)
                    ? ["nominal", "fair", "serious", "critical"][i] : String(i)
            }
        }
    }

    var frames: [Frame]?
    var captureDurationSeconds: Double?
    var tripod: Bool?

    private enum CodingKeys: String, CodingKey {
        case frames, captureDurationSeconds, totalDuration, tripod
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        frames = try? c.decodeIfPresent([Frame].self, forKey: .frames)
        captureDurationSeconds = (try? c.decodeIfPresent(Double.self, forKey: .captureDurationSeconds))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .totalDuration))
        tripod = try? c.decodeIfPresent(Bool.self, forKey: .tripod)
    }
}

enum SceneCorpus {
    static func sceneURL(burstID: UUID) -> URL {
        FrameStore.burstDirectory(id: burstID).appendingPathComponent("scene.json")
    }

    static func baselinesDirectory(burstID: UUID) -> URL {
        FrameStore.burstDirectory(id: burstID).appendingPathComponent("baselines", isDirectory: true)
    }

    static func load(burstID: UUID) -> SceneInfo? {
        guard let data = try? Data(contentsOf: sceneURL(burstID: burstID)) else { return nil }
        return try? JSONDecoder().decode(SceneInfo.self, from: data)
    }

    static func save(_ info: SceneInfo, burstID: UUID) throws {
        FrameStore.ensureDirectory(FrameStore.burstDirectory(id: burstID))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: sceneURL(burstID: burstID), options: .atomic)
    }

    static func baselineURL(_ attachment: BaselineAttachment, burstID: UUID) -> URL {
        baselinesDirectory(burstID: burstID).appendingPathComponent(attachment.filename)
    }

    /// Copies a user-picked file into <burst>/baselines/ and records it in scene.json.
    @discardableResult
    static func importBaseline(from source: URL,
                               kind: BaselineAttachment.Kind,
                               burstID: UUID) throws -> BaselineAttachment {
        let fm = FileManager.default
        let dir = baselinesDirectory(burstID: burstID)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        var filename = source.lastPathComponent
        var destination = dir.appendingPathComponent(filename)
        var n = 1
        while fm.fileExists(atPath: destination.path) {
            let base = source.deletingPathExtension().lastPathComponent
            let ext = source.pathExtension
            filename = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            destination = dir.appendingPathComponent(filename)
            n += 1
        }
        try fm.copyItem(at: source, to: destination)

        let attachment = BaselineAttachment(kind: kind, filename: filename)
        var info = load(burstID: burstID) ?? SceneInfo()
        info.baselineFiles.append(attachment)
        try save(info, burstID: burstID)
        return attachment
    }

    static func removeBaseline(_ attachment: BaselineAttachment, burstID: UUID) throws {
        try? FileManager.default.removeItem(at: baselineURL(attachment, burstID: burstID))
        var info = load(burstID: burstID) ?? SceneInfo()
        info.baselineFiles.removeAll { $0.filename == attachment.filename }
        try save(info, burstID: burstID)
    }

    static func loadManifestSummary(burstID: UUID) -> CaptureManifestSummary? {
        let url = FrameStore.burstDirectory(id: burstID).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CaptureManifestSummary.self, from: data)
    }
}
