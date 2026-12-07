import XCTest
@testable import Nova_Bloom

final class CaptureReadinessTests: XCTestCase {
    // MARK: Exposure settle (765DACD2: frame 0 at 1 s / ISO 12500 instead of 0.1 s / ISO 3200)

    func testMatchesTolerance() {
        XCTAssertTrue(ExposureSettle.matches(requestedISO: 3200, requestedShutter: 0.1, actualISO: 3198.46, actualShutter: 0.099897))
        XCTAssertFalse(ExposureSettle.matches(requestedISO: 3200, requestedShutter: 0.1, actualISO: 12500, actualShutter: 1))
        XCTAssertFalse(ExposureSettle.matches(requestedISO: 3200, requestedShutter: 0.1, actualISO: 3200, actualShutter: 1))
        XCTAssertFalse(ExposureSettle.matches(requestedISO: 3200, requestedShutter: 0.1, actualISO: 3200, actualShutter: 0.12))
        XCTAssertFalse(ExposureSettle.matches(requestedISO: 3200, requestedShutter: 0.1, actualISO: nil, actualShutter: 0.1))
    }

    func testDeadlineScalesWithExposureInForce() {
        // Old deadline for a 0.1 s frame: 2.4 s, which expired while the preview AE still ran at 1 s.
        XCTAssertEqual(ExposureSettle.deadline(requestedShutter: 0.1, currentShutter: 0.01), 2.4, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(ExposureSettle.deadline(requestedShutter: 0.1, currentShutter: 1), 7)
        XCTAssertLessThanOrEqual(ExposureSettle.deadline(requestedShutter: 60, currentShutter: 60), 20)
    }

    func testApplyOutcomeIsBounded() {
        XCTAssertEqual(ExposureSettle.afterApply(deviceMatches: true, attempt: 0), .capture)
        XCTAssertEqual(ExposureSettle.afterApply(deviceMatches: false, attempt: 0), .reapply)
        XCTAssertEqual(ExposureSettle.afterApply(deviceMatches: false, attempt: ExposureSettle.maxApplyAttempts - 1), .captureAnyway)
        // However many times it is asked, the chain ends.
        var attempt = 0
        while ExposureSettle.afterApply(deviceMatches: false, attempt: attempt) == .reapply { attempt += 1; XCTAssertLessThan(attempt, 10) }
    }

    func testRecaptureVerdictIsBounded() {
        XCTAssertEqual(ExposureSettle.verdict(matches: true, frameRecaptures: 0, burstRecaptures: 0, stopping: false), .keep)
        XCTAssertEqual(ExposureSettle.verdict(matches: false, frameRecaptures: 0, burstRecaptures: 0, stopping: false), .recapture)
        // One retry per frame.
        XCTAssertEqual(ExposureSettle.verdict(matches: false, frameRecaptures: 1, burstRecaptures: 1, stopping: false), .keepMismatched)
        // A burst cannot loop: after the burst budget every wrong frame is kept (flagged).
        XCTAssertEqual(ExposureSettle.verdict(matches: false, frameRecaptures: 0, burstRecaptures: ExposureSettle.maxRecapturesPerBurst, stopping: false), .keepMismatched)
        // A stopping burst keeps what it gets.
        XCTAssertEqual(ExposureSettle.verdict(matches: false, frameRecaptures: 0, burstRecaptures: 0, stopping: true), .keepMismatched)
    }

    func testWorstCaseRecapturesAreFinite() {
        // Every frame wrong: simulate the burst's bookkeeping, the total number of extra captures is capped.
        var burst = 0
        var extra = 0
        for _ in 0..<32 {
            var frame = 0
            while ExposureSettle.verdict(matches: false, frameRecaptures: frame, burstRecaptures: burst, stopping: false) == .recapture {
                frame += 1; burst += 1; extra += 1
            }
        }
        XCTAssertEqual(extra, ExposureSettle.maxRecapturesPerBurst)
    }

    func testFrameRecordAndManifestKeysAreOptional() throws {
        let record = DiscardedFrameRecord(index: 0, requestedISO: 3200, requestedShutter: 0.1, actualISO: 12500, actualExposure: 1)
        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(DiscardedFrameRecord.self, from: data), record)
    }

    // MARK: Gyro window (765DACD2 planned handheld on a still phone: no samples at plan time)

    private func samples(count: Int, span: Double, w2: Double, endingAt end: Double) -> [(t: TimeInterval, w2: Double)] {
        (0..<count).map { i in (t: end - span + span * Double(i) / Double(max(count - 1, 1)), w2: w2) }
    }

    func testRMSFullWindow() {
        let s = samples(count: 45, span: 1.5, w2: 0.0001, endingAt: 100)
        XCTAssertEqual(GyroWindow.rms(samples: s, now: 100.1)!, 0.01, accuracy: 1e-9)
    }

    func testRMSNilWhenStaleOrEmpty() {
        XCTAssertNil(GyroWindow.rms(samples: [], now: 10))
        let s = samples(count: 45, span: 1.5, w2: 0.0001, endingAt: 100)
        XCTAssertNil(GyroWindow.rms(samples: s, now: 101.5))
    }

    func testRMSAcceptsHalfSecondOfHistory() {
        // Just (re)started: 0.6 s of 30 Hz samples (19) has fewer than 10 samples older than 0.3 s ... but
        // is accepted once it spans 0.5 s.
        let s = samples(count: 19, span: 0.6, w2: 0.000004, endingAt: 50)
        XCTAssertEqual(GyroWindow.rms(samples: s, now: 50.05)!, 0.002, accuracy: 1e-9)
        let tooShort = samples(count: 10, span: 0.3, w2: 0.000004, endingAt: 50)
        XCTAssertNil(GyroWindow.rms(samples: tooShort, now: 50.05))
    }

    func testReadiness() {
        XCTAssertEqual(GyroWindow.readiness(haveEstimate: true, waited: 0), .ready)
        XCTAssertEqual(GyroWindow.readiness(haveEstimate: false, waited: 0.4), .wait)
        XCTAssertEqual(GyroWindow.readiness(haveEstimate: false, waited: GyroWindow.maxWait), .giveUp)
    }

    func testNeedsRestart() {
        XCTAssertTrue(GyroWindow.needsRestart(isActive: false, sampleAge: 0.1, secondsSinceStart: 5))
        XCTAssertFalse(GyroWindow.needsRestart(isActive: true, sampleAge: 0.05, secondsSinceStart: 80))
        XCTAssertTrue(GyroWindow.needsRestart(isActive: true, sampleAge: 80, secondsSinceStart: 120), "stalled stream")
        XCTAssertFalse(GyroWindow.needsRestart(isActive: true, sampleAge: nil, secondsSinceStart: 0.5), "just started")
        XCTAssertTrue(GyroWindow.needsRestart(isActive: true, sampleAge: nil, secondsSinceStart: 3), "started but never delivered")
    }

    func testStillPhoneWithSamplesPlansTripod() {
        // The decision the bug got wrong: with samples a phone at rest (0.0017 rad/s) is still.
        let s = samples(count: 45, span: 1.5, w2: 0.0017 * 0.0017, endingAt: 10)
        let rms = GyroWindow.rms(samples: s, now: 10.05)
        var input = NightExposurePlanner.Input(meteredISO: 1, meteredShutter: 1,
                                               limits: .init(minISO: 25, maxISO: 12500, minShutter: 1.0 / 1000,
                                                             maxShutter: 1, aeMaxShutter: 1),
                                               preview: nil, now: 0, stability: .auto, gyroRMS: rms,
                                               maxFrames: 1, protectHighlights: false)
        input.tripodLength = .long
        XCTAssertTrue(NightExposurePlanner.isStill(input).still)
        input.gyroRMS = nil
        XCTAssertFalse(NightExposurePlanner.isStill(input).still)
    }

    // MARK: Diagnostics

    func testDiagnosticsMessage() {
        XCTAssertTrue(DiagnosticsArming.savedMessage(frames: 12, status: .complete).contains("12 frames"))
        XCTAssertTrue(DiagnosticsArming.savedMessage(frames: 1, status: .cancelled).contains("stopped early"))
        XCTAssertFalse(DiagnosticsArming.badge.isEmpty)
    }
}
