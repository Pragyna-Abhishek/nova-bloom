//
//  AppleRawDevelop.swift
//  Nova Bloom
//
//  Phase 7: develops a DNG (typically the merged DNG from `MergedDNGWriter`) with Apple's raw
//  engine (`CIRAWFilter`) into a Display P3 HEIC (10-bit when available) plus a JPEG preview.
//  Every knob is optional: nil keeps the filter's own default for that file (Apple derives e.g.
//  noise reduction from the DNG's NoiseProfile/ISO, so a merged DNG gets lighter NR automatically).
//

import Foundation
import CoreImage
import CoreGraphics
import ImageIO

enum AppleRawDevelopError: Error, LocalizedError {
    case cannotOpen(URL)
    case noOutput
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .cannotOpen(let url): return "CIRAWFilter cannot open \(url.lastPathComponent)"
        case .noOutput: return "CIRAWFilter produced no image"
        case .writeFailed(let s): return "Develop write failed: \(s)"
        }
    }
}

enum AppleRawDevelop {
    struct Options {
        /// Exposure adjustment in EV (added to the filter's default, which includes BaselineExposure).
        var exposure: Float? = nil
        /// Global tone curve strength, 0 (linear) ... 1 (Apple default look).
        var boostAmount: Float? = nil
        var boostShadowAmount: Float? = nil
        /// Apple's local tone mapping (only applied where supported).
        var localToneMapAmount: Float? = nil
        var luminanceNoiseReduction: Float? = nil
        var colorNoiseReduction: Float? = nil
        var sharpness: Float? = nil
        var contrast: Float? = nil
        var detail: Float? = nil
        /// Disable the DNG's lens correction opcodes.
        var lensCorrection: Bool? = nil

        var heicQuality: Double = 0.92
        var previewMaxEdge: Int = 2048
        var previewQuality: Double = 0.9
        /// Prefer a 10-bit HEIC (falls back to 8-bit if unavailable or failing).
        var tenBit = true

        init() {}
    }

    struct Output {
        var heicURL: URL
        var previewURL: URL?
        var width: Int
        var height: Int
        var tenBit: Bool
    }

    /// The developed image (oriented, extended-range linear working space), or nil if the DNG
    /// cannot be opened.
    static func image(dngURL: URL, options: Options = Options()) -> CIImage? {
        guard let filter = CIRAWFilter(imageURL: dngURL) else { return nil }
        apply(options, to: filter)
        return filter.outputImage
    }

    /// Exposure (EV) that puts the develop's median linear P3 luminance at `target` (the Nova renderer's
    /// night target). The raw engine's tone curve is not linear, so the estimate is refined twice on
    /// a small draft render.
    static func autoExposureEV(dngURL: URL, options: Options = Options(), target: Double = 0.045,
                               context: CIContext? = nil) -> Float {
        let ctx = context ?? CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else { return 0 }
        var ev: Float = options.exposure ?? 0
        for _ in 0..<3 {
            var o = options
            o.exposure = ev
            guard let filter = CIRAWFilter(imageURL: dngURL) else { return ev }
            apply(o, to: filter)
            filter.scaleFactor = 0.0625
            guard let img = filter.outputImage else { return ev }
            let e = img.extent.integral
            let w = Int(e.width), h = Int(e.height)
            guard w > 4, h > 4 else { return ev }
            var px = [Float](repeating: 0, count: w * h * 4)
            ctx.render(img, toBitmap: &px, rowBytes: w * 16, bounds: e, format: .RGBAf, colorSpace: space)
            var lum = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) {
                lum[i] = 0.2289746 * px[4 * i] + 0.6917385 * px[4 * i + 1] + 0.0792869 * px[4 * i + 2]
            }
            lum.sort()
            let median = Double(max(lum[lum.count / 2], 1e-6))
            let step = Float(log2(target / median))
            ev = min(max(ev + step, -3), 10)
            if abs(step) < 0.1 { break }
        }
        return ev
    }

    static func apply(_ o: Options, to filter: CIRAWFilter) {
        if let v = o.exposure { filter.exposure = v }
        if let v = o.boostAmount { filter.boostAmount = v }
        if let v = o.boostShadowAmount { filter.boostShadowAmount = v }
        if let v = o.localToneMapAmount, filter.isLocalToneMapSupported { filter.localToneMapAmount = v }
        if let v = o.luminanceNoiseReduction, filter.isLuminanceNoiseReductionSupported {
            filter.luminanceNoiseReductionAmount = v
        }
        if let v = o.colorNoiseReduction, filter.isColorNoiseReductionSupported { filter.colorNoiseReductionAmount = v }
        if let v = o.sharpness, filter.isSharpnessSupported { filter.sharpnessAmount = v }
        if let v = o.contrast, filter.isContrastSupported { filter.contrastAmount = v }
        if let v = o.detail, filter.isDetailSupported { filter.detailAmount = v }
        if let v = o.lensCorrection, filter.isLensCorrectionSupported { filter.isLensCorrectionEnabled = v }
    }

    /// Develops `dngURL` into `<directory>/<label>-apple.heic` and `<label>-apple-preview.jpg`.
    static func develop(dngURL: URL, options: Options = Options(), directory: URL,
                        label: String, context: CIContext? = nil) throws -> Output {
        guard let image = image(dngURL: dngURL, options: options) else {
            throw AppleRawDevelopError.cannotOpen(dngURL)
        }
        let extent = image.extent.integral
        guard !extent.isInfinite, extent.width > 0, extent.height > 0 else { throw AppleRawDevelopError.noOutput }
        guard let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { throw AppleRawDevelopError.noOutput }
        let ctx = context ?? CIContext(options: [.workingFormat: CIFormat.RGBAh, .cacheIntermediates: false])

        let name = OutputWriter.safe(label)
        let heicURL = directory.appendingPathComponent("\(name)-apple.heic")
        let previewURL = directory.appendingPathComponent("\(name)-apple-preview.jpg")
        let lossy = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): options.heicQuality]
        try? FileManager.default.removeItem(at: heicURL)

        var tenBit = false
        if options.tenBit {
            do {
                try ctx.writeHEIF10Representation(of: image, to: heicURL, colorSpace: p3, options: lossy)
                tenBit = true
            } catch {
                tenBit = false
            }
        }
        if !tenBit {
            do {
                try ctx.writeHEIFRepresentation(of: image, to: heicURL, format: .RGBA8, colorSpace: p3, options: lossy)
            } catch {
                throw AppleRawDevelopError.writeFailed(error.localizedDescription)
            }
        }

        var preview: URL? = nil
        let scale = min(1.0, Double(options.previewMaxEdge) / Double(max(extent.width, extent.height)))
        let small = scale < 1
            ? image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
            : image
        let previewOptions = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): options.previewQuality]
        if (try? ctx.writeJPEGRepresentation(of: small, to: previewURL, colorSpace: p3, options: previewOptions)) != nil {
            preview = previewURL
        }
        return Output(heicURL: heicURL, previewURL: preview, width: Int(extent.width), height: Int(extent.height),
                      tenBit: tenBit)
    }
}
