import Foundation
import CoreImage
import CoreGraphics

final class BurstFusionEngine {
    private let ciContext = CIContext()
    private let normalizationKernel: CIColorKernel? = {
        let source = """
        kernel vec4 normalizeKernel(__sample sumPixel, __sample weightPixel) {
            float weight = max(weightPixel.r, 1e-4);
            vec3 color = sumPixel.rgb / weight;
            return vec4(color, 1.0);
        }
        """
        return try? CIColorKernel(source: source)
    }()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    func fuse(frames: [AlignedFrame],
              referenceIndex: Int,
              noiseProfile: NoiseProfile,
              settings: ProcessingSettings,
              progress: ((BurstProcessingProgress) -> Void)?) throws -> CIImage {
        guard !frames.isEmpty else {
            throw NSError(domain: "BurstFusionEngine", code: -21, userInfo: [NSLocalizedDescriptionKey: "No frames to fuse"])
        }
        guard frames.indices.contains(referenceIndex) else {
            throw NSError(domain: "BurstFusionEngine", code: -22, userInfo: [NSLocalizedDescriptionKey: "Invalid reference frame"])
        }

        let extent = frames[referenceIndex].warpedImage.extent
        let zeroImage = constantImage(value: 0, extent: extent)
        let unityImage = constantImage(value: 1, extent: extent)
        let referenceImage = frames[referenceIndex].warpedImage

        var sumImage = zeroImage
        var weightMap = zeroImage

        for (idx, frame) in frames.enumerated() {
            progress?(.message("Merging frame \(idx + 1)/\(frames.count)", stage: .fusing(Double(idx) / Double(frames.count))))

            var weight = frameWeight(for: frame,
                                     noiseProfile: noiseProfile,
                                     settings: settings)

            if idx != referenceIndex {
                let residual = residualScore(reference: referenceImage, candidate: frame.warpedImage)
                let penalty = motionPenalty(for: residual, settings: settings)
                weight *= penalty
                if weight < 1e-4 { continue }
            }

            let reliability = reliabilityMap(for: frame, extent: extent, defaultMask: unityImage)
            let weightedImage = apply(weight: weight,
                                      to: frame.warpedImage,
                                      mask: reliability,
                                      zeroImage: zeroImage)
            sumImage = weightedImage.applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: sumImage
            ])

            let weightContribution = apply(weight: weight,
                                           to: unityImage,
                                           mask: reliability,
                                           zeroImage: zeroImage)
            weightMap = weightContribution.applyingFilter("CIAdditionCompositing", parameters: [
                kCIInputBackgroundImageKey: weightMap
            ])
        }

        guard let kernel = normalizationKernel,
              let normalized = kernel.apply(extent: extent, arguments: [sumImage, weightMap]) else {
            return sumImage
        }

        let denoiseLevel = max(0.05, min(1.0, settings.denoiseStrength * noiseProfile.varianceWeight))
        let denoised = NoiseModel().denoise(image: normalized, strength: denoiseLevel)
        return denoised
    }

    private func frameWeight(for frame: AlignedFrame,
                             noiseProfile: NoiseProfile,
                             settings: ProcessingSettings) -> Double {
        // Weight frames based on their signal-to-noise ratio
        // Higher exposure and lower ISO = better SNR = higher weight
        let iso = max(1.0, frame.frame.sample.iso)
        let exposure = max(1e-4, frame.frame.sample.exposure)
        
        // Use a normalized SNR metric that doesn't make weights tiny
        // Typical values: exposure=1/60=0.0167, iso=800
        // We want weights around 1.0, not 0.00002
        let normalizedSNR = (exposure * 100.0) / (iso / 100.0)
        let roleBoost = roleMultiplier(for: frame.frame.sample.role)
        return normalizedSNR * roleBoost
    }

    private func roleMultiplier(for role: String) -> Double {
        switch role.lowercased() {
        case "highlight":
            return 1.25
        case "long":
            return 1.15
        case "highiso":
            return 0.85
        default:
            return 1.0
        }
    }

    private func reliabilityMap(for frame: AlignedFrame,
                                extent: CGRect,
                                defaultMask: CIImage) -> CIImage {
        guard let mask = frame.confidenceMap else {
            return defaultMask
        }
        return mask
            .applyingFilter("CIColorInvert")
            .applyingFilter("CIMaskToAlpha")
            .cropped(to: extent)
    }

    private func apply(weight: Double,
                       to image: CIImage,
                       mask: CIImage,
                       zeroImage: CIImage) -> CIImage {
        let scalar = CGFloat(weight)
        let weighted = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: scalar, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: scalar, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: scalar, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
        ])
        return weighted.applyingFilter("CIBlendWithAlphaMask", parameters: [
            "inputBackgroundImage": zeroImage,
            "inputMaskImage": mask
        ])
    }

    private func residualScore(reference: CIImage, candidate: CIImage) -> Double {
        let diff = reference.applyingFilter("CIColorAbsoluteDifference", parameters: [
            "inputImage2": candidate
        ])
        let maxDimension = max(diff.extent.width, diff.extent.height)
        let target: CGFloat = 64.0
        let scale = maxDimension > target ? (target / maxDimension) : 1.0
        let scaled = diff.applyingFilter("CILanczosScaleTransform", parameters: [
            "inputScale": scale,
            "inputAspectRatio": 1.0
        ])
        let average = scaled.applyingFilter("CIAreaAverage", parameters: [
            "inputExtent": CIVector(cgRect: scaled.extent)
        ])
        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(average,
                         toBitmap: &pixel,
                         rowBytes: 4,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                         format: .RGBA8,
                         colorSpace: colorSpace)
        let mean = Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])
        return mean / (3.0 * 255.0)
    }

    private func motionPenalty(for residual: Double, settings: ProcessingSettings) -> Double {
        let threshold = max(0.02, settings.motionRejectionThreshold)
        if residual > threshold * 2.0 {
            return 0.0
        }
        let normalized = min(residual / threshold, 1.0)
        return max(0.05, 1.0 - normalized)
    }

    private func constantImage(value: CGFloat, extent: CGRect) -> CIImage {
        let color = CIColor(red: value, green: value, blue: value, alpha: 1)
        return CIImage(color: color).cropped(to: extent)
    }
}
//
//  BurstFusionEngine.swift
//  Nova Bloom
//

