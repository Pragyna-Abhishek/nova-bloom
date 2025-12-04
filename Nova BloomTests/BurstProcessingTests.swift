//
//  BurstProcessingTests.swift
//  Nova BloomTests
//

import XCTest
@testable import Nova_Bloom

final class BurstProcessingTests: XCTestCase {

    func testExposureScaleMonotonicity() {
        let short = ExposureParams(exposureSeconds: 1.0 / 60.0, iso: 200, evBias: 0)
        let long = ExposureParams(exposureSeconds: 1.0, iso: 800, evBias: 0)
        XCTAssertGreaterThan(long.radiometricScale, short.radiometricScale)
    }

    func testProcessingSettingsRoundTrip() throws {
        var settings = ProcessingSettings.default
        settings.enableIMUSeed = false
        settings.maxFrameCount = 8
        settings.outputFormat = .tiff
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ProcessingSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
    }

    func testMotionThresholdPersistence() throws {
        var settings = ProcessingSettings()
        settings.motionRejectionThreshold = 0.37
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ProcessingSettings.self, from: data)
        XCTAssertEqual(decoded.motionRejectionThreshold, 0.37, accuracy: 0.0001)
    }
}


