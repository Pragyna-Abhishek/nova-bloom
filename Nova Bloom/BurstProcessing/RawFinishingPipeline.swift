//
//  RawFinishingPipeline.swift
//  Nova Bloom
//

import Foundation
import CoreImage
import CoreGraphics
import UniformTypeIdentifiers

final class RawFinishingPipeline {
    private let ciContext: CIContext
    private let workingColorSpace: CGColorSpace
    private let inverseVSTKernel: CIColorKernel?
    private let reinhardKernel: CIColorKernel?

    init(colorSpaceName: CFString = CGColorSpace.displayP3) {
        let colorSpace = CGColorSpace(name: colorSpaceName) ?? CGColorSpaceCreateDeviceRGB()
        workingColorSpace = colorSpace
        ciContext = CIContext(options: [
            .workingColorSpace: colorSpace,
            .outputColorSpace: colorSpace,
            .useSoftwareRenderer: false
        ])
        inverseVSTKernel = RawFinishingPipeline.makeInverseVSTKernel()
        reinhardKernel = RawFinishingPipeline.makeReinhardKernel()
    }

    /// Writes a linear 16-bit TIFF of `image` to captures/<burst>/debug/<name>.tiff (debugDumps only).
    @discardableResult
    func writeDebugDump(_ image: CIImage, named name: String, burstID: UUID?) -> URL? {
        guard let burstID else { return nil }
        let dir = FrameStore.burstDirectory(id: burstID).appendingPathComponent("debug", isDirectory: true)
        guard FrameStore.ensureDirectory(dir) else { return nil }
        let url = dir.appendingPathComponent("\(name).tiff")
        do {
            try writeTIFF(image: image, url: url)
            return url
        } catch {
            return nil
        }
    }

    func finish(image: CIImage,
                referenceSample: FrameSample,
                settings: ProcessingSettings) throws -> BurstProcessingResult {
        let targetExtent = image.extent.integral

        // For now, treat the CI RAW render as our baseline and keep the
        // finishing stage simple and neutral, but with basic highlight and
        // noise handling.
        let workingSpaceImage = matchedToWorkingSpace(image)

        let toneMapped = toneMap(image: workingSpaceImage, settings: settings)
            .clampedToExtent()
            .cropped(to: targetExtent)
        let denoised = applyDenoise(to: toneMapped)
        let detailed = applyLocalContrast(to: denoised, settings: settings)
            .clampedToExtent()
            .cropped(to: targetExtent)
        let clamped = detailed

        let urls = try persistOutputs(linear: workingSpaceImage,
                                      toneMapped: clamped,
                                      settings: settings)

        return BurstProcessingResult(previewURL: urls.previewURL,
                                     linearOutputURL: urls.linearURL,
                                     toneMappedURL: urls.toneURL,
                                     renderedCIImage: clamped,
                                     settings: settings)
    }
}

// MARK: - Linear prep

private extension RawFinishingPipeline {
    /// Convenience to ensure the image has a finite extent suitable for export.
    /// The CIContext is already configured with `workingColorSpace`, so we
    /// don't need to explicitly transform the image's color space here.
    func matchedToWorkingSpace(_ image: CIImage) -> CIImage {
        let extent = image.extent.integral
        return image.clampedToExtent().cropped(to: extent)
    }
    func prepareLinearImage(_ image: CIImage,
                            referenceSample: FrameSample,
                            settings: ProcessingSettings) -> CIImage {
        // Image is already in linear space, just clamp to valid range
        let clampVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        let maxVector = CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0)
        return image.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": clampVector,
            "inputMaxComponents": maxVector
        ])
    }

    func applyWhiteBalance(on image: CIImage) -> CIImage {
        guard let average = midtoneAverage(of: image) else {
            return image
        }
        let epsilon: CGFloat = 1e-4
        let avgR = max(epsilon, average.r)
        let avgG = max(epsilon, average.g)
        let avgB = max(epsilon, average.b)
        let target = (avgR + avgG + avgB) / 3.0

        let redGain = target / avgR
        let greenGain = target / avgG
        let blueGain = target / avgB

        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: redGain, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: greenGain, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: blueGain, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
    }

    func midtoneAverage(of image: CIImage) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        // Focus on midtones and on the central subject area to avoid bright
        // windows / deep shadows on the edges skewing WB and exposure.
        let extent = image.extent
        let centerX = extent.midX
        let centerY = extent.midY
        let width = extent.width * 0.5
        let height = extent.height * 0.5
        let roi = CGRect(x: centerX - width / 2.0,
                         y: centerY - height / 2.0,
                         width: width,
                         height: height)
        guard !roi.isNull else { return nil }

        let clampMin = CIVector(x: 0.05, y: 0.05, z: 0.05, w: 0)
        let clampMax = CIVector(x: 0.95, y: 0.95, z: 0.95, w: 1)
        let midtoneImage = image.cropped(to: roi).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": clampMin,
            "inputMaxComponents": clampMax
        ])

        let averaged = midtoneImage
            .applyingFilter("CIAreaAverage", parameters: [
                kCIInputExtentKey: CIVector(cgRect: roi)
            ])
        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(averaged,
                         toBitmap: &pixel,
                         rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8,
                         colorSpace: workingColorSpace)
        return (CGFloat(pixel[0]) / 255.0,
                CGFloat(pixel[1]) / 255.0,
                CGFloat(pixel[2]) / 255.0)
    }
}

// MARK: - Tone mapping & detail

private extension RawFinishingPipeline {
    func toneMap(image: CIImage, settings: ProcessingSettings) -> CIImage {
        // Highlight‑aware exposure: protect very bright regions, then apply
        // the user's EV offset on top.
        let highlightEV = highlightProtectionEV(for: image)
        let totalEV = highlightEV + settings.toneMapExposure
        let exposureAdjusted = image.applyingFilter("CIExposureAdjust", parameters: [
            kCIInputEVKey: totalEV
        ])

        switch settings.toneCurve {
        case .filmic:
            return filmicCurve(on: exposureAdjusted, settings: settings)
        case .reinhard:
            return reinhardToneMap(on: exposureAdjusted)
        case .linear:
            return exposureAdjusted
        }
    }

    func filmicCurve(on image: CIImage, settings: ProcessingSettings) -> CIImage {
        // Slightly deeper blacks and stronger midtone contrast for DSLR‑like pop.
        let shadowLift = CGFloat(0.04 + settings.toneMapShadows * 0.25)
        let midLift = CGFloat(0.55 + settings.toneMapShadows * 0.1)
        let highlightCompress = CGFloat(0.82 - settings.toneMapHighlights * 0.22)

        return image.applyingFilter("CIToneCurve", parameters: [
            "inputPoint0": CIVector(x: 0.0, y: 0.0),
            "inputPoint1": CIVector(x: 0.18, y: shadowLift),
            "inputPoint2": CIVector(x: 0.5, y: midLift),
            "inputPoint3": CIVector(x: 0.85, y: highlightCompress),
            "inputPoint4": CIVector(x: 1.0, y: 1.0)
        ])
    }

    func reinhardToneMap(on image: CIImage) -> CIImage {
        guard let kernel = reinhardKernel else { return image }
        return kernel.apply(extent: image.extent, arguments: [image]) ?? image
    }

    func applyLocalContrast(to image: CIImage,
                            settings: ProcessingSettings) -> CIImage {
        // Subtle, DSLR‑like crispness without halos.
        let radius: CGFloat = 1.5
        let intensity: CGFloat = 0.25 + 0.25 * CGFloat(settings.toneMapHighlights)
        return image.applyingFilter("CIUnsharpMask", parameters: [
            "inputRadius": radius,
            "inputIntensity": intensity
        ])
    }

    func applyDenoise(to image: CIImage) -> CIImage {
        // Lightweight single-frame denoise to tame high-ISO grain before
        // sharpening. Kept conservative to preserve texture.
        return image.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": 0.02,
            "inputSharpness": 0.5
        ])
    }
}

// MARK: - I/O

private extension RawFinishingPipeline {
    struct OutputBundle {
        let previewURL: URL?
        let linearURL: URL?
        let toneURL: URL?
    }

    func persistOutputs(linear: CIImage,
                        toneMapped: CIImage,
                        settings: ProcessingSettings) throws -> OutputBundle {
        let base = try processedDirectory()
        let identifier = UUID().uuidString

        let linearURL = base.appendingPathComponent("\(identifier)-linear.tiff")
        try writeTIFF(image: linear, url: linearURL)

        let toneURL = base.appendingPathComponent("\(identifier)-tone.\(settings.outputFormat.fileExtension)")
        try writeToneMapped(image: toneMapped, to: toneURL, format: settings.outputFormat)

        let previewURL = base.appendingPathComponent("\(identifier)-preview.jpg")
        try writePreview(image: toneMapped, url: previewURL)

        return OutputBundle(previewURL: previewURL,
                            linearURL: linearURL,
                            toneURL: toneURL)
    }

    func processedDirectory() throws -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("processed", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

        func writeToneMapped(image: CIImage,
                         to url: URL,
                         format: ProcessingSettings.OutputFormat) throws {
        let prepared = finiteImage(image)
        switch format {
        case .heif:
            try ciContext.writeHEIFRepresentation(of: prepared,
                                                  to: url,
                                                  format: .RGBA16,
                                                  colorSpace: workingColorSpace,
                                                  options: [:])
        case .tiff:
            try writeTIFF(image: prepared, url: url)
        case .dng:
            // We don't have mosaic data; store linear TIFF payload with DNG extension.
            try writeTIFF(image: prepared, url: url)
        }
    }

    func writeTIFF(image: CIImage, url: URL) throws {
        let prepared = finiteImage(image)
        guard let data = ciContext.tiffRepresentation(of: prepared,
                                                      format: .RGBA16,
                                                      colorSpace: workingColorSpace,
                                                      options: [:]) else {
            throw NSError(domain: "RawFinishingPipeline", code: -41, userInfo: [NSLocalizedDescriptionKey: "Unable to create TIFF data"])
        }
        try data.write(to: url, options: .atomic)
    }

        func writePreview(image: CIImage, url: URL) throws {
        let prepared = finiteImage(image)
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.9
        ]
        guard let data = ciContext.jpegRepresentation(of: prepared,
                                                      colorSpace: workingColorSpace,
                                                      options: options) else {
            throw NSError(domain: "RawFinishingPipeline", code: -42, userInfo: [NSLocalizedDescriptionKey: "Unable to create preview JPEG"])
        }
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Kernels & helpers

private extension RawFinishingPipeline {
    static func makeInverseVSTKernel() -> CIColorKernel? {
        let source = """
        kernel vec4 inverseVST(__sample pixel, float alpha, float beta) {
            vec3 halfValue = max(vec3(0.0), pixel.rgb * 0.5);
            vec3 linear = (halfValue * halfValue) - vec3(0.375) - vec3(beta);
            linear = max(vec3(0.0), linear / max(alpha, 1e-4));
            return vec4(linear, pixel.a);
        }
        """
        return try? CIColorKernel(source: source)
    }

    static func makeReinhardKernel() -> CIColorKernel? {
        let source = """
        kernel vec4 reinhard(__sample pixel) {
            vec3 mapped = pixel.rgb / (vec3(1.0) + pixel.rgb);
            return vec4(mapped, pixel.a);
        }
        """
        return try? CIColorKernel(source: source)
    }

    func vstParameters(for sample: FrameSample) -> VSTParameters {
        let isoScale = max(50.0, sample.iso)
        let shot = 0.00045 * (isoScale / 100.0)
        let read = 0.0002 * pow(isoScale / 100.0, 0.5)
        return VSTParameters(alpha: shot, beta: read)
    }

    func finiteImage(_ image: CIImage) -> CIImage {
        let extent = image.extent.integral
        return image.clampedToExtent().cropped(to: extent)
    }

    // MARK: Highlight metering

    func maxLuminance(of image: CIImage) -> CGFloat? {
        let extent = image.extent
        guard !extent.isEmpty else { return nil }
        let maxImage = image.applyingFilter("CIAreaMaximum", parameters: [
            kCIInputExtentKey: CIVector(cgRect: extent)
        ])
        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(maxImage,
                         toBitmap: &pixel,
                         rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8,
                         colorSpace: workingColorSpace)
        let r = CGFloat(pixel[0]) / 255.0
        let g = CGFloat(pixel[1]) / 255.0
        let b = CGFloat(pixel[2]) / 255.0
        return max(r, max(g, b))
    }

    func highlightProtectionEV(for image: CIImage) -> Double {
        guard let maxY = maxLuminance(of: image) else { return 0 }
        // If highlights are already below the target, don't change exposure.
        let target: CGFloat = 0.96
        if maxY <= target { return 0 }
        let factor = target / maxY
        let ev = log2(Double(factor))
        // Only ever darken by a moderate amount.
        return max(-3.0, min(0.0, ev))
    }}