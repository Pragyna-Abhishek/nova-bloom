//
//  DiskSpaceTests.swift
//  Nova BloomTests
//
//  Free-space plan shortening (pure function) and raw-frame deletion on a temp directory.
//

import XCTest
@testable import Nova_Bloom

final class DiskSpaceTests: XCTestCase {
    private let perFrame: Int64 = 16_000_000
    private let reserve: Int64 = 1_000_000_000

    func testFramesThatFitKeepsReserveFree() {
        XCTAssertEqual(DiskBudget.framesThatFit(available: reserve + 10 * perFrame, perFrame: perFrame, reserve: reserve), 10)
        XCTAssertEqual(DiskBudget.framesThatFit(available: reserve + 10 * perFrame - 1, perFrame: perFrame, reserve: reserve), 9)
        XCTAssertEqual(DiskBudget.framesThatFit(available: reserve - 1, perFrame: perFrame, reserve: reserve), 0)
        XCTAssertEqual(DiskBudget.framesThatFit(available: 0, perFrame: perFrame, reserve: reserve), 0)
    }

    func testPlanProceedsWhenEverythingFits() {
        let d = DiskBudget.decide(planned: 75, available: reserve + 75 * perFrame, perFrame: perFrame, reserve: reserve)
        XCTAssertEqual(d, .proceed(frames: 75))
    }

    func testPlanIsShortenedToWhatFits() {
        let d = DiskBudget.decide(planned: 75, available: reserve + 40 * perFrame + 5, perFrame: perFrame, reserve: reserve)
        XCTAssertEqual(d, .shortened(frames: 40, planned: 75))
    }

    func testPlanIsRefusedBelowMinimumFrames() {
        let d = DiskBudget.decide(planned: 24, available: reserve + 2 * perFrame, perFrame: perFrame, reserve: reserve, minimum: 3)
        guard case .insufficient(let needed, let available) = d else { return XCTFail("expected insufficient, got \(d)") }
        XCTAssertEqual(needed, 3 * perFrame + reserve)
        XCTAssertEqual(available, reserve + 2 * perFrame)
    }

    func testMinimumNeverExceedsPlannedAndShorteningCanBeDisabled() {
        // A 2-frame plan that fits is fine even though the minimum is 3.
        XCTAssertEqual(DiskBudget.decide(planned: 2, available: reserve + 2 * perFrame, perFrame: perFrame, reserve: reserve), .proceed(frames: 2))
        // The calibration grid must not be truncated.
        let d = DiskBudget.decide(planned: 20, available: reserve + 10 * perFrame, perFrame: perFrame, reserve: reserve, allowShortening: false)
        if case .insufficient = d {} else { XCTFail("expected insufficient, got \(d)") }
    }

    func testAvailableBytesIsReported() {
        XCTAssertGreaterThan(DiskBudget.availableBytes() ?? 0, 0)
    }

    // MARK: - Raw frame deletion

    private func makeBurstFolder(frames: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("burst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<frames {
            let base = String(format: "frame_%03d", i)
            try Data(count: 1000).write(to: dir.appendingPathComponent("\(base).dng"))
            // Mix of layouts: the first frame legacy .cfa, the others DNG + residual.
            try Data(count: i == 0 ? 4000 : 250).write(to: dir.appendingPathComponent("\(base).\(i == 0 ? "cfa" : "lsb")"))
            try Data("{}".utf8).write(to: dir.appendingPathComponent("\(base).json"))
        }
        for name in ["manifest.json", "motion.json", "scene.json"] {
            try Data("{}".utf8).write(to: dir.appendingPathComponent(name))
        }
        return dir
    }

    private func names(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    func testDeleteRawFramesKeepsMetadata() throws {
        let dir = try makeBurstFolder(frames: 3)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(BurstStorage.rawFrameFiles(in: dir).count, 6)
        XCTAssertFalse(BurstStorage.rawFramesRemoved(in: dir))

        let freed = BurstStorage.deleteRawFrames(in: dir)
        let expected: Int64 = 3000 + 4000 + 500
        XCTAssertEqual(freed, expected)
        XCTAssertEqual(names(dir), ["frame_000.json", "frame_001.json", "frame_002.json", "manifest.json",
                                    "motion.json", BurstStorage.rawRemovedMarker, "scene.json"].sorted())
        XCTAssertTrue(BurstStorage.rawFramesRemoved(in: dir))
        XCTAssertTrue(BurstStorage.rawFrameFiles(in: dir).isEmpty)
        // Idempotent.
        XCTAssertEqual(BurstStorage.deleteRawFrames(in: dir), 0)
    }

    func testDeleteRawFramesCanBeLimitedToSomeFrames() throws {
        let dir = try makeBurstFolder(frames: 3)
        defer { try? FileManager.default.removeItem(at: dir) }
        BurstStorage.deleteRawFrames(in: dir, frameBases: ["frame_001"])
        let left = names(dir)
        XCTAssertFalse(left.contains("frame_001.dng"))
        XCTAssertFalse(left.contains("frame_001.lsb"))
        XCTAssertTrue(left.contains("frame_000.dng"))
        XCTAssertTrue(left.contains("frame_002.lsb"))
        XCTAssertTrue(left.contains("frame_001.json"))
    }

    func testSizeAccounting() throws {
        let dir = try makeBurstFolder(frames: 2)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = BurstStorage.sizeOnDisk(of: dir)
        XCTAssertEqual(before, BurstStorage.recursiveSize(of: dir))
        let expected: Int64 = 6260   // 2 DNG (2000) + .cfa (4000) + .lsb (250) + 5 two-byte json files
        XCTAssertEqual(before, expected)
        let freed = BurstStorage.deleteRawFrames(in: dir)
        XCTAssertLessThan(BurstStorage.sizeOnDisk(of: dir), before - freed + 200)
    }

    func testOutputsConfirmedNeedsNonEmptyFiles() throws {
        let dir = try makeBurstFolder(frames: 1)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("manifest.json")
        let empty = dir.appendingPathComponent("empty.heic")
        try Data().write(to: empty)
        XCTAssertTrue(BurstStorage.outputsConfirmed([good]))
        XCTAssertFalse(BurstStorage.outputsConfirmed([empty]))
        XCTAssertFalse(BurstStorage.outputsConfirmed([nil, dir.appendingPathComponent("missing.heic")]))
        XCTAssertTrue(BurstStorage.outputsConfirmed([nil, good]))
        XCTAssertFalse(BurstStorage.outputsConfirmed([good], requiredCount: 2))
    }

    func testDeleteSettingDefaultsToOn() {
        let key = BurstStorage.deleteRawAfterProcessingKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertTrue(BurstStorage.deleteRawAfterProcessing)
        BurstStorage.deleteRawAfterProcessing = false
        XCTAssertFalse(BurstStorage.deleteRawAfterProcessing)
    }

    func testRawDeletionDecisionNamesTheFirstBlockingReason() {
        func decide(setting: Bool = true, dir: Bool = true, capturing: Bool = false, image: Bool = true,
                    dngRequired: Bool = true, dng: Bool = true) -> RawDeletionDecision {
            BurstStorage.rawDeletionDecision(settingEnabled: setting, directoryKnown: dir, stillCapturing: capturing,
                                             renderedImageConfirmed: image, mergedDNGRequired: dngRequired, mergedDNGConfirmed: dng)
        }
        XCTAssertEqual(decide(), .delete)
        XCTAssertEqual(decide(dngRequired: false, dng: false), .delete)
        XCTAssertEqual(decide(setting: false), .keep(reason: "setting is off"))
        XCTAssertEqual(decide(dir: false), .keep(reason: "burst folder unknown"))
        XCTAssertEqual(decide(capturing: true), .keep(reason: "burst still marked as capturing"))
        XCTAssertEqual(decide(image: false), .keep(reason: "rendered image missing or empty"))
        XCTAssertEqual(decide(dng: false), .keep(reason: "merged DNG missing or empty"))
        XCTAssertEqual(decide(setting: false, capturing: true, image: false, dng: false), .keep(reason: "setting is off"))
    }

    func testBurstStaysMarkedCapturingUntilEndedAndAnyBurstFlagFollows() {
        let id = UUID()
        XCTAssertFalse(FrameStore.isCapturing(burstDirectory: FrameStore.burstDirectory(id: id)))
        FrameStore.beginCapturing(burstID: id)
        XCTAssertTrue(FrameStore.isAnyBurstCapturing)
        XCTAssertTrue(FrameStore.isCapturing(burstDirectory: FrameStore.burstDirectory(id: id)))
        FrameStore.endCapturing(burstID: id)
        XCTAssertFalse(FrameStore.isCapturing(burstDirectory: FrameStore.burstDirectory(id: id)))
    }
}
