//
//  NightExposurePlannerTests.swift
//  Nova BloomTests
//

import XCTest
@testable import Nova_Bloom

final class NightExposurePlannerTests: XCTestCase {
    // iPhone 16 Pro wide camera, roughly.
    let limits = NightExposurePlanner.Limits(minISO: 50, maxISO: 12096, minShutter: 1.0 / 50_000,
                                             maxShutter: 1.0, aeMaxShutter: 1.0 / 15)

    func input(iso: Double, shutter: Double, preview: PreviewLumaStats? = nil, tripod: Bool = true,
               gyro: Double? = nil, maxFrames: Int = 24, protect: Bool = false,
               stability: StabilityMode? = nil, maxISO: Double = 3200) -> NightExposurePlanner.Input {
        NightExposurePlanner.Input(meteredISO: iso, meteredShutter: shutter, limits: limits, preview: preview,
                                   now: 100, stability: stability ?? (tripod ? .tripod : .handheld),
                                   gyroRMS: gyro, maxFrames: maxFrames,
                                   protectHighlights: protect, isoCeilingSetting: maxISO)
    }

    func stats(mean: Double, p99: Double, iso: Double = 12096, shutter: Double = 1.0 / 15, age: Double = 0.5) -> PreviewLumaStats {
        PreviewLumaStats(meanLinear: mean, p99Linear: p99, clippedFraction: 0, iso: iso, shutter: shutter, timestamp: 100 - age)
    }

    func testUnpinnedUsesAEWithOneStopMargin() throws {
        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 1600, shutter: 0.05)))
        XCTAssertEqual(plan.record.source, "ae")
        XCTAssertFalse(plan.record.aePinned)
        XCTAssertEqual(plan.record.targetExposureISOSeconds, 40, accuracy: 1e-9)
        // Tripod: longest shutter at the lowest ISO that keeps E (40 / 50 = 0.8 s).
        XCTAssertEqual(plan.shutter, 0.8, accuracy: 1e-9)
        XCTAssertEqual(plan.iso, 50, accuracy: 1e-9)
    }

    func testPinnedAEUsesPreviewMeasurement() throws {
        // Real burst: AE pinned at ISO 12096 / 0.067 s. Preview mean 3% linear, p99 20%.
        let p = stats(mean: 0.03, p99: 0.2)
        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p)))
        XCTAssertEqual(plan.record.source, "preview")
        XCTAssertTrue(plan.record.aePinned)
        let ep = 12096.0 / 15
        let eMean = ep * 0.09 / 0.03
        XCTAssertEqual(plan.record.targetExposureISOSeconds, eMean, accuracy: 1e-6) // highlight bound 0.9/0.2 is looser
        XCTAssertEqual(plan.shutter, 1.0, accuracy: 1e-9)
        XCTAssertEqual(plan.iso, eMean, accuracy: 1e-6)
    }

    func testHighlightConstraintPullsDownAtMostTwoStops() throws {
        let ep = 12096.0 / 15
        let mild = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.02, p99: 0.5))))
        // E_mean = 4.5 Ep, E_hl = 1.8 Ep -> 1.8 Ep (within 2 stops).
        XCTAssertEqual(mild.record.targetExposureISOSeconds, ep * 1.8, accuracy: 1e-6)
        let extreme = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.01, p99: 1.0))))
        // E_hl = 0.9 Ep < E_mean / 4 = 2.25 Ep -> 2.25 Ep.
        XCTAssertEqual(extreme.record.targetExposureISOSeconds, ep * 2.25, accuracy: 1e-6)
    }

    func testPreviewNeverDarkerThanOldAEPlan() throws {
        // Bright preview (local tone mapping) must not pull below the old ISO x t / 2.
        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.5, p99: 0.95))))
        XCTAssertEqual(plan.record.targetExposureISOSeconds, 12096.0 / 15 * 0.5, accuracy: 1e-6)
    }

    func testPinnedWithoutUsablePreviewPlansFullBudget() throws {
        let stale = stats(mean: 0.03, p99: 0.2, age: 10)
        let a = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stale, maxFrames: 30)))
        XCTAssertEqual(a.record.source, "ae-floor-max-budget")
        XCTAssertEqual(a.record.unknownDeficit, true)
        XCTAssertEqual(a.shutter, 1.0, accuracy: 1e-9)
        XCTAssertEqual(a.record.totalExposureTargetSeconds, 24, accuracy: 1e-9)
        XCTAssertEqual(a.longFrames, 24)
        // Too-dark preview: extrapolated (noisy lower bound) and also full budget.
        let black = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.0005, p99: 0.01), maxFrames: 30)))
        XCTAssertEqual(black.record.source, "ae-floor-max-budget")
        XCTAssertEqual(black.record.targetExposureISOSeconds, 12096.0 / 15 * 0.09 / 0.0005, accuracy: 1e-3)
        XCTAssertEqual(black.longFrames, 24)
        // Without stats the lower bound (806) is lifted to what 1 s at the 3200 ceiling collects.
        XCTAssertEqual(a.record.targetExposureISOSeconds, 3200, accuracy: 1e-9)
        XCTAssertEqual(a.iso, 3200, accuracy: 1e-9)
    }

    func testHandheldUnknownDeficitUsesHandheldMaxBudget() throws {
        let p = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, tripod: false, gyro: 0.045, maxFrames: 30)))
        XCTAssertEqual(p.record.source, "ae-floor-max-budget")
        XCTAssertEqual(p.record.totalExposureTargetSeconds, 4, accuracy: 1e-9)
        XCTAssertEqual(p.shutter, NightExposurePlanner.handheldShutterCap(gyroRMS: 0.045), accuracy: 1e-9)
    }

    func testAutoStabilityDetectsStill() throws {
        let p = stats(mean: 0.03, p99: 0.2)
        let still = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.006, stability: .auto)))
        XCTAssertTrue(still.record.tripod)
        XCTAssertEqual(still.record.detectedStill, true)
        XCTAssertEqual(still.record.stabilityMode, "auto")
        XCTAssertEqual(still.shutter, 1.0, accuracy: 1e-9)
        XCTAssertTrue(NightExposurePlanner.summary(still).hasPrefix("Still (auto):"))
        let shaky = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.045, stability: .auto)))
        XCTAssertFalse(shaky.record.tripod)
        XCTAssertEqual(shaky.record.detectedStill, false)
        XCTAssertTrue(NightExposurePlanner.summary(shaky).hasPrefix("Handheld (auto):"))
        // No gyro data: handheld.
        let none = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: nil, stability: .auto)))
        XCTAssertFalse(none.record.tripod)
        // Forced modes ignore the gyro.
        let forcedTripod = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.5, stability: .tripod)))
        XCTAssertTrue(forcedTripod.record.tripod)
        XCTAssertNil(forcedTripod.record.detectedStill)
        let forcedHand = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.0, stability: .handheld)))
        XCTAssertFalse(forcedHand.record.tripod)
    }

    func testISOEscalationFollowsSetting() throws {
        let p = stats(mean: 0.005, p99: 0.05) // E ~ 14.5k
        let normal = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 30)))
        XCTAssertEqual(normal.iso, 3200, accuracy: 1e-9)
        XCTAssertEqual(normal.record.isoEscalated, false)
        let six = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 30, maxISO: 6400)))
        XCTAssertEqual(six.iso, 6400, accuracy: 1e-9)
        XCTAssertEqual(six.record.isoEscalated, true)
        XCTAssertEqual(six.record.isoCeiling, 6400)
        XCTAssertEqual(six.record.totalExposureTargetSeconds, 24, accuracy: 1e-9)
        let max = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 30, maxISO: 0)))
        XCTAssertEqual(max.iso, 12096, accuracy: 1e-9)
        // Not starved: bright enough for 3200 -> no escalation even with device max.
        let easy = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.03, p99: 0.2), maxISO: 0)))
        XCTAssertEqual(easy.record.isoEscalated, false)
        XCTAssertLessThanOrEqual(easy.iso, 3200)
    }

    func testFrameLimitIsReportedInSummary() throws {
        let capped = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: nil, maxFrames: 16)))
        XCTAssertEqual(capped.longFrames, 16)
        XCTAssertEqual(capped.record.wantedFrames, 24)
        XCTAssertTrue(NightExposurePlanner.summary(capped).contains("Frame limit 16 reached (24 wanted)"))
        let full = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: nil, maxFrames: NightExposurePlanner.nightMaxFrames)))
        XCTAssertEqual(full.longFrames, 24)
        XCTAssertTrue(NightExposurePlanner.summary(full).contains("up to 30 frames"))
    }

    /// Replays the three real dark-scene bursts (iPhone 16 Pro: AE pinned at ISO 12096 / 1/15 s,
    /// preview mean 3.8e-5, gyro 0.006 rad/s, format max exposure 1 s).
    func testReplayOfDarkSceneBursts() throws {
        let p = stats(mean: 3.8e-5, p99: 1e-3)
        let a = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.006, maxFrames: 30, stability: .auto)))
        print("REPLAY default:", NightExposurePlanner.summary(a), "| ISO", a.iso, "shutter", a.shutter, "frames", a.longFrames)
        XCTAssertEqual(a.shutter, 1.0, accuracy: 1e-9)
        XCTAssertEqual(a.iso, 3200, accuracy: 1e-9)
        XCTAssertEqual(a.longFrames, 24)
        XCTAssertEqual(a.totalExposureSeconds, 24, accuracy: 1e-9)
        let b = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.006, maxFrames: 30, stability: .auto, maxISO: 0)))
        print("REPLAY device max:", NightExposurePlanner.summary(b))
        XCTAssertEqual(b.iso, 12096, accuracy: 1e-9)
        XCTAssertEqual(b.longFrames, 24)
        // Handheld equivalent (shaky): 1/18 s cap, 4 s budget.
        let c = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, gyro: 0.045, maxFrames: 30, stability: .auto)))
        print("REPLAY shaky:", NightExposurePlanner.summary(c))
    }

    func testISOCeilingRecordsDeficit() throws {
        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.005, p99: 0.05))))
        XCTAssertEqual(plan.iso, 3200, accuracy: 1e-9)
        XCTAssertEqual(plan.shutter, 1.0, accuracy: 1e-9)
        XCTAssertGreaterThan(plan.record.exposureDeficitEV, 1)
    }

    func testTripodTotalBudgetScalesWithDarknessAndRespectsMaxFrames() {
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 400, tripod: true), 8, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 1600, tripod: true), 16, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 100_000, tripod: true), 24, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 10, tripod: true), 8, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 1600, tripod: false), 4, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 100, tripod: false), 2, accuracy: 1e-9)

        let p = stats(mean: 0.03, p99: 0.2) // E ~ 2419 -> 8 + 4 log2(6.05) ~ 18.4 s -> 19 frames at 1 s
        let capped = NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 16))!
        XCTAssertEqual(capped.longFrames, 16)
        let free = NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 100))!
        XCTAssertEqual(free.longFrames, 19)
    }

    func tripodInput(_ length: TripodLength, maxFrames: Int, stability: StabilityMode = .tripod,
                     gyro: Double? = nil, preview: PreviewLumaStats? = nil) -> NightExposurePlanner.Input {
        var i = input(iso: 12096, shutter: 1.0 / 15, preview: preview, gyro: gyro, maxFrames: maxFrames, stability: stability)
        i.tripodLength = length
        return i
    }

    func testTripodLengthBudgets() throws {
        let cases: [(TripodLength, Int)] = [(.standard, 24), (.long, 48), (.extraLong, 60)]
        for (length, frames) in cases {
            // AE pinned with no usable preview: full budget, 1 s frames at ISO 3200.
            let cap = NightExposurePlanner.frameCap(tripod: true, tripodLength: length)
            let plan = try XCTUnwrap(NightExposurePlanner.plan(tripodInput(length, maxFrames: cap)))
            XCTAssertEqual(plan.record.source, "ae-floor-max-budget")
            XCTAssertEqual(plan.shutter, 1.0, accuracy: 1e-9)
            XCTAssertEqual(plan.iso, 3200, accuracy: 1e-9)
            XCTAssertEqual(plan.longFrames, frames)
            XCTAssertEqual(plan.record.totalExposureTargetSeconds, Double(frames), accuracy: 1e-9)
            XCTAssertEqual(plan.record.tripodBudgetSeconds, Double(frames))
            // Photon-starved preview also takes the maximum budget.
            let starved = try XCTUnwrap(NightExposurePlanner.plan(tripodInput(length, maxFrames: cap,
                                                                              preview: stats(mean: 0.005, p99: 0.05))))
            XCTAssertEqual(starved.longFrames, frames)
        }
        XCTAssertEqual(NightExposurePlanner.frameCap(tripod: true, tripodLength: .standard), 30)
        XCTAssertEqual(NightExposurePlanner.frameCap(tripod: true, tripodLength: .long), 60)
        XCTAssertEqual(NightExposurePlanner.frameCap(tripod: true, tripodLength: .extraLong), 75)
        XCTAssertEqual(NightExposurePlanner.frameCap(tripod: false, tripodLength: .extraLong), 30)
    }

    func testTripodLengthScalesSceneBudgetAndAutoStillUsesIt() throws {
        // Moderately dark scene: the longer budgets scale up, never exceed their cap, and are not below Standard.
        for e in [400.0, 1600.0, 3200.0, 100_000.0] {
            let std = NightExposurePlanner.totalExposureTarget(exposure: e, tripod: true, tripodLength: .standard)
            let long = NightExposurePlanner.totalExposureTarget(exposure: e, tripod: true, tripodLength: .long)
            let xl = NightExposurePlanner.totalExposureTarget(exposure: e, tripod: true, tripodLength: .extraLong)
            XCTAssertGreaterThanOrEqual(long, std)
            XCTAssertGreaterThanOrEqual(xl, long)
            XCTAssertLessThanOrEqual(long, 48)
            XCTAssertLessThanOrEqual(xl, 60)
        }
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 400, tripod: true, tripodLength: .extraLong), 8, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: 100_000, tripod: true, tripodLength: .long), 48, accuracy: 1e-9)
        // Auto + still gyro uses the tripod length; Auto + shaky does not.
        let still = try XCTUnwrap(NightExposurePlanner.plan(tripodInput(.long, maxFrames: 60, stability: .auto, gyro: 0.006)))
        XCTAssertTrue(still.record.tripod)
        XCTAssertEqual(still.longFrames, 48)
        let shaky = try XCTUnwrap(NightExposurePlanner.plan(tripodInput(.long, maxFrames: 30, stability: .auto, gyro: 0.045)))
        XCTAssertFalse(shaky.record.tripod)
        XCTAssertLessThanOrEqual(shaky.longFrames, 30)
    }

    func testHandheldIgnoresTripodLength() throws {
        for length in TripodLength.allCases {
            var i = input(iso: 12096, shutter: 1.0 / 15, preview: nil, tripod: false, gyro: 0.045, maxFrames: 30)
            i.tripodLength = length
            let plan = try XCTUnwrap(NightExposurePlanner.plan(i))
            XCTAssertFalse(plan.record.tripod)
            XCTAssertEqual(plan.record.totalExposureTargetSeconds, 4, accuracy: 1e-9)
            XCTAssertEqual(plan.longFrames, 30) // 4 s / (1/30 s) = 120 wanted, capped at the handheld 30
        }
        for e in [100.0, 1600.0, 100_000.0] {
            let std = NightExposurePlanner.totalExposureTarget(exposure: e, tripod: false, tripodLength: .standard)
            XCTAssertEqual(NightExposurePlanner.totalExposureTarget(exposure: e, tripod: false, tripodLength: .extraLong), std, accuracy: 1e-9)
        }
    }

    func testHandheldShutterCapFromGyro() throws {
        XCTAssertEqual(NightExposurePlanner.handheldShutterCap(gyroRMS: nil), 0.1, accuracy: 1e-9)
        // f = 4032 * 24 / 36 = 2688 px; 4 px / (0.02 rad/s * 2688) = 0.0744 s.
        XCTAssertEqual(NightExposurePlanner.handheldShutterCap(gyroRMS: 0.02), 4.0 / (0.02 * 2688), accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.handheldShutterCap(gyroRMS: 1.0), 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(NightExposurePlanner.handheldShutterCap(gyroRMS: 0.0001), 0.25, accuracy: 1e-9)

        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: stats(mean: 0.03, p99: 0.2),
                                                                 tripod: false, gyro: 0.02, maxFrames: 100)))
        XCTAssertEqual(plan.shutter, 4.0 / (0.02 * 2688), accuracy: 1e-9)
        XCTAssertEqual(plan.iso, 3200, accuracy: 1e-9)
        // Handheld budget 4 s at ~0.074 s -> 54 frames.
        XCTAssertEqual(plan.longFrames, Int((4.0 / plan.shutter).rounded(.up)))
        XCTAssertGreaterThan(plan.longFrames, 16)
    }

    func testProtectHighlightsAppendsShortFrames() throws {
        let p = stats(mean: 0.03, p99: 0.2)
        let plan = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 16, protect: true)))
        XCTAssertEqual(plan.shortFrames, 3)
        XCTAssertEqual(plan.totalFrames, 19)
        XCTAssertEqual(plan.shortISO, plan.iso, accuracy: 1e-9)
        XCTAssertEqual(plan.shortShutter, plan.shutter / 8, accuracy: 1e-12)
        let few = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 4, protect: true)))
        XCTAssertEqual(few.shortFrames, 2)
        let off = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 12096, shutter: 1.0 / 15, preview: p, maxFrames: 4)))
        XCTAssertEqual(off.shortFrames, 0)
    }

    func testShortFramesTakeISOWhenShutterFloors() throws {
        let tight = NightExposurePlanner.Limits(minISO: 50, maxISO: 3200, minShutter: 0.001, maxShutter: 1, aeMaxShutter: nil)
        var i = input(iso: 100, shutter: 0.004, protect: true) // E = 0.2 -> 1/250 s at ISO 50; short 1/2000 < floor
        i.limits = tight
        let plan = try XCTUnwrap(NightExposurePlanner.plan(i))
        XCTAssertEqual(plan.shortShutter, 0.001, accuracy: 1e-12)
        XCTAssertEqual(plan.shortISO, 50, accuracy: 1e-9) // cannot go below min ISO
    }

    func testPreviewStatsFromHistogram() throws {
        var h = [Int](repeating: 0, count: 256)
        h[0] = 98; h[255] = 2
        let s = try XCTUnwrap(PreviewLumaStats.fromHistogram(h, iso: 100, shutter: 0.01, timestamp: 0))
        XCTAssertEqual(s.meanLinear, 0.02, accuracy: 1e-9)
        XCTAssertEqual(s.p99Linear, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s.clippedFraction, 0.02, accuracy: 1e-9)

        // Mid-grey 18% linear encodes to ~118 in sRGB.
        var g = [Int](repeating: 0, count: 256)
        g[118] = 10
        let gs = try XCTUnwrap(PreviewLumaStats.fromHistogram(g, iso: 100, shutter: 0.01, timestamp: 0))
        XCTAssertEqual(gs.meanLinear, 0.18, accuracy: 0.005)

        // Video range: code 235 is white.
        var v = [Int](repeating: 0, count: 256)
        v[235] = 1
        let vs = try XCTUnwrap(PreviewLumaStats.fromHistogram(v, blackCode: 16, whiteCode: 235, iso: 1, shutter: 1, timestamp: 0))
        XCTAssertEqual(vs.meanLinear, 1.0, accuracy: 1e-9)
    }

    func testComputeSamplesPlane() throws {
        let w = 64, h = 32
        var plane = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w where x >= 32 { plane[y * w + x] = 255 } }
        let s = try XCTUnwrap(plane.withUnsafeBufferPointer {
            PreviewLumaStats.compute(luma: $0.baseAddress!, width: w, height: h, bytesPerRow: w, step: 4,
                                     iso: 100, shutter: 0.01, timestamp: 0)
        })
        XCTAssertEqual(s.meanLinear, 0.5, accuracy: 1e-9)
    }

    func testManifestDecodesWithoutNewFields() throws {
        let json = """
        {"burstID":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":"2025-01-01T00:00:00Z","tripod":true,
         "deviceIdentifier":"iPhone17,1","osVersion":"18.5","appVersion":"1","cameraPosition":"back-wide",
         "mode":"bayer-fixed","plannedFrames":16,"failedFrames":0,"mismatchedFrames":0,"frames":[],
         "diagnostics":false,"schemaVersion":1,"captureDurationSeconds":16}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let m = try decoder.decode(BurstManifest.self, from: Data(json.utf8))
        XCTAssertNil(m.nightPlan)
        XCTAssertNil(m.proRAW)
        XCTAssertNil(m.shortFrames)
    }

    func testNightPlanRecordDecodesWithoutNewFields() throws {
        let p = try XCTUnwrap(NightExposurePlanner.plan(input(iso: 1600, shutter: 0.05))).record
        let enc = JSONEncoder()
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: enc.encode(p)) as? [String: Any])
        for k in ["stabilityMode", "detectedStill", "unknownDeficit", "wantedFrames", "isoCeiling", "isoCeilingSetting", "isoEscalated"] { obj[k] = nil }
        let old = try JSONDecoder().decode(NightPlanRecord.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(old.stabilityMode)
        XCTAssertEqual(old.tripod, p.tripod)
    }
}
