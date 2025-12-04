//
//  FrameAligner.swift
//  Nova Bloom
//

import Foundation
import CoreImage
import Vision

struct IMUSample: Decodable {
    let timestamp: Double
    let attitude: [Double]
    let rotationRate: [Double]
    let userAcceleration: [Double]
}

enum FrameAlignerError: Error {
    case cgImageCreationFailed
}

final class FrameAligner {
    private let ciContext = CIContext()
    private let visionQueue = DispatchQueue(label: "com.novabloom.aligner.vision")

    func align(frames: [RadiometricFrame],
               imuLogData: Data?,
               settings: ProcessingSettings,
               progress: ((BurstProcessingProgress) -> Void)?) async throws -> [AlignedFrame] {
        guard !frames.isEmpty else { return [] }
        let referenceIndex = settings.referenceExposureIndex.clamped(min: 0, max: frames.count - 1)
        let referenceFrame = frames[referenceIndex]
        let imuSamples = decodeIMUSamples(from: imuLogData)

        var aligned: [AlignedFrame] = []
        aligned.reserveCapacity(frames.count)

        for (idx, frame) in frames.enumerated() {
            progress?(.message("Aligning frame \(idx + 1)/\(frames.count)", stage: .aligning(Double(idx) / Double(frames.count))))
            if idx == referenceIndex {
                aligned.append(AlignedFrame(frame: frame,
                                            warpedImage: frame.image,
                                            confidenceMap: frame.mask))
                continue
            }

            let transform = try await estimateTransform(reference: referenceFrame.image,
                                                        moving: frame.image,
                                                        imuSamples: imuSamples,
                                                        enableIMUSeed: settings.enableIMUSeed)
            var warped = frame.image.transformed(by: transform)
            if settings.enableLocalAlignment {
                warped = try await applyLocalAlignment(base: referenceFrame.image,
                                                       moving: warped)
            }
            aligned.append(AlignedFrame(frame: frame,
                                        warpedImage: warped,
                                        confidenceMap: frame.mask))
        }
        return aligned
    }

    private func decodeIMUSamples(from data: Data?) -> [IMUSample] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([IMUSample].self, from: data)) ?? []
    }

    private func estimateTransform(reference: CIImage,
                                   moving: CIImage,
                                   imuSamples: [IMUSample],
                                   enableIMUSeed: Bool,
                                   region: CGRect? = nil) async throws -> CGAffineTransform {
        try await withCheckedThrowingContinuation { continuation in
            visionQueue.async {
                do {
                    let refRect = region ?? reference.extent
                    let movRect = region ?? moving.extent
                    guard let refCG = self.ciContext.createCGImage(reference, from: refRect),
                          let movingCG = self.ciContext.createCGImage(moving, from: movRect) else {
                        continuation.resume(throwing: FrameAlignerError.cgImageCreationFailed)
                        return
                    }
                    let request = VNTranslationalImageRegistrationRequest(targetedCGImage: refCG, options: [:])
                    let handler = VNSequenceRequestHandler()
                    try handler.perform([request], on: movingCG)
                    let observation = request.results?.first as? VNImageTranslationAlignmentObservation
                    let translation = observation?.alignmentTransform ?? CGAffineTransform.identity
                    let imuTransform = enableIMUSeed ? self.transformFromIMU(imuSamples) : .identity
                    continuation.resume(returning: translation.concatenating(imuTransform))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func transformFromIMU(_ samples: [IMUSample]) -> CGAffineTransform {
        guard !samples.isEmpty else { return .identity }
        let yaws = samples.compactMap { sample -> Double? in
            guard sample.attitude.count >= 3 else { return nil }
            return sample.attitude[2]
        }
        guard !yaws.isEmpty else { return .identity }
        let averageYaw = yaws.reduce(0, +) / Double(yaws.count)
        return CGAffineTransform(rotationAngle: CGFloat(averageYaw))
    }

    private func applyLocalAlignment(base: CIImage, moving: CIImage) async throws -> CIImage {
        let extent = moving.extent
        let sampleWidth = max(48.0, extent.width / 3.5)
        let sampleHeight = max(48.0, extent.height / 3.5)
        let cornerDefinitions: [(label: String, anchor: CGPoint, rect: CGRect)] = [
            ("inputTopLeft",
             CGPoint(x: extent.minX, y: extent.maxY),
             CGRect(x: extent.minX,
                    y: extent.maxY - sampleHeight,
                    width: sampleWidth,
                    height: sampleHeight)),
            ("inputTopRight",
             CGPoint(x: extent.maxX, y: extent.maxY),
             CGRect(x: extent.maxX - sampleWidth,
                    y: extent.maxY - sampleHeight,
                    width: sampleWidth,
                    height: sampleHeight)),
            ("inputBottomLeft",
             CGPoint(x: extent.minX, y: extent.minY),
             CGRect(x: extent.minX,
                    y: extent.minY,
                    width: sampleWidth,
                    height: sampleHeight)),
            ("inputBottomRight",
             CGPoint(x: extent.maxX, y: extent.minY),
             CGRect(x: extent.maxX - sampleWidth,
                    y: extent.minY,
                    width: sampleWidth,
                    height: sampleHeight))
        ]

        var params: [String: Any] = [:]
        for corner in cornerDefinitions {
            let rect = corner.rect.intersection(extent)
            guard rect.width > 16, rect.height > 16 else { continue }
            do {
                let transform = try await estimateTransform(reference: base,
                                                            moving: moving,
                                                            imuSamples: [],
                                                            enableIMUSeed: false,
                                                            region: rect)
                let destination = CGPoint(x: corner.anchor.x + transform.tx,
                                          y: corner.anchor.y + transform.ty)
                params[corner.label] = CIVector(x: destination.x, y: destination.y)
            } catch {
                continue
            }
        }

        guard params.count == 4 else { return moving }
        return moving.applyingFilter("CIPerspectiveTransform", parameters: params)
    }
}

private extension Int {
    func clamped(min: Int = .min, max: Int) -> Int {
        if self < min { return min }
        if self > max { return max }
        return self
    }
}

