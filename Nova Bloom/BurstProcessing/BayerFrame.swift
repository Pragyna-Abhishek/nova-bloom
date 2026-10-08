//
//  BayerFrame.swift
//  Nova Bloom
//
//  Shared types for the sensor-domain pipeline (Phases 3-4): a loaded raw Bayer
//  frame with its levels, and the alignment field produced by the aligner and
//  consumed by the merge.
//

import Foundation
import simd

/// Everything needed to interpret one `.cfa` plane. Built from the frame's `.json` sidecar
/// (`CaptureFrameRecord`).
struct BayerFrameInfo {
    /// Pixel buffer size as stored in the .cfa file (tightly packed UInt16 LE rows).
    var bufferWidth: Int
    var bufferHeight: Int
    /// Active-area crop inside the buffer (the buffer has margin columns, e.g. 4224 vs 4032).
    var cropX: Int
    var cropY: Int
    var activeWidth: Int
    var activeHeight: Int
    /// CFA pattern of the *buffer* origin, e.g. "BGGR". Cropping by even offsets keeps it.
    var pattern: String
    /// Levels in stored word units (already scaled if the words are 14-bit but the DNG says 12-bit).
    var blackLevel: Double
    /// Per-burst pedestal read from the data (`BlackLevelEstimator`), indexed by 2x2 position (y * 2 + x),
    /// in stored word units. Takes precedence over the calibration and the DNG level when decoding.
    var blackOverride: [Double]? = nil
    var whiteLevel: Double
    var iso: Double
    var exposure: Double
    var photoTimestamp: Double
    var asShotNeutral: [Double]
    var colorMatrix1: [Double]
    var colorMatrix2: [Double]
    /// DNG NoiseProfile (S, O) in normalized 0-1 units, if present.
    var noiseS: Double?
    var noiseO: Double?

    var halfWidth: Int { activeWidth / 2 }
    var halfHeight: Int { activeHeight / 2 }

    /// Builds the info from a capture sidecar. Returns nil if the frame has no Bayer plane.
    static func make(from record: CaptureFrameRecord) -> BayerFrameInfo? {
        let pb = record.pixelBuffer
        guard pb.available, pb.cfaFile != nil,
              let w = pb.width, let h = pb.height, let pattern = pb.cfaPattern else { return nil }

        func numbers(_ key: String) -> [Double] {
            guard let v = record.dng?[key] else { return [] }
            if case .array(let a) = v { return a.compactMap { if case .number(let n) = $0 { return n } else { return nil } } }
            if case .number(let n) = v { return [n] }
            return []
        }
        // Active area: DNG ActiveArea is [top, left, bottom, right]. On the iPhone 16 Pro it is
        // [0, 0, 3024, 4032] and the buffer's extra 192 columns are zero padding on the RIGHT
        // (verified on device data), so the image must not be centred in the buffer.
        let crop = numbers("DefaultCropSize")
        var activeW = crop.count == 2 ? Int(crop[0]) : w
        var activeH = crop.count == 2 ? Int(crop[1]) : h
        var cropX = ((w - activeW) / 2) & ~1
        var cropY = ((h - activeH) / 2) & ~1
        let area = numbers("ActiveArea").map { Int($0) }
        if area.count == 4, area[2] > area[0], area[3] > area[1], area[2] <= h, area[3] <= w {
            cropY = area[0] & ~1
            cropX = area[1] & ~1
            activeH = min(activeH, area[2] - area[0])
            activeW = min(activeW, area[3] - area[1])
        }
        var black = numbers("BlackLevel").first ?? 0
        var white = numbers("WhiteLevel").first ?? 16383
        // The pixel buffer is a 14-bit format while the DNG levels describe 12 bits (iPhone 16 Pro:
        // BlackLevel 528 / WhiteLevel 4095, buffer words around 2112 + signal). When the DNG white
        // level is 2^n - 1 with fewer bits than the buffer's depth, the words are scaled by the
        // difference. Verified on-device: dark-scene means of ~2190 only make sense with black = 4 x 528.
        var scale = 1.0
        if let depth = pb.bitDepth {
            let dngBits = Int((log2(white + 1)).rounded())
            if abs(white + 1 - pow(2.0, Double(dngBits))) < 1, dngBits < depth {
                scale = pow(2.0, Double(depth - dngBits))
            }
        }
        // Fallback: words observed above the DNG white level.
        if scale == 1, let maxSeen = pb.sampleMax, Double(maxSeen) > white * 1.02 {
            scale = (Double(maxSeen) / white).rounded(.up) >= 4 ? 4.0 : 2.0
        }
        // Apple writes the DNG as floor(buffer / scale) (the DNG reads (scale-1)/2 darker than the
        // buffer on average, measured on device data), so the buffer black is scale*black + (scale-1)/2.
        black = black * scale + (scale - 1) / 2; white *= scale
        let np = numbers("NoiseProfile")
        return BayerFrameInfo(bufferWidth: w, bufferHeight: h,
                              cropX: cropX, cropY: cropY,
                              activeWidth: activeW & ~1, activeHeight: activeH & ~1,
                              pattern: pattern,
                              blackLevel: black, whiteLevel: white,
                              iso: record.actualISO ?? record.requestedISO,
                              exposure: record.actualExposure ?? record.requestedShutter,
                              photoTimestamp: record.photoTimestamp,
                              asShotNeutral: numbers("AsShotNeutral"),
                              colorMatrix1: numbers("ColorMatrix1"),
                              colorMatrix2: numbers("ColorMatrix2"),
                              noiseS: np.count >= 2 ? np[0] : nil,
                              noiseO: np.count >= 2 ? np[1] : nil)
    }
}

/// Tile-based displacement of one frame relative to the reference, in half-resolution pixels.
/// Reference position p corresponds to moving-frame position p + vector(tile containing p).
struct AlignmentField {
    var tileSize: Int
    var tilesX: Int
    var tilesY: Int
    var vectors: [SIMD2<Float>]
    /// 0...1; low values mean the tile should not be merged (occlusion, motion, no texture).
    var confidence: [Float]

    static func identity(width: Int, height: Int, tileSize: Int) -> AlignmentField {
        let tx = (width + tileSize - 1) / tileSize
        let ty = (height + tileSize - 1) / tileSize
        return AlignmentField(tileSize: tileSize, tilesX: tx, tilesY: ty,
                              vectors: Array(repeating: .zero, count: tx * ty),
                              confidence: Array(repeating: 1, count: tx * ty))
    }
}
