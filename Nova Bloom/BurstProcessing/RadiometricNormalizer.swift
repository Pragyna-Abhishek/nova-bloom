//
//  RadiometricNormalizer.swift
//  Nova Bloom
//

import Foundation
import CoreImage
import ImageIO

final class RadiometricNormalizer {
    private let context = CIContext(options: [.useSoftwareRenderer: false])
    private let saturationKernel: CIColorKernel? = {
        let source = """
        kernel vec4 saturationMask(__sample pixel) {
            float lum = max(max(pixel.r, pixel.g), pixel.b);
            float maskValue = lum > 0.98 ? 1.0 : 0.0;
            return vec4(maskValue, maskValue, maskValue, 1.0);
        }
        """
        return try? CIColorKernel(source: source)
    }()

    private let vstKernel: CIColorKernel? = {
        let source = """
        kernel vec4 vstKernel(__sample pixel, float alpha, float beta) {
            vec3 linear = max(vec3(0.0), pixel.rgb * alpha + beta);
            vec3 transformed = 2.0 * sqrt(linear + 0.375);
            return vec4(transformed, pixel.a);
        }
        """
        return try? CIColorKernel(source: source)
    }()

    func normalize(frames: [FrameSample],
                   darkFrameURL: URL?,
                   settings: ProcessingSettings,
                   progress: ((BurstProcessingProgress) -> Void)?) async throws -> [RadiometricFrame] {
        var darkFrameImage: CIImage?
        if let darkURL = darkFrameURL {
            darkFrameImage = CIImage(contentsOf: darkURL, options: [.applyOrientationProperty: true])
        }

        var normalized: [RadiometricFrame] = []
        var skippedCount = 0
        for (idx, sample) in frames.enumerated() {
            progress?(.message("Normalizing frame \(idx + 1)/\(frames.count)", stage: .normalizing(Double(idx) / Double(frames.count))))
            let ciImage: CIImage
            do {
                ciImage = try loadCIImage(from: sample)
            } catch {
                skippedCount += 1
                progress?(.message("Skipping \(sample.url.lastPathComponent): \(error.localizedDescription)", stage: .normalizing(Double(idx) / Double(frames.count))))
                continue
            }
            let blackCorrected = subtractBlackLevel(from: ciImage, sample: sample, darkFrame: darkFrameImage)
            let (mask, saturatedClamped) = maskSaturatedPixels(on: blackCorrected)
            let repaired = repairDefects(on: saturatedClamped, using: mask)
            
            // Store the original image without scaling - fusion will handle exposure weighting
            let radiometric = RadiometricFrame(sample: sample,
                                               image: repaired,
                                               mask: mask,
                                               scaleFactor: ExposureParams(exposureSeconds: sample.exposure,
                                                                           iso: sample.iso,
                                                                           evBias: sample.evBias).radiometricScale,
                                               varianceGain: 1.0,
                                               vst: VSTParameters(alpha: 0, beta: 0))
            normalized.append(radiometric)
        }

        if normalized.isEmpty {
            throw NSError(domain: "RadiometricNormalizer",
                          code: -13,
                          userInfo: [NSLocalizedDescriptionKey: skippedCount > 0 ? "All frames missing on disk" : "Unable to normalize frames"])
        }
        return normalized
    }

    private func loadCIImage(from sample: FrameSample) throws -> CIImage {
        let url = sample.url
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(domain: "RadiometricNormalizer",
                          code: -11,
                          userInfo: [NSLocalizedDescriptionKey: "File missing on disk: \(url.lastPathComponent)"])
        }

        if let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) {
            return image
        }

        if let data = try? Data(contentsOf: url),
           let image = CIImage(data: data, options: [.applyOrientationProperty: true]) {
            return image
        }

        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return CIImage(cgImage: cg)
        }

        throw NSError(domain: "RadiometricNormalizer",
                      code: -12,
                      userInfo: [NSLocalizedDescriptionKey: "Failed to decode \(url.lastPathComponent)"])
    }

    private func subtractBlackLevel(from image: CIImage, sample: FrameSample, darkFrame: CIImage?) -> CIImage {
        // Core Image's RAW pipeline already applies black‑level and white‑level
        // corrections when loading DNG/RAW files. Our additional attempts to
        // subtract metadata black level or a captured dark frame were causing
        // severe clipping / inversion artifacts, especially on low‑light bursts.
        //
        // To keep the signal physically reasonable and avoid double‑subtraction,
        // we currently leave the image as‑is here.
        return image
    }

    private func applyExposureScaling(on image: CIImage, sample: FrameSample) -> CIImage {
        // Don't scale down - we want to preserve the original brightness
        // The goal is to normalize frames to a common exposure, not to divide them down
        return image
    }

    private func maskSaturatedPixels(on image: CIImage) -> (CIImage?, CIImage) {
        guard let kernel = saturationKernel else { return (nil, image) }
        let mask = kernel.apply(extent: image.extent, arguments: [image])
        return (mask, image)
    }

    private func repairDefects(on image: CIImage, using mask: CIImage?) -> CIImage {
        guard mask != nil else { return image }
        return image.applyingFilter("CIMedianFilter")
    }

    private func applyVarianceStabilizingTransform(on image: CIImage, params: VSTParameters) -> CIImage {
        guard let kernel = vstKernel else { return image }
        return kernel.apply(extent: image.extent, arguments: [image, params.alpha, params.beta]) ?? image
    }

    private func makeVSTParameters(for sample: FrameSample) -> VSTParameters {
        let isoScale = max(50.0, sample.iso)
        let shot = 0.00045 * (isoScale / 100.0)
        let read = 0.0002 * pow(isoScale / 100.0, 0.5)
        return VSTParameters(alpha: shot, beta: read)
    }

    // Black‑level metadata helpers kept for future use if we move to a fully
    // manual RAW decoding path. They are currently unused to avoid double
    // correction with Core Image's built‑in RAW processing.
    private func blackLevelVector(from image: CIImage) -> CIVector? {
        let properties = image.properties
        if let dng = properties[kCGImagePropertyDNGDictionary as String] as? [String: Any],
           let levels = dng[kCGImagePropertyDNGBlackLevel as String] as? [NSNumber],
           levels.count >= 3 {
            return CIVector(x: CGFloat(levels[0].doubleValue),
                            y: CGFloat(levels[1].doubleValue),
                            z: CGFloat(levels[2].doubleValue),
                            w: 0)
        }
        if let raw = properties["{RAW}"] as? [String: Any],
           let level = raw["BlackLevel"] as? NSNumber {
            let value = CGFloat(level.doubleValue)
            return CIVector(x: value, y: value, z: value, w: 0)
        }
        return nil
    }
}

