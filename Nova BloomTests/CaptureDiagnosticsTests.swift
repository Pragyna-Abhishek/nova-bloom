//
//  CaptureDiagnosticsTests.swift
//  Nova BloomTests
//

import XCTest
@testable import Nova_Bloom

final class CaptureDiagnosticsTests: XCTestCase {
    func testExposureMatchTolerance() {
        XCTAssertTrue(CaptureDiagnostics.matches(requestedISO: 800, requestedShutter: 0.1, actualISO: 805, actualExposure: 0.101))
        XCTAssertFalse(CaptureDiagnostics.matches(requestedISO: 800, requestedShutter: 0.1, actualISO: 400, actualExposure: 0.1))
        XCTAssertFalse(CaptureDiagnostics.matches(requestedISO: 800, requestedShutter: 0.1, actualISO: nil, actualExposure: 0.1))
    }

    func testFourCCString() {
        XCTAssertEqual(CaptureDiagnostics.fourCCString(0x67726234), "grb4")
    }

    func testJSONValueRoundTrip() throws {
        let value = JSONValue.from(["BlackLevel": [64, 64, 64, 64], "Name": "x", "Flag": true] as [String: Any])!
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: data), value)
    }

    func testAnalyzeDarkRecoversChannelMeanAndHotPixel() throws {
        let w = 64, h = 64
        var rng = SystemRandomNumberGenerator()
        var samples = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let channelMean = 500.0 + Double((y & 1) * 2 + (x & 1)) * 10
                let noise = Double.random(in: -3...3, using: &rng)
                samples[y * w + x] = UInt16(channelMean + noise)
            }
        }
        samples[10 * w + 10] = 5000
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        let result = try XCTUnwrap(NoiseCalibration.analyzeDark(cfa: data, width: w, height: h))
        XCTAssertEqual(result.stats.mean[0], 500, accuracy: 6)   // the 5000 hot pixel adds ~4.4 to its channel mean
        XCTAssertEqual(result.stats.mean[3], 530, accuracy: 3)
        XCTAssertTrue(result.hotPixels.contains(10 * w + 10))
    }

    func testFourteenBitBufferScalesTwelveBitDNGLevels() throws {
        let pb = PixelBufferInfo(available: true, fourCC: "bgg4", cfaPattern: "BGGR", bitDepth: 14,
                                 width: 4224, height: 3024, bytesPerRow: 8448, cfaFile: "f.cfa",
                                 sampleMin: 0, sampleMax: 3000, sampleMean: 2190)
        let record = CaptureFrameRecord(
            index: 0, role: "anchor", requestedISO: 800, requestedShutter: 1.0 / 30,
            actualISO: 800, actualExposure: 1.0 / 30, deviceISO: nil, deviceExposure: nil,
            exposureMatchesRequest: true, lensPosition: nil, rawPixelFormat: nil, isProRAW: false,
            photoTimestamp: 0, intervalFromPrevious: nil, thermalState: "nominal", dngFile: nil,
            pixelBuffer: pb,
            dng: ["BlackLevel": .array([.number(528)]), "WhiteLevel": .array([.number(4095)]),
                  "DefaultCropSize": .array([.number(4032), .number(3024)]),
                  "ActiveArea": .array([.number(0), .number(0), .number(3024), .number(4032)])],
            exif: nil, errorDescription: nil)
        let info = try XCTUnwrap(BayerFrameInfo.make(from: record))
        XCTAssertEqual(info.blackLevel, 2113.5)
        XCTAssertEqual(info.whiteLevel, 16380)
        // iPhone 16 Pro: the 192 padding columns are on the right, the image starts at column 0.
        XCTAssertEqual(info.cropX, 0)
        XCTAssertEqual(info.cropY, 0)
        XCTAssertEqual(info.activeWidth, 4032)
    }
}
