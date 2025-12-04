//
//  ProcessedOutputTests.swift
//  Nova BloomTests
//

import XCTest
@testable import Nova_Bloom

final class ProcessedOutputTests: XCTestCase {
    func testProcessedOutputStoresSettings() throws {
        let controller = PersistenceController(inMemory: true)
        let context = controller.container.viewContext

        let burst = BurstSession(context: context)
        burst.id = UUID()
        burst.timestamp = Date()
        burst.totalFrames = 0
        burst.highlightFrames = 0
        burst.highlightExposureBias = 0

        var settings = ProcessingSettings()
        settings.enableVST = false
        settings.denoiseStrength = 0.42
        settings.toneCurve = .reinhard
        settings.outputFormat = .tiff

        let output = try ProcessedOutput.insert(in: context,
                                                previewURL: nil,
                                                linearURL: nil,
                                                toneMappedURL: nil,
                                                settings: settings,
                                                burst: burst)

        XCTAssertEqual(output.decodedSettings, settings)
        XCTAssertTrue(output.settingsSummary.contains("Reinhard"))
    }
}




