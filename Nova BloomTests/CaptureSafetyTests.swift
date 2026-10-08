//
//  CaptureSafetyTests.swift
//  Nova BloomTests
//
//  Incremental manifest, orphan handling, raw deletion and the early-stop decisions of a burst.
//

import XCTest
@testable import Nova_Bloom

final class CaptureSafetyTests: XCTestCase {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func manifest(status: String?) -> BurstManifest {
        var m = BurstManifest(burstID: UUID(), startedAt: Date(), tripod: true, deviceIdentifier: "iPhone17,1",
                              osVersion: "18.5", appVersion: "1", mode: "bayer-fixed", plannedFrames: 48)
        m.status = status
        return m
    }

    // MARK: Manifest

    func testStatusEncodingAndRoundTrip() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for status in BurstStatus.allCases {
            var m = manifest(status: status.rawValue)
            m.endReason = BurstEndReason.motion
            m.updatedAt = Date()
            m.shortenedFromFrames = 48
            m.freeBytesAtStart = 1_200_000_000
            XCTAssertTrue(CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json")))
            let back = try XCTUnwrap(FrameStore.readManifest(in: dir))
            XCTAssertEqual(back.burstStatus, status)
            XCTAssertEqual(back.endReason, "motion")
            XCTAssertEqual(back.shortenedFromFrames, 48)
            XCTAssertEqual(back.freeBytesAtStart, 1_200_000_000)
        }
        // The raw string is what pull-bursts.sh reads.
        let text = try String(contentsOf: dir.appendingPathComponent("manifest.json"))
        XCTAssertTrue(text.contains("\"status\" : \"interrupted\""))
    }

    func testOldManifestWithoutStatusDecodes() throws {
        let json = """
        {"burstID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":"2025-01-01T00:00:00Z","tripod":false,
         "deviceIdentifier":"iPhone17,1","osVersion":"18.5","appVersion":"1","cameraPosition":"back-wide",
         "mode":"bayer-fixed","plannedFrames":16,"failedFrames":0,"mismatchedFrames":0,"frames":[],
         "diagnostics":false,"schemaVersion":1,"captureDurationSeconds":16}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let m = try decoder.decode(BurstManifest.self, from: Data(json.utf8))
        XCTAssertNil(m.status)
        XCTAssertNil(m.burstStatus)
        XCTAssertNil(m.endReason)
        XCTAssertNil(m.updatedAt)
        // An unknown future status still decodes (as no known status).
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        obj["status"] = "paused"
        let future = try decoder.decode(BurstManifest.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertEqual(future.status, "paused")
        XCTAssertNil(future.burstStatus)
    }

    // MARK: Orphans and deletion

    /// Frames 0..<saved complete (dng + lsb + json); frames saved..<captured only a DNG (and for the first one an lsb).
    private func makeFolder(saved: Int, captured: Int) throws -> URL {
        let dir = try tempDir()
        for i in 0..<captured {
            let base = String(format: "frame_%03d", i)
            try Data(count: 1000).write(to: dir.appendingPathComponent("\(base).dng"))
            if i < saved || i == saved {
                try Data(count: 250).write(to: dir.appendingPathComponent("\(base).lsb"))
            }
            if i < saved { try Data("{}".utf8).write(to: dir.appendingPathComponent("\(base).json")) }
        }
        return dir
    }

    func testOrphanDetectionIsBySidecar() throws {
        let dir = try makeFolder(saved: 2, captured: 5)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        let names = BurstStorage.orphanRawFiles(in: dir).map(\.lastPathComponent).sorted()
        XCTAssertEqual(names, ["frame_002.dng", "frame_002.lsb", "frame_003.dng", "frame_004.dng"])
        XCTAssertEqual(BurstStorage.frameBase(of: "frame_012.lsb"), "frame_012")
        XCTAssertNil(BurstStorage.frameBase(of: "manifest.json"))
        XCTAssertNil(BurstStorage.frameBase(of: "frame_x.dng"))

        XCTAssertEqual(BurstStorage.deleteOrphanRawFiles(in: dir), 1000 * 3 + 250)
        XCTAssertTrue(BurstStorage.orphanRawFiles(in: dir).isEmpty)
        XCTAssertEqual(BurstStorage.rawFrameFiles(in: dir).count, 4)   // frames 0, 1: dng + lsb
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("frame_001.json").path))
    }

    func testDeleteRawFramesRemovesEverythingIncludingUnmergedAndOrphans() throws {
        // DCCE / 1C85 case: only some frames have a sidecar, the rest are bare DNGs.
        let dir = try makeFolder(saved: 2, captured: 10)
        defer { try? FileManager.default.removeItem(at: dir) }
        let freed = BurstStorage.deleteRawFrames(in: dir)
        XCTAssertGreaterThan(freed, 0)
        XCTAssertTrue(BurstStorage.rawFrameFiles(in: dir).isEmpty)
        XCTAssertTrue(BurstStorage.rawFramesRemoved(in: dir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("frame_000.json").path))
    }

    func testRecoverMarksInterruptedAndCleansOrphans() throws {
        let dir = try makeFolder(saved: 3, captured: 6)
        defer { try? FileManager.default.removeItem(at: dir) }
        var m = manifest(status: BurstStatus.capturing.rawValue)
        XCTAssertTrue(CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json")))
        let result = FrameStore.recoverBurstFolder(dir)
        XCTAssertTrue(result.interrupted)
        XCTAssertGreaterThan(result.freedBytes, 0)
        m = try XCTUnwrap(FrameStore.readManifest(in: dir))
        XCTAssertEqual(m.burstStatus, .interrupted)
        XCTAssertTrue(BurstStorage.orphanRawFiles(in: dir).isEmpty)
        XCTAssertEqual(FrameStore.sidecarCount(in: dir), 3)
        // Idempotent; a complete burst is left alone.
        XCTAssertFalse(FrameStore.recoverBurstFolder(dir).interrupted)
    }

    func testRecoverWithoutManifestAndWithRawRemovedMarker() throws {
        let dir = try makeFolder(saved: 2, captured: 4)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertFalse(FrameStore.recoverBurstFolder(dir).interrupted)   // no manifest (older build)
        XCTAssertTrue(BurstStorage.orphanRawFiles(in: dir).isEmpty)
        // raw_removed.json: leftover raw files of sidecar'd frames go too.
        try Data("{}".utf8).write(to: dir.appendingPathComponent(BurstStorage.rawRemovedMarker))
        FrameStore.recoverBurstFolder(dir)
        XCTAssertTrue(BurstStorage.rawFrameFiles(in: dir).isEmpty)
    }

    func testActiveBurstRegistryGatesProcessing() async throws {
        let id = UUID()
        XCTAssertFalse(FrameStore.isCapturing(burstID: id))
        FrameStore.beginCapturing(burstID: id)
        XCTAssertTrue(FrameStore.isCapturing(burstDirectory: FrameStore.burstDirectory(id: id)))
        let waiter = Task { try await FrameStore.waitUntilSaved(burstID: id) }
        try await Task.sleep(nanoseconds: 100_000_000)
        FrameStore.endCapturing(burstID: id)
        try await waiter.value
        XCTAssertFalse(FrameStore.isCapturing(burstID: id))
    }

    // MARK: Early stops

    func testMotionStopOnlyInAutoWithTripodPlan() {
        let n = NightExposurePlanner.self
        XCTAssertTrue(n.isMovingDuringTripodBurst(stability: .auto, plannedTripod: true, gyroRMS: 0.045))
        XCTAssertFalse(n.isMovingDuringTripodBurst(stability: .auto, plannedTripod: true, gyroRMS: 0.012))   // vibration
        XCTAssertFalse(n.isMovingDuringTripodBurst(stability: .tripod, plannedTripod: true, gyroRMS: 0.2))   // explicit tripod
        XCTAssertFalse(n.isMovingDuringTripodBurst(stability: .auto, plannedTripod: false, gyroRMS: 0.2))    // handheld plan
        XCTAssertFalse(n.isMovingDuringTripodBurst(stability: .auto, plannedTripod: true, gyroRMS: nil))
    }

    func testMotionStopNeedsConsecutiveReadings() {
        let n = NightExposurePlanner.self
        var d = n.motionStopDecision(strikes: 0, moving: true)
        XCTAssertFalse(d.stop)
        d = n.motionStopDecision(strikes: d.strikes, moving: false)   // a bump resets
        XCTAssertEqual(d.strikes, 0)
        d = n.motionStopDecision(strikes: d.strikes, moving: true)
        d = n.motionStopDecision(strikes: d.strikes, moving: true)
        XCTAssertTrue(d.stop)
    }

    func testStorageStopAndProgressText() {
        XCTAssertTrue(DiskBudget.shouldStopBurst(available: 100_000_000))
        XCTAssertFalse(DiskBudget.shouldStopBurst(available: 2_000_000_000))
        XCTAssertFalse(DiskBudget.shouldStopBurst(available: nil))
        XCTAssertEqual(CameraManager.progressText(frame: 12, of: 48, remainingSeconds: 36), "Frame 12/48 · 36 s left")
    }
}
