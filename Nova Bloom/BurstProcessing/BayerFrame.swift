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
    /// DNG BaselineExposure (EV): the digital part of the ISO the raw does not carry (ISO above ~430 leaves
    /// the raw unchanged and this tag carries the rest). nil when the DNG has no tag.
    var baselineExposure: Double? = nil
    /// Capture role from the sidecar ("long", "anchor", "short", ...), nil for sidecars without one.
    var role: String? = nil
    /// False when the sensor delivered a different ISO/shutter than the frame asked for.
    var exposureMatchesRequest: Bool = true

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
                              noiseO: np.count >= 2 ? np[1] : nil,
                              baselineExposure: numbers("BaselineExposure").first,
                              role: record.role,
                              exposureMatchesRequest: record.exposureMatchesRequest)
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

/// Raw-domain exposure bookkeeping for a burst (pure; tests in `BurstExposureTests`).
///
/// The raw signal scales with shutter x ANALOG gain. The analog gain tops out near ISO 430; above that the
/// raw is unchanged and the DNG BaselineExposure carries the remaining ISO / 430 (iPhone 16 Pro: ISO 800 ->
/// 0.89 EV, 3200 -> 2.89 EV, 12500 -> 4.81 EV), so `iso / 2^BaselineExposure` is the analog gain at every
/// ISO (measured: 432 for 800...3200, 446 at 12500, ~ISO for 50...400). ISO x shutter is therefore the wrong
/// scale above ~430: a 1 s / ISO 12500 frame is ~10x, not ~39x, the signal of a 0.1 s / ISO 3200 frame.
enum BurstExposure {
    /// Analog gain ceiling used when a frame has no BaselineExposure tag.
    static let analogISOCeiling = 432.0
    /// Frames whose raw scale is within this ratio of each other count as the same exposure.
    static let sameExposureTolerance = 1.08

    static func analogGain(iso: Double, baselineExposure: Double?) -> Double {
        if let be = baselineExposure, be > 0.25 { return max(iso / pow(2, be), 1e-9) }
        return max(min(iso, analogISOCeiling), 1e-9)
    }

    /// Relative raw-domain exposure (shutter x analog gain).
    static func rawScale(_ info: BayerFrameInfo) -> Double {
        max(1e-12, info.exposure * analogGain(iso: info.iso, baselineExposure: info.baselineExposure))
    }

    /// Merge gain of a frame relative to the reference exposure (`rawScale(reference) / rawScale(info)`).
    static func gain(from info: BayerFrameInfo, to reference: BayerFrameInfo) -> Double {
        rawScale(reference) / rawScale(info)
    }

    /// Result of `plan(infos:)`.
    struct Plan {
        /// Positions (into the input) that are merged, ascending.
        var used: [Int]
        /// Positions (into the input) that may serve as reference: used, in the dominant exposure, and
        /// delivered as requested when any such frame exists. Ascending, never empty for non-empty input.
        var referenceCandidates: [Int]
        /// Raw scale of the dominant exposure.
        var dominantScale: Double
        /// Positions dropped because the sensor delivered an exposure that was not asked for AND differs from
        /// the dominant one (e.g. frame 0 at 1 s / ISO 12500 in a 0.1 s / ISO 3200 burst).
        var excluded: [Int]
    }

    /// The dominant exposure is the largest group of frames within `sameExposureTolerance` of each other
    /// (ties go to the group containing the earliest frame). Planned bracket frames (they match their
    /// request, e.g. the short "protect highlights" frames) stay in the merge and are scaled; frames that came
    /// out with an unrequested exposure (ISO/shutter different from the burst's dominant settings) are
    /// excluded. A burst whose frames all miss the request in the same way is left alone.
    static func plan(infos: [BayerFrameInfo]) -> Plan {
        guard !infos.isEmpty else { return Plan(used: [], referenceCandidates: [], dominantScale: 1, excluded: []) }
        let scales = infos.map(rawScale)
        let order = scales.indices.sorted { scales[$0] < scales[$1] }
        var groups: [[Int]] = []
        for i in order {
            if let last = groups.last, let lastIdx = last.last, scales[i] / scales[lastIdx] <= sameExposureTolerance {
                groups[groups.count - 1].append(i)
            } else {
                groups.append([i])
            }
        }
        let best = groups.max { a, b in
            if a.count != b.count { return a.count < b.count }
            return (a.min() ?? 0) > (b.min() ?? 0)
        } ?? []
        let dominant = Set(best)
        let mid = best.map { scales[$0] }.sorted()[best.count / 2]
        // Most common (ISO, shutter) among the dominant frames: a frame that missed its request is still kept
        // when it came out exactly like that (a whole burst delivered the same way), never when it differs.
        func same(_ a: Double, _ b: Double) -> Bool { abs(a / max(b, 1e-12) - 1) < 0.01 }
        var modeIndex = best.first ?? 0
        var modeCount = 0
        for i in best {
            let n = best.filter { same(infos[$0].iso, infos[i].iso) && same(infos[$0].exposure, infos[i].exposure) }.count
            if n > modeCount { modeCount = n; modeIndex = i }
        }
        let mode = infos[modeIndex]
        var used: [Int] = []
        var excluded: [Int] = []
        for i in infos.indices {
            let ok = infos[i].exposureMatchesRequest
                || (dominant.contains(i) && same(infos[i].iso, mode.iso) && same(infos[i].exposure, mode.exposure))
            if ok { used.append(i) } else { excluded.append(i) }
        }
        var candidates = used.filter { dominant.contains($0) && infos[$0].exposureMatchesRequest }
        if candidates.isEmpty { candidates = used.filter { dominant.contains($0) } }
        return Plan(used: used, referenceCandidates: candidates, dominantScale: mid, excluded: excluded)
    }
}
