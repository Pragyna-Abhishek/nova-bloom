//
//  OutputWriter.swift
//  Nova Bloom
//
//  Writes the rendered 16-bit buffers: Display P3 HEIC (10-bit capable, ICC profile embedded by
//  ImageIO from the CGColorSpace), a downscaled 8-bit P3 JPEG preview, and a 16-bit linear P3 TIFF.
//  EXIF orientation is written as passed in; pixels stay in sensor orientation.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum OutputWriter {
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)
    static let linearP3 = CGColorSpace(name: CGColorSpace.linearDisplayP3)

    /// Zero-copy CGImage over a 16-bit RGBA buffer (the buffer lives as long as the image).
    static func makeImage(_ buffer: PixelBuffer16, space: CGColorSpace) -> CGImage? {
        let info = Unmanaged.passRetained(buffer).toOpaque()
        guard let provider = CGDataProvider(dataInfo: info, data: buffer.pointer, size: buffer.count * 2,
                                            releaseData: { info, _, _ in
                                                if let info { Unmanaged<PixelBuffer16>.fromOpaque(info).release() }
                                            }) else {
            Unmanaged<PixelBuffer16>.fromOpaque(info).release()
            return nil
        }
        let bitmap = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        return CGImage(width: buffer.width, height: buffer.height, bitsPerComponent: 16, bitsPerPixel: 64,
                       bytesPerRow: buffer.bytesPerRow, space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmap),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// 8-bit downscale (long edge <= maxEdge) for previews.
    static func downscaled8(_ image: CGImage, maxEdge: Int, space: CGColorSpace) -> CGImage? {
        let scale = min(1.0, Double(maxEdge) / Double(max(image.width, image.height)))
        let w = max(1, Int((Double(image.width) * scale).rounded())), h = max(1, Int((Double(image.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func write(_ image: CGImage, to url: URL, type: UTType, orientation: Int32, quality: Double?) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw NSError(domain: "OutputWriter", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create \(type.identifier) destination"])
        }
        var props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "OutputWriter", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to write \(url.lastPathComponent)"])
        }
    }

    static func safe(_ label: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.controlCharacters)
        let cleaned = label.components(separatedBy: bad).joined(separator: "_")
        return cleaned.isEmpty ? UUID().uuidString : cleaned
    }

    /// Writes preview JPEG, tone-mapped image (per `settings.outputFormat`) and linear TIFF into `directory`.
    static func writeAll(_ images: RenderedImages, settings: ProcessingSettings, orientation: Int32,
                         directory: URL, label: String) throws -> FullResRenderOutput {
        guard let p3 = displayP3, let lin = linearP3,
              let toneImage = makeImage(images.tone, space: p3),
              let linearImage = makeImage(images.linear, space: lin) else {
            throw NSError(domain: "OutputWriter", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unable to create image"])
        }
        let name = safe(label)
        let linearURL = directory.appendingPathComponent("\(name)-linear.tiff")
        let toneURL = directory.appendingPathComponent("\(name)-tone.\(settings.outputFormat.fileExtension)")
        let previewURL = directory.appendingPathComponent("\(name)-preview.jpg")

        try write(linearImage, to: linearURL, type: .tiff, orientation: orientation, quality: nil)
        switch settings.outputFormat {
        case .heif:
            do { try write(toneImage, to: toneURL, type: .heic, orientation: orientation, quality: 0.92) }
            catch {
                // No HEIC encoder (e.g. some simulators): fall back to a 16-bit TIFF under the same stem.
                try? FileManager.default.removeItem(at: toneURL)
                let fallback = directory.appendingPathComponent("\(name)-tone.tiff")
                try write(toneImage, to: fallback, type: .tiff, orientation: orientation, quality: nil)
                return try finish(images, preview: toneImage, p3: p3, orientation: orientation,
                                  previewURL: previewURL, toneURL: fallback, linearURL: linearURL)
            }
        case .tiff, .dng:
            try write(toneImage, to: toneURL, type: .tiff, orientation: orientation, quality: nil)
        }
        return try finish(images, preview: toneImage, p3: p3, orientation: orientation,
                          previewURL: previewURL, toneURL: toneURL, linearURL: linearURL)
    }

    private static func finish(_ images: RenderedImages, preview: CGImage, p3: CGColorSpace, orientation: Int32,
                               previewURL: URL, toneURL: URL, linearURL: URL) throws -> FullResRenderOutput {
        guard let small = downscaled8(preview, maxEdge: 2048, space: p3) else {
            throw NSError(domain: "OutputWriter", code: -4, userInfo: [NSLocalizedDescriptionKey: "Preview scaling failed"])
        }
        try write(small, to: previewURL, type: .jpeg, orientation: orientation, quality: 0.9)
        return FullResRenderOutput(previewURL: previewURL, toneMappedURL: toneURL, linearURL: linearURL,
                                   width: images.width, height: images.height)
    }
}
