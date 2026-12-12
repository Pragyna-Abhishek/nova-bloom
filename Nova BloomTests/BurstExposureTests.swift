//
//  BurstExposureTests.swift
//  Nova BloomTests
//
//  Raw-domain exposure scale, dominant-exposure planning (a mismatched frame 0 must never be the reference
//  or dominate the merge) and the still-phone alignment guard.
//

import XCTest
import simd
@testable import Nova_Bloom

final class BurstExposureTests: XCTestCase {

    private func info(iso: Double, shutter: Double, baseline: Double?, matches: Bool = true,
                      role: String? = "long") -> BayerFrameInfo {
        BayerFrameInfo(bufferWidth: 4, bufferHeight: 4, cropX: 0, cropY: 0, activeWidth: 4, activeHeight: 4,
                       pattern: "RGGB", blackLevel: 100, whiteLevel: 1100,
                       iso: iso, exposure: shutter, photoTimestamp: 0,
                       asShotNeutral: [], colorMatrix1: [], colorMatrix2: [],
                       noiseS: nil, noiseO: nil,
                       baselineExposure: baseline, role: role, exposureMatchesRequest: matches)
    }

    private let be3200 = 2.888274908065796
    private let be12500 = 4.807354927062988

    func testAnalogGainFromBaselineExposure() {
        XCTAssertEqual(BurstExposure.analogGain(iso: 3200, baselineExposure: be3200), 432.2, accuracy: 0.5)
        XCTAssertEqual(BurstExposure.analogGain(iso: 12500, baselineExposure: be12500), 446.4, accuracy: 0.5)
        XCTAssertEqual(BurstExposure.analogGain(iso: 100, baselineExposure: 0), 100, accuracy: 1e-9)
    }

    func testAnalogGainFallsBackToCeiling() {
        XCTAssertEqual(BurstExposure.analogGain(iso: 3200, baselineExposure: nil), BurstExposure.analogISOCeiling)
        XCTAssertEqual(BurstExposure.analogGain(iso: 200, baselineExposure: nil), 200)
    }

    func testRawScaleRatioIsNotIsoTimesShutter() {
        let bad = info(iso: 12500, shutter: 1, baseline: be12500)
        let good = info(iso: 3200, shutter: 0.1, baseline: be3200)
        let ratio = BurstExposure.rawScale(bad) / BurstExposure.rawScale(good)
        XCTAssertEqual(ratio, 10.3, accuracy: 0.2)   // ISO x shutter would say 39
        XCTAssertEqual(BurstExposure.gain(from: bad, to: good), 1 / ratio, accuracy: 1e-9)
    }

    func testUniformBurstGainIsExactlyOne() {
        let a = info(iso: 3200, shutter: 1, baseline: be3200)
        XCTAssertEqual(BurstExposure.gain(from: a, to: a), 1.0)
    }

    func testMismatchedFrameZeroIsExcludedAndNeverReference() {
        var infos = [info(iso: 12500, shutter: 1, baseline: be12500, matches: false)]
        infos += (1..<32).map { _ in info(iso: 3200, shutter: 0.1, baseline: be3200) }
        let plan = BurstExposure.plan(infos: infos)
        XCTAssertEqual(plan.excluded, [0])
        XCTAssertEqual(plan.used.count, 31)
        XCTAssertFalse(plan.referenceCandidates.contains(0))
        XCTAssertEqual(plan.referenceCandidates.first, 1)
    }

    func testSlightlyOffIsoMismatchStillExcluded() {
        // 57CBD2BA: 19 frames at ISO 3200 + 1 at ISO 12500, same shutter: raw scales differ by only 3 %.
        var infos = [info(iso: 12500, shutter: 1, baseline: be12500, matches: false)]
        infos += (1..<20).map { _ in info(iso: 3200, shutter: 1, baseline: be3200) }
        XCTAssertEqual(BurstExposure.plan(infos: infos).excluded, [0])
    }

    func testUniformMismatchedBurstIsLeftAlone() {
        let infos = (0..<14).map { _ in info(iso: 3200, shutter: 0.2, baseline: be3200, matches: false) }
        let plan = BurstExposure.plan(infos: infos)
        XCTAssertTrue(plan.excluded.isEmpty)
        XCTAssertEqual(plan.used.count, 14)
        XCTAssertEqual(plan.referenceCandidates.count, 14)
    }

    func testPlannedHighlightBracketStaysAndIsScaled() {
        var infos = (0..<12).map { _ in info(iso: 3200, shutter: 1, baseline: be3200) }
        infos.append(info(iso: 3200, shutter: 0.125, baseline: be3200, role: "short"))
        let plan = BurstExposure.plan(infos: infos)
        XCTAssertTrue(plan.excluded.isEmpty)
        XCTAssertEqual(plan.used.count, 13)
        XCTAssertFalse(plan.referenceCandidates.contains(12))
        XCTAssertEqual(BurstExposure.gain(from: infos[12], to: infos[0]), 8, accuracy: 1e-9)
    }

    // MARK: Still guard

    func testStillGuardReplacesJumpingVectorsOnly() {
        var field = AlignmentField.identity(width: 64, height: 64, tileSize: 16)
        field.vectors = field.vectors.map { _ in SIMD2<Float>(0.2, -0.1) }
        field.confidence = field.confidence.map { _ in 0.9 }
        field.vectors[3] = SIMD2<Float>(25, 4)        // matched the neighbouring slat
        field.vectors[5] = SIMD2<Float>(0.7, 0.0)     // plausible sub-pixel difference
        let (out, replaced) = StillGuard.apply(to: field)
        XCTAssertEqual(replaced, 1)
        XCTAssertEqual(out.vectors[3].x, 0.2, accuracy: 1e-6)
        XCTAssertEqual(out.vectors[5].x, 0.7, accuracy: 1e-6)
    }

    func testStillGuardClampsTranslation() {
        var field = AlignmentField.identity(width: 32, height: 32, tileSize: 16)
        field.vectors = field.vectors.map { _ in SIMD2<Float>(10, 0) }
        let (out, _) = StillGuard.apply(to: field)
        XCTAssertLessThanOrEqual(simd_length(out.vectors[0]), StillGuard.maxTranslation + 1e-5)
    }

    func testRateRMSStillnessWindow() {
        func sample(_ t: Double, _ r: Double) -> GyroSample {
            GyroSample(timestamp: t, attitude: [0, 0, 0, 1], rotationRate: [r, 0, 0], userAcceleration: nil)
        }
        let resting = (0..<100).map { sample(Double($0) * 0.1, 0.004) }
        XCTAssertTrue(StillGuard.isStill(samples: resting, from: 1, to: 8))
        let shaky = (0..<100).map { sample(Double($0) * 0.1, 0.045) }
        XCTAssertFalse(StillGuard.isStill(samples: shaky, from: 1, to: 8))
        XCTAssertFalse(StillGuard.isStill(samples: [], from: 1, to: 8))
    }
}
