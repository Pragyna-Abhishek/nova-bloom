import XCTest
@testable import Nova_Bloom

final class BurstOwnershipTests: XCTestCase {
    func testTokenOwnedOnlyWhileActive() {
        var o = BurstOwnership()
        XCTAssertFalse(o.owns(0))
        let a = o.begin()
        XCTAssertTrue(o.owns(a))
        o.end()
        XCTAssertFalse(o.owns(a))
    }

    func testStaleTokenDoesNotOwnNextBurst() {
        var o = BurstOwnership()
        let a = o.begin()
        o.end()                 // stop during "Preparing"
        let b = o.begin()       // immediate restart
        XCTAssertNotEqual(a, b)
        XCTAssertFalse(o.owns(a), "the old burst's lock-focus completion must not drive the new burst")
        XCTAssertTrue(o.owns(b))
    }

    func testStartDecision() {
        XCTAssertEqual(BurstStartDecision.decide(isCapturing: false, isFinishing: false, stopRequested: false), .start)
        XCTAssertEqual(BurstStartDecision.decide(isCapturing: true, isFinishing: true, stopRequested: false), .refuse(BurstStartDecision.busySaving))
        XCTAssertEqual(BurstStartDecision.decide(isCapturing: true, isFinishing: false, stopRequested: true), .refuse(BurstStartDecision.busyStopping))
        XCTAssertEqual(BurstStartDecision.decide(isCapturing: true, isFinishing: false, stopRequested: false), .refuse(BurstStartDecision.busyCapturing))
    }

    func testStopDecision() {
        XCTAssertEqual(BurstStopDecision.decide(isCapturing: false, isFinishing: false, stopRequested: false, isCalibration: false), .ignore)
        XCTAssertEqual(BurstStopDecision.decide(isCapturing: true, isFinishing: true, stopRequested: false, isCalibration: false), .ignore)
        XCTAssertEqual(BurstStopDecision.decide(isCapturing: true, isFinishing: false, stopRequested: false, isCalibration: false), .endEarly)
        XCTAssertEqual(BurstStopDecision.decide(isCapturing: true, isFinishing: false, stopRequested: true, isCalibration: false), .force)
        XCTAssertEqual(BurstStopDecision.decide(isCapturing: true, isFinishing: false, stopRequested: false, isCalibration: true), .discard)
    }

    func testErrorsCancelOnlyTheirOwnBurst() {
        var o = BurstOwnership()
        let a = o.begin()
        let old = PendingCapture(token: a, index: 3)
        XCTAssertTrue(CaptureErrorAttribution.shouldCancelBurst(pending: old, ownership: o))
        o.end()
        let b = o.begin()
        XCTAssertFalse(CaptureErrorAttribution.shouldCancelBurst(pending: old, ownership: o), "old burst's error")
        XCTAssertFalse(CaptureErrorAttribution.shouldCancelBurst(pending: nil, ownership: o), "dark frame / unknown capture")
        XCTAssertTrue(CaptureErrorAttribution.shouldCancelBurst(pending: PendingCapture(token: b, index: 0), ownership: o))
    }

    func testFocusLockChoice() {
        XCTAssertEqual(FocusLockChoice.decide(isAdjusting: false, lastSettled: 0.5, settledAge: 1), .current)
        XCTAssertEqual(FocusLockChoice.decide(isAdjusting: true, lastSettled: 0.57, settledAge: 30), .lastSettled)
        XCTAssertEqual(FocusLockChoice.decide(isAdjusting: true, lastSettled: 0.57, settledAge: 600), .currentUnsettled)
        XCTAssertEqual(FocusLockChoice.decide(isAdjusting: true, lastSettled: nil, settledAge: nil), .currentUnsettled)
        XCTAssertEqual(FocusLockChoice.lastSettled.source, "last-settled")
    }
}
