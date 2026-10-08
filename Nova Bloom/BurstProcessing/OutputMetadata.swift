//
//  OutputMetadata.swift
//  Nova Bloom
//
//  EXIF/TIFF/GPS metadata for the rendered output (HEIC/TIFF tone image). The pixels come out of
//  `OutputWriter` with an orientation only, so after rendering the file is rewritten losslessly
//  (`CGImageDestinationCopyImageSource`, no re-encode) with the capture metadata of the reference
//  frame: date, make/model, lens, focal length, aperture, ISO, per-frame shutter, and an
//  ImageDescription/UserComment that states the stack ("Nova Bloom: 24 x 1 s, 24 s total").
//
//  `properties(for:)` is pure (ImageIO-style dictionaries in and out) so it is unit tested;
//  `embed` does the file work. Pure Foundation + ImageIO: also compiled into tools/nbproc.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OutputMetadata {
    static let software = "Nova Bloom"

    struct Input {
        /// `CGImageSourceCopyPropertiesAtIndex` of the reference frame's DNG ({Exif}, {TIFF}, {GPS} ...).
        var source: [String: Any]
        /// Actual ISO / shutter of the reference frame (sidecar actualISO / actualExposure), used when
        /// the DNG dictionary lacks them.
        var iso: Double?
        var shutter: Double?
        var framesMerged: Int
        /// Sum of the merged frames' exposure times, seconds.
        var totalExposure: Double
        var appVersion: String? = nil
        /// Used for OffsetTime* (the DNG carries no zone). Local capture time is assumed.
        var timeZone: TimeZone = .current
    }

    // MARK: - Pure builder

    /// "Nova Bloom: 24 x 1 s (24 s total)". Shutter formatted as 1/30 s below a quarter second.
    static func description(frames: Int, shutter: Double, total: Double) -> String {
        let per = shutterText(shutter)
        guard frames > 1 else { return "\(software): 1 x \(per)" }
        return "\(software): \(frames) x \(per) (\(durationText(total)) total)"
    }

    static func shutterText(_ seconds: Double) -> String {
        guard seconds > 0 else { return "0 s" }
        if seconds < 0.25 { return "1/\(Int((1 / seconds).rounded())) s" }
        return "\(numberText(seconds)) s"
    }

    static func durationText(_ seconds: Double) -> String { "\(numberText(seconds)) s" }

    private static func numberText(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? String(Int(r)) : String(format: "%.1f", r)
    }

    static func offsetString(seconds: Int) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let a = abs(seconds)
        return String(format: "%@%02d:%02d", sign, a / 3600, (a % 3600) / 60)
    }

    /// ImageIO property dictionary ({TIFF}, {Exif}, optional {GPS}) for the output.
    static func properties(for input: Input) -> [String: Any] {
        let srcExif = input.source[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let srcTIFF = input.source[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        let srcGPS = input.source[kCGImagePropertyGPSDictionary as String] as? [String: Any]

        let exifKey: (CFString) -> String = { $0 as String }
        var exif: [String: Any] = [:]
        var tiff: [String: Any] = [:]

        // Copied as is when present in the source frame.
        let copied: [CFString] = [
            kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized,
            kCGImagePropertyExifSubsecTimeOriginal, kCGImagePropertyExifSubsecTimeDigitized,
            kCGImagePropertyExifOffsetTime, kCGImagePropertyExifOffsetTimeOriginal, kCGImagePropertyExifOffsetTimeDigitized,
            kCGImagePropertyExifLensMake, kCGImagePropertyExifLensModel, kCGImagePropertyExifLensSpecification,
            kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm,
            kCGImagePropertyExifFNumber, kCGImagePropertyExifApertureValue,
            kCGImagePropertyExifMeteringMode, kCGImagePropertyExifWhiteBalance, kCGImagePropertyExifFlash,
            kCGImagePropertyExifSceneType, kCGImagePropertyExifExposureMode, kCGImagePropertyExifExposureProgram,
            kCGImagePropertyExifExposureBiasValue, kCGImagePropertyExifBrightnessValue,
        ]
        for key in copied {
            if let v = srcExif[exifKey(key)] { exif[exifKey(key)] = v }
        }

        // Date: fall back to the TIFF date, then nothing.
        if exif[exifKey(kCGImagePropertyExifDateTimeOriginal)] == nil,
           let d = srcTIFF[kCGImagePropertyTIFFDateTime as String] {
            exif[exifKey(kCGImagePropertyExifDateTimeOriginal)] = d
            exif[exifKey(kCGImagePropertyExifDateTimeDigitized)] = d
        }
        // Time zone offsets: the DNG carries none, assume the device's current zone.
        if let date = exif[exifKey(kCGImagePropertyExifDateTimeOriginal)] as? String {
            if exif[exifKey(kCGImagePropertyExifOffsetTimeOriginal)] == nil {
                let offset = offsetString(seconds: offsetSeconds(forExifDate: date, in: input.timeZone))
                exif[exifKey(kCGImagePropertyExifOffsetTime)] = offset
                exif[exifKey(kCGImagePropertyExifOffsetTimeOriginal)] = offset
                exif[exifKey(kCGImagePropertyExifOffsetTimeDigitized)] = offset
            }
        }

        // Exposure: per-frame shutter and ISO of the reference frame (what the sensor actually did).
        let shutter = input.shutter ?? (srcExif[exifKey(kCGImagePropertyExifExposureTime)] as? Double)
        if let shutter, shutter > 0 {
            exif[exifKey(kCGImagePropertyExifExposureTime)] = shutter
            exif[exifKey(kCGImagePropertyExifShutterSpeedValue)] = -log2(shutter)
        }
        var iso = input.iso
        if iso == nil {
            if let arr = srcExif[exifKey(kCGImagePropertyExifISOSpeedRatings)] as? [Any], let first = arr.first {
                iso = (first as? NSNumber)?.doubleValue
            }
        }
        if let iso, iso > 0 { exif[exifKey(kCGImagePropertyExifISOSpeedRatings)] = [Int(iso.rounded())] }
        if exif[exifKey(kCGImagePropertyExifApertureValue)] == nil,
           let f = (exif[exifKey(kCGImagePropertyExifFNumber)] as? NSNumber)?.doubleValue, f > 0 {
            exif[exifKey(kCGImagePropertyExifApertureValue)] = 2 * log2(f)
        }

        let text = description(frames: input.framesMerged, shutter: shutter ?? 0, total: input.totalExposure)
        exif[exifKey(kCGImagePropertyExifUserComment)] = text

        // Always the stack, never the burst's EXIF programme claims: manual exposure.
        exif[exifKey(kCGImagePropertyExifExposureProgram)] = 1
        exif[exifKey(kCGImagePropertyExifExposureMode)] = 1

        if let make = srcTIFF[kCGImagePropertyTIFFMake as String] { tiff[kCGImagePropertyTIFFMake as String] = make }
        if let model = srcTIFF[kCGImagePropertyTIFFModel as String] { tiff[kCGImagePropertyTIFFModel as String] = model }
        tiff[kCGImagePropertyTIFFSoftware as String] = input.appVersion.map { "\(software) \($0)" } ?? software
        tiff[kCGImagePropertyTIFFImageDescription as String] = text
        if let d = exif[exifKey(kCGImagePropertyExifDateTimeOriginal)] { tiff[kCGImagePropertyTIFFDateTime as String] = d }

        var result: [String: Any] = [
            kCGImagePropertyExifDictionary as String: exif,
            kCGImagePropertyTIFFDictionary as String: tiff,
        ]
        if let gps = srcGPS, !gps.isEmpty { result[kCGImagePropertyGPSDictionary as String] = gps }
        return result
    }

    /// UTC offset (seconds) of `zone` at the local time written as "yyyy:MM:dd HH:mm:ss".
    static func offsetSeconds(forExifDate text: String, in zone: TimeZone) -> Int {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let date = f.date(from: text) ?? Date()
        return zone.secondsFromGMT(for: date)
    }

    // MARK: - File work

    /// Properties of `dngURL` (empty when unreadable).
    static func sourceProperties(ofImageAt url: URL) -> [String: Any] {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return [:] }
        return p
    }

    /// Rewrites the image at `url` with `properties` merged in, without re-encoding the pixels.
    /// The existing orientation and colour profile stay. Returns false (file untouched) on any failure.
    @discardableResult
    static func embed(_ properties: [String: Any], intoImageAt url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return false }
        // JPEG/TIFF keep the orientation in the EXIF/TIFF block that the new metadata replaces: restate it.
        var properties = properties
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let orientation = props[kCGImagePropertyOrientation] as? Int {
            var tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
            tiff[kCGImagePropertyTIFFOrientation as String] = orientation
            properties[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        guard let metadata = metadataTags(from: properties) else { return false }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".meta-\(UUID().uuidString)-\(url.lastPathComponent)")
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, type, 1, nil) else { return false }
        var error: Unmanaged<CFError>?
        let options: [CFString: Any] = [kCGImageDestinationMetadata: metadata]
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, &error) else {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
            return true
        } catch {
            try? FileManager.default.removeItem(at: temp)
            return false
        }
    }

    /// Reads the reference DNG, builds the dictionary and embeds it into the outputs' tone image.
    static func embed(into outputs: [URL], referenceDNG: URL, iso: Double?, shutter: Double?,
                      framesMerged: Int, totalExposure: Double, appVersion: String? = nil) {
        let input = Input(source: sourceProperties(ofImageAt: referenceDNG), iso: iso, shutter: shutter,
                          framesMerged: framesMerged, totalExposure: totalExposure, appVersion: appVersion)
        let props = properties(for: input)
        for url in outputs { embed(props, intoImageAt: url) }
    }

    /// ImageIO converts a property dictionary into XMP/EXIF tags when it is written with an image, and
    /// reads them back as `CGImageMetadata`: a 1x1 carrier JPEG does that conversion for us (GPS included).
    static func metadataTags(from properties: [String: Any]) -> CGImageMetadata? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest),
              let src = CGImageSourceCreateWithData(data, nil),
              let all = CGImageSourceCopyMetadataAtIndex(src, 0, nil),
              let result = CGImageMetadataCreateMutable() as CGMutableImageMetadata? else { return nil }
        // Drop the carrier's own geometry (and anything that would contradict the real image).
        CGImageMetadataEnumerateTagsUsingBlock(all, nil, nil) { path, tag in
            let p = path as String
            if p.contains("Dimension") {
                return true
            }
            CGImageMetadataSetTagWithPath(result, nil, path, tag)
            return true
        }
        return result
    }
}
