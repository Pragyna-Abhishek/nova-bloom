//
//  RawRenderer.swift
//  Nova Bloom
//
//  Minimal own renderer for the merged half-res RGGB planes (Phase 3). No Apple ISP and no
//  Core Image: the math lives in ColorPipeline.swift (RawRenderMath); this file adds the
//  CGImage / HEIC / JPEG / TIFF output. Phase 6 replaces this with a full-resolution
//  demosaic and a proper finishing chain.
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct RawRenderer {
    struct Output {
        let previewURL: URL      // JPEG
        let linearURL: URL       // 16-bit linear sRGB TIFF (after exposure gain)
        let toneMappedURL: URL   // HEIC / TIFF per settings
        let cgImage: CGImage     // tone-mapped sRGB image (unoriented)
        let exposureGain: Double
    }

    /// Renders and writes the outputs into `directory`.
    func render(merged: MergedBayer,
                info: BayerFrameInfo,
                settings: ProcessingSettings,
                orientation: Int32 = 1,
                directory: URL) throws -> Output {
        let rendered = RawRenderMath.render(planes: merged.planes, width: merged.width, height: merged.height,
                                            options: RenderOptions(asShotNeutral: info.asShotNeutral,
                                                                   colorMatrix: info.colorMatrix2.count >= 9 ? info.colorMatrix2 : info.colorMatrix1,
                                                                   exposureEV: settings.toneMapExposure))
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB),
              let image = Self.makeImage(rgba8: rendered.rgba8, width: rendered.width, height: rendered.height, space: srgb),
              let linearImage = Self.makeImage16(rgba16: rendered.linear16, width: rendered.width, height: rendered.height, space: linearSpace) else {
            throw NSError(domain: "RawRenderer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Unable to create image"])
        }
        let id = UUID().uuidString
        let linearURL = directory.appendingPathComponent("\(id)-linear.tiff")
        let toneURL = directory.appendingPathComponent("\(id)-tone.\(settings.outputFormat.fileExtension)")
        let previewURL = directory.appendingPathComponent("\(id)-preview.jpg")

        try Self.write(linearImage, to: linearURL, type: UTType.tiff, orientation: orientation, quality: nil)
        switch settings.outputFormat {
        case .heif:
            do { try Self.write(image, to: toneURL, type: UTType.heic, orientation: orientation, quality: 0.92) }
            catch { try Self.write(image, to: toneURL, type: UTType.jpeg, orientation: orientation, quality: 0.92) }
        case .tiff, .dng:
            try Self.write(image, to: toneURL, type: UTType.tiff, orientation: orientation, quality: nil)
        }
        try Self.write(image, to: previewURL, type: UTType.jpeg, orientation: orientation, quality: 0.9)
        return Output(previewURL: previewURL, linearURL: linearURL, toneMappedURL: toneURL,
                      cgImage: image, exposureGain: rendered.exposureGain)
    }

    /// EXIF orientation of a DNG/JPEG file (1 if unknown). Reads metadata only.
    static func orientation(ofImageAt url: URL) -> Int32 {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let o = props[kCGImagePropertyOrientation] as? Int32 else { return 1 }
        return o
    }

    private static func makeImage(rgba8: [UInt8], width: Int, height: Int, space: CGColorSpace) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(rgba8) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func makeImage16(rgba16: [UInt16], width: Int, height: Int, space: CGColorSpace) -> CGImage? {
        let data = rgba16.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        return CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: width * 8,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private static func write(_ image: CGImage, to url: URL, type: UTType, orientation: Int32, quality: Double?) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw NSError(domain: "RawRenderer", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot create \(type.identifier) destination"])
        }
        var props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "RawRenderer", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to write \(url.lastPathComponent)"])
        }
    }
}
