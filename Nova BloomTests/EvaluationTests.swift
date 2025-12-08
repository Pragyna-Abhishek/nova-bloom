//
//  EvaluationTests.swift
//  Nova BloomTests
//

import XCTest
import CoreData
import CoreGraphics
@testable import Nova_Bloom

final class EvaluationTests: XCTestCase {

    // MARK: SceneInfo

    func testSceneInfoRoundTrip() throws {
        let id = UUID()
        defer { try? FileManager.default.removeItem(at: FrameStore.burstDirectory(id: id)) }
        let info = SceneInfo(name: "Kitchen", approxLux: 0.5, tripod: true, hasMotion: false,
                             notes: "fridge light only",
                             baselineFiles: [BaselineAttachment(kind: .appleNightOn, filename: "IMG_1.heic")])
        try SceneCorpus.save(info, burstID: id)
        XCTAssertEqual(SceneCorpus.load(burstID: id), info)
    }

    func testSceneInfoDecodesPartialJSON() throws {
        let info = try JSONDecoder().decode(SceneInfo.self, from: Data("{\"name\":\"x\"}".utf8))
        XCTAssertEqual(info.name, "x")
        XCTAssertNil(info.approxLux)
        XCTAssertTrue(info.baselineFiles.isEmpty)
    }

    func testProcessingSettingsDecodesLegacyJSONWithoutDebugDumps() throws {
        let legacy = try JSONEncoder().encode(ProcessingSettings())
        var dict = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
        dict.removeValue(forKey: "debugDumps")
        let data = try JSONSerialization.data(withJSONObject: dict)
        let decoded = try JSONDecoder().decode(ProcessingSettings.self, from: data)
        XCTAssertFalse(decoded.debugDumps)
    }

    // MARK: NoiseStats

    private func makeGrayImage(width: Int, height: Int, level: Double, a: Double, b: Double) -> CGImage {
        // Poisson-Gaussian model, Gaussian approximation: var = a*signal + b.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        let sigma = (a * level + b).squareRoot()
        var bytes = [UInt8](repeating: 0, count: width * height)
        for i in stride(from: 0, to: bytes.count, by: 2) {
            let r = (-2 * log(uniform())).squareRoot()
            let t = 2 * Double.pi * uniform()
            let n0 = r * cos(t), n1 = r * sin(t)
            bytes[i] = UInt8(max(0, min(255, ((level + sigma * n0) * 255).rounded())))
            if i + 1 < bytes.count {
                bytes[i + 1] = UInt8(max(0, min(255, ((level + sigma * n1) * 255).rounded())))
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)!
    }

    func testNoiseSigmaMatchesKnownSigma() throws {
        let level = 0.4, a = 0.001, b = 0.0002
        let expected = (a * level + b).squareRoot() // ~0.0245
        let image = makeGrayImage(width: 256, height: 256, level: level, a: a, b: b)
        let measured = try XCTUnwrap(NoiseStats.sigma(of: image, in: CGRect(x: 32, y: 32, width: 128, height: 128)))
        XCTAssertEqual(measured, expected, accuracy: expected * 0.08)
    }

    func testNoiseSigmaOfFlatImageIsZeroAndEmptyRectIsNil() throws {
        let image = makeGrayImage(width: 32, height: 32, level: 0.5, a: 0, b: 0)
        XCTAssertEqual(try XCTUnwrap(NoiseStats.sigma(of: image, in: CGRect(x: 0, y: 0, width: 32, height: 32))), 0, accuracy: 1e-4)
        XCTAssertNil(NoiseStats.sigma(of: image, in: CGRect(x: 100, y: 100, width: 10, height: 10)))
    }

    // MARK: FrameStore

    func testRelativePathRoundTrip() throws {
        let id = UUID()
        let dir = FrameStore.burstDirectory(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        FrameStore.ensureDirectory(dir)
        let file = dir.appendingPathComponent("frame_000.dng")
        try Data([1, 2, 3]).write(to: file)

        let relative = FrameStore.relativePath(for: file)
        XCTAssertEqual(relative, "captures/\(id.uuidString)/frame_000.dng")
        XCTAssertEqual(FrameStore.resolve(relative).standardizedFileURL.path, file.standardizedFileURL.path)
    }

    func testLegacyAbsolutePathResolvesAndMigrates() throws {
        let id = UUID()
        let dir = FrameStore.burstDirectory(id: id)
        defer { try? FileManager.default.removeItem(at: dir) }
        FrameStore.ensureDirectory(dir)
        let file = dir.appendingPathComponent("frame_001.dng")
        try Data([9]).write(to: file)

        let legacy = "/var/mobile/Containers/Data/Application/OLD-UUID/Documents/captures/\(id.uuidString)/frame_001.dng"
        XCTAssertEqual(FrameStore.resolve(legacy).standardizedFileURL.path, file.standardizedFileURL.path)

        let context = PersistenceController(inMemory: true).container.viewContext
        let photo = CapturedPhoto(context: context)
        photo.id = UUID(); photo.timestamp = Date(); photo.fileURL = legacy
        XCTAssertEqual(FrameStore.migrateToRelativePaths(in: context), 1)
        XCTAssertEqual(photo.fileURL, "captures/\(id.uuidString)/frame_001.dng")
    }

    func testDeleteFilesRemovesBurstDirectory() throws {
        let context = PersistenceController(inMemory: true).container.viewContext
        let burst = BurstSession(context: context)
        burst.id = UUID(); burst.timestamp = Date()
        let dir = FrameStore.burstDirectory(id: burst.id!)
        FrameStore.ensureDirectory(dir)
        try Data([1]).write(to: dir.appendingPathComponent("frame_000.dng"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        FrameStore.deleteFiles(for: burst)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: Export / import

    func testExportImportRoundTrip() async throws {
        let context = PersistenceController(inMemory: true).container.viewContext
        let id = UUID()
        let dir = FrameStore.burstDirectory(id: id)
        FrameStore.ensureDirectory(dir)
        defer { try? FileManager.default.removeItem(at: dir) }

        let burst = BurstSession(context: context)
        burst.id = id; burst.timestamp = Date(); burst.totalFrames = 2
        burst.highlightFrames = 0; burst.highlightExposureBias = 0
        for i in 0..<2 {
            let file = dir.appendingPathComponent(FrameStore.frameBaseName(index: i) + ".dng")
            try Data([UInt8(i)]).write(to: file)
            let p = CapturedPhoto(context: context)
            p.id = UUID(); p.timestamp = Date(); p.sequenceIndex = Int32(i)
            p.fileURL = FrameStore.relativePath(for: file)
            p.iso = 800; p.exposure = 0.1; p.isRaw = true; p.captureRole = "anchor"
            p.burst = burst
        }
        try context.save()
        try SceneCorpus.save(SceneInfo(name: "RT", tripod: true), burstID: id)

        let folder = try await BurstExporter.prepareFolder(for: burst, in: context)
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("scene.json").path))

        let imported = try BurstImporter.importBurst(from: folder, in: context)
        defer { if let nid = imported.id { try? FileManager.default.removeItem(at: FrameStore.burstDirectory(id: nid)) } }
        XCTAssertNotEqual(imported.id, id) // duplicate id gets a fresh one
        XCTAssertEqual(imported.photos?.count, 2)
        let nid = try XCTUnwrap(imported.id)
        XCTAssertEqual(SceneCorpus.load(burstID: nid)?.name, "RT")
        for p in (imported.photos as? Set<CapturedPhoto>) ?? [] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: FrameStore.resolve(p.fileURL!).path))
        }
    }
}
