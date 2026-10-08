//
//  CameraBehaviorTests.swift
//  Nova BloomTests
//
//  Camera-like behaviour: auto-process decision, settings defaults, output EXIF metadata.
//

import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import Nova_Bloom

final class CameraBehaviorTests: XCTestCase {
    // MARK: Settings defaults

    func testPreferencesDefaultOn() {
        let defaults = UserDefaults(suiteName: "CameraBehaviorTests-\(UUID().uuidString)")!
        XCTAssertTrue(CameraPreferences.autoProcess(defaults))
        XCTAssertTrue(CameraPreferences.saveToPhotos(defaults))
        defaults.set(false, forKey: CameraPreferences.autoProcessKey)
        defaults.set(false, forKey: CameraPreferences.saveToPhotosKey)
        XCTAssertFalse(CameraPreferences.autoProcess(defaults))
        XCTAssertFalse(CameraPreferences.saveToPhotos(defaults))
    }

    // MARK: Auto-process decision

    func testAutoProcessDecision() {
        func go(_ status: BurstStatus, _ frames: Int, diag: Bool = false, on: Bool = true) -> Bool {
            AutoProcessPolicy.shouldProcess(enabled: on, status: status, frames: frames, isDiagnostic: diag)
        }
        XCTAssertTrue(go(.complete, 24))
        XCTAssertTrue(go(.cancelled, 3))
        XCTAssertFalse(go(.cancelled, 2))
        XCTAssertFalse(go(.complete, 0))
        XCTAssertFalse(go(.complete, 24, diag: true))
        XCTAssertFalse(go(.complete, 24, on: false))
        XCTAssertFalse(go(.interrupted, 24))
        XCTAssertFalse(go(.capturing, 24))
        let burst = FinishedBurst(id: UUID(), status: .complete, frames: 10, isDiagnostic: false)
        XCTAssertTrue(AutoProcessPolicy.shouldProcess(burst, enabled: true))
        XCTAssertFalse(AutoProcessPolicy.shouldProcess(burst, enabled: false))
    }

    // MARK: Output metadata

    private func sourceProperties(gps: Bool = false) -> [String: Any] {
        var p: [String: Any] = [
            kCGImagePropertyTIFFDictionary as String: [
                kCGImagePropertyTIFFMake as String: "Apple", kCGImagePropertyTIFFModel as String: "iPhone 16 Pro",
                kCGImagePropertyTIFFSoftware as String: "27.0",
            ],
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifDateTimeOriginal as String: "2026:10:07 19:14:00",
                kCGImagePropertyExifLensMake as String: "Apple",
                kCGImagePropertyExifLensModel as String: "iPhone 16 Pro back camera 6.765mm f/1.78",
                kCGImagePropertyExifFocalLength as String: 6.765,
                kCGImagePropertyExifFocalLenIn35mmFilm as String: 24,
                kCGImagePropertyExifFNumber as String: 1.78,
                kCGImagePropertyExifExposureTime as String: 0.0333,
                kCGImagePropertyExifISOSpeedRatings as String: [3200],
            ],
        ]
        if gps { p[kCGImagePropertyGPSDictionary as String] = [kCGImagePropertyGPSLatitude as String: 37.5] }
        return p
    }

    private func exif(_ props: [String: Any]) -> [String: Any] { props[kCGImagePropertyExifDictionary as String] as! [String: Any] }
    private func tiff(_ props: [String: Any]) -> [String: Any] { props[kCGImagePropertyTIFFDictionary as String] as! [String: Any] }

    func testMetadataDictionary() {
        let utc = TimeZone(secondsFromGMT: -7 * 3600)!
        let input = OutputMetadata.Input(source: sourceProperties(), iso: 400, shutter: 1.0, framesMerged: 24,
                                         totalExposure: 24, appVersion: nil, timeZone: utc)
        let p = OutputMetadata.properties(for: input)
        let e = exif(p), t = tiff(p)
        XCTAssertEqual(e[kCGImagePropertyExifDateTimeOriginal as String] as? String, "2026:10:07 19:14:00")
        XCTAssertEqual(e[kCGImagePropertyExifOffsetTimeOriginal as String] as? String, "-07:00")
        XCTAssertEqual(e[kCGImagePropertyExifLensModel as String] as? String, "iPhone 16 Pro back camera 6.765mm f/1.78")
        XCTAssertEqual(e[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int, 24)
        XCTAssertEqual(e[kCGImagePropertyExifFNumber as String] as? Double, 1.78)
        // Per-frame values of the reference, not the DNG's rounded ones.
        XCTAssertEqual(e[kCGImagePropertyExifExposureTime as String] as? Double, 1.0)
        XCTAssertEqual(e[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], [400])
        XCTAssertEqual(e[kCGImagePropertyExifShutterSpeedValue as String] as? Double ?? 9, 0, accuracy: 1e-9)
        XCTAssertEqual(e[kCGImagePropertyExifApertureValue as String] as? Double ?? 0, 2 * log2(1.78), accuracy: 1e-9)
        XCTAssertEqual(e[kCGImagePropertyExifUserComment as String] as? String, "Nova Bloom: 24 x 1 s (24 s total)")
        XCTAssertEqual(t[kCGImagePropertyTIFFMake as String] as? String, "Apple")
        XCTAssertEqual(t[kCGImagePropertyTIFFModel as String] as? String, "iPhone 16 Pro")
        XCTAssertEqual(t[kCGImagePropertyTIFFSoftware as String] as? String, "Nova Bloom")
        XCTAssertEqual(t[kCGImagePropertyTIFFImageDescription as String] as? String, "Nova Bloom: 24 x 1 s (24 s total)")
        XCTAssertNil(p[kCGImagePropertyGPSDictionary as String], "no GPS unless the source has it")
    }

    func testMetadataFallbacksAndGPS() {
        var source = sourceProperties(gps: true)
        source[kCGImagePropertyExifDictionary as String] = [kCGImagePropertyExifISOSpeedRatings as String: [800],
                                                            kCGImagePropertyExifExposureTime as String: 0.5]
        source[kCGImagePropertyTIFFDictionary as String] = [kCGImagePropertyTIFFDateTime as String: "2026:01:02 03:04:05"]
        let input = OutputMetadata.Input(source: source, iso: nil, shutter: nil, framesMerged: 1, totalExposure: 0.5,
                                         appVersion: "1.2", timeZone: TimeZone(secondsFromGMT: 3600 * 5 + 1800)!)
        let p = OutputMetadata.properties(for: input)
        let e = exif(p)
        XCTAssertEqual(e[kCGImagePropertyExifDateTimeOriginal as String] as? String, "2026:01:02 03:04:05")
        XCTAssertEqual(e[kCGImagePropertyExifOffsetTime as String] as? String, "+05:30")
        XCTAssertEqual(e[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], [800])
        XCTAssertEqual(e[kCGImagePropertyExifExposureTime as String] as? Double, 0.5)
        XCTAssertEqual(tiff(p)[kCGImagePropertyTIFFSoftware as String] as? String, "Nova Bloom 1.2")
        XCTAssertNil(tiff(p)[kCGImagePropertyTIFFMake as String])
        XCTAssertNotNil(p[kCGImagePropertyGPSDictionary as String])
        XCTAssertEqual(e[kCGImagePropertyExifUserComment as String] as? String, "Nova Bloom: 1 x 0.5 s")
    }

    func testDescriptionFormatting() {
        XCTAssertEqual(OutputMetadata.description(frames: 14, shutter: 4, total: 56), "Nova Bloom: 14 x 4 s (56 s total)")
        XCTAssertEqual(OutputMetadata.description(frames: 12, shutter: 1.0 / 30, total: 0.4), "Nova Bloom: 12 x 1/30 s (0.4 s total)")
        XCTAssertEqual(OutputMetadata.offsetString(seconds: -3600 * 8), "-08:00")
    }

    func testEmbedKeepsPixelsAndOrientation() throws {
        // A small JPEG with orientation 6 stands in for the HEIC (the encoder may be missing on simulators).
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.4, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let input = OutputMetadata.Input(source: sourceProperties(), iso: 3200, shutter: 1, framesMerged: 24, totalExposure: 24)
        XCTAssertTrue(OutputMetadata.embed(OutputMetadata.properties(for: input), intoImageAt: url))

        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [String: Any]
        XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, 32)
        XCTAssertEqual(props[kCGImagePropertyOrientation as String] as? Int, 6)
        let e = exif(props), t = tiff(props)
        XCTAssertEqual(t[kCGImagePropertyTIFFMake as String] as? String, "Apple")
        XCTAssertEqual(t[kCGImagePropertyTIFFSoftware as String] as? String, "Nova Bloom")
        XCTAssertEqual(e[kCGImagePropertyExifLensMake as String] as? String, "Apple")
        XCTAssertEqual((e[kCGImagePropertyExifISOSpeedRatings as String] as? [Int]), [3200])
        XCTAssertEqual(e[kCGImagePropertyExifPixelXDimension as String] as? Int ?? 32, 32, "carrier geometry must not leak")
    }

    func testStartDelayDefaultAndPersistence() {
        let suite = UserDefaults(suiteName: "nb.test.startdelay")!
        suite.removePersistentDomain(forName: "nb.test.startdelay")
        XCTAssertEqual(StartDelay.stored(suite), .three)
        StartDelay.ten.save(suite)
        XCTAssertEqual(StartDelay.stored(suite), .ten)
        StartDelay.off.save(suite)
        XCTAssertEqual(StartDelay.stored(suite), .off)
        suite.set(7, forKey: StartDelay.key)
        XCTAssertEqual(StartDelay.stored(suite), .three)
        XCTAssertEqual(StartDelay.three.seconds(diagnostics: true), 0)
        XCTAssertEqual(StartDelay.three.seconds(diagnostics: false), 3)
    }

    func testSaveWatchdogDecision() {
        XCTAssertFalse(SaveWatchdog.isStalled(pending: 0, secondsSinceProgress: 1000))
        XCTAssertFalse(SaveWatchdog.isStalled(pending: 2, secondsSinceProgress: SaveWatchdog.stallLimit - 1))
        XCTAssertTrue(SaveWatchdog.isStalled(pending: 1, secondsSinceProgress: SaveWatchdog.stallLimit))
    }

    func testSaveTrackerBalanceAndProgress() {
        let t = SaveTracker()
        t.begin(); t.begin()
        XCTAssertEqual(t.pending, 2)
        t.end()
        XCTAssertEqual(t.pending, 1)
        XCTAssertLessThan(t.secondsSinceProgress(), 5)
        t.end()
        XCTAssertEqual(t.pending, 0)
        XCTAssertEqual(t.group.wait(timeout: .now() + 1), .success)
    }
}
