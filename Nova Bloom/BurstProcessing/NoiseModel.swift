//
//  NoiseModel.swift
//  Nova Bloom
//

import Foundation
import CoreImage

struct NoiseProfile {
    let readNoise: Double
    let shotNoise: Double
    let gainMap: [Double]

    var varianceWeight: Double {
        1.0 / max(1e-4, readNoise + shotNoise)
    }
}

final class NoiseModel {
    func estimate(for frames: [RadiometricFrame],
                  settings: ProcessingSettings) -> NoiseProfile {
        guard !frames.isEmpty else {
            return NoiseProfile(readNoise: 0.01, shotNoise: 0.01, gainMap: [])
        }
        
        // Estimate noise based on ISO since we're not using VST
        let isoValues = frames.map { $0.sample.iso }
        let avgISO = isoValues.reduce(0, +) / Double(isoValues.count)
        let isoNormalized = avgISO / 100.0
        
        // Empirical noise model for typical sensors
        let readNoise = 0.0002 * sqrt(isoNormalized)
        let shotNoise = 0.0004 * isoNormalized
        let gainMap = frames.map { _ in 1.0 }
        
        return NoiseProfile(readNoise: readNoise,
                            shotNoise: shotNoise,
                            gainMap: gainMap)
    }

    func denoise(image: CIImage, strength: Double) -> CIImage {
        // CINoiseReduction expects inputNoiseLevel in range [0, 0.1]
        // Higher values can destroy image detail
        let clampedStrength = min(0.1, max(0.0, strength * 0.1))
        return image.applyingFilter("CINoiseReduction", parameters: [
            "inputNoiseLevel": clampedStrength,
            "inputSharpness": 0.4
        ])
    }
}

private extension Array where Element == Double {
    var average: Double {
        guard !isEmpty else { return 0 }
        let total = reduce(0, +)
        return total / Double(count)
    }
}



