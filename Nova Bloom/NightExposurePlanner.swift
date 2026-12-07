//
//  NightExposurePlanner.swift
//  Nova Bloom
//
//  Pure exposure math for the auto night plan (no AVFoundation, so it is unit-testable):
//  how much exposure (ISO x seconds) a frame needs, how to split it into shutter and ISO,
//  how many frames to take for the mode's total-time budget, and the optional short
//  "protect highlights" frames appended at the end of the burst.
//
//  Exposure is measured in ISO-seconds (E = ISO x shutter). Two metering sources:
//   * autoExposure: the preview's converged AE (E_ae = ISO x duration), with 1 EV of
//     highlight margin, as before.
//   * preview: when AE is pinned (ISO at the format max) the AE value is only a lower bound,
//     so the scene is measured from preview video luma instead. A preview frame captured at
//     E_p with linear mean m and 99th percentile p99 needs
//         E_mean = E_p * targetMean / m          (scene mean at 18% grey - 1 EV)
//         E_hl   = E_p * clipTarget / p99         (99th percentile below clipping)
//         E      = max(min(E_mean, E_hl), E_mean / 2^maxHighlightPullEV)
//     and never less than the old AE-based value.
//   * ae-floor-max-budget: AE pinned and the preview is absent, stale or below minUsableMean, so the
//     deficit is only a lower bound: plan the longest shutter and the mode's maximum total budget
//     (tripod: the Tripod length budget, 24/48/60 s; handheld 4 s). The ISO ceiling is fixed at 3200.
//
//  Stability: Auto (gyro RMS over the last second < stillGyroRMSThreshold => tripod-style plan),
//  Tripod (forced) or Handheld (forced).
//

import Foundation

/// Linear-luma statistics of one preview video frame plus the exposure it was captured at.
struct PreviewLumaStats: Codable, Equatable {
    /// Mean of linearized luma, 0...1 of the encoded white.
    var meanLinear: Double
    /// 99th percentile of linearized luma, 0...1.
    var p99Linear: Double
    /// Fraction of sampled pixels at (or within 2 codes of) the top code.
    var clippedFraction: Double
    var iso: Double
    var shutter: Double
    /// Host-clock seconds when the frame was measured.
    var timestamp: TimeInterval

    var exposure: Double { iso * shutter }

    /// Inverse sRGB / BT.709-ish transfer: encoded 0...1 to linear 0...1.
    static func linearize(_ v: Double) -> Double {
        let x = max(0, min(1, v))
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }

    /// Computes the statistics from an 8-bit luma plane, sampling every `step`th pixel/row.
    /// `blackCode`/`whiteCode` describe the range (0/255 full range, 16/235 video range).
    static func compute(luma: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
                        step: Int = 8, blackCode: Int = 0, whiteCode: Int = 255,
                        iso: Double, shutter: Double, timestamp: TimeInterval) -> PreviewLumaStats? {
        guard width > 0, height > 0, step > 0, whiteCode > blackCode else { return nil }
        var histogram = [Int](repeating: 0, count: 256)
        var y = step / 2
        while y < height {
            let row = luma + y * bytesPerRow
            var x = step / 2
            while x < width {
                histogram[Int(row[x])] += 1
                x += step
            }
            y += step
        }
        return fromHistogram(histogram, blackCode: blackCode, whiteCode: whiteCode,
                             iso: iso, shutter: shutter, timestamp: timestamp)
    }

    static func fromHistogram(_ histogram: [Int], blackCode: Int = 0, whiteCode: Int = 255,
                              iso: Double, shutter: Double, timestamp: TimeInterval) -> PreviewLumaStats? {
        let total = histogram.reduce(0, +)
        guard total > 0, histogram.count == 256 else { return nil }
        let range = Double(whiteCode - blackCode)
        var lut = [Double](repeating: 0, count: 256)
        for code in 0..<256 { lut[code] = linearize(Double(code - blackCode) / range) }
        var sum = 0.0
        for code in 0..<256 where histogram[code] > 0 { sum += Double(histogram[code]) * lut[code] }
        let target = Int((Double(total) * 0.99).rounded(.up))
        var cumulative = 0
        var p99Code = 255
        for code in 0..<256 {
            cumulative += histogram[code]
            if cumulative >= target { p99Code = code; break }
        }
        var clipped = 0
        for code in max(0, whiteCode - 2)..<256 { clipped += histogram[code] }
        return PreviewLumaStats(meanLinear: sum / Double(total),
                                p99Linear: lut[p99Code],
                                clippedFraction: Double(clipped) / Double(total),
                                iso: iso, shutter: shutter, timestamp: timestamp)
    }
}

/// What the night plan was based on; written to the burst manifest (`BurstManifest.nightPlan`).
struct NightPlanRecord: Codable, Equatable {
    var source: String
    var aePinned: Bool
    var meteredISO: Double
    var meteredShutter: Double
    var aeMaxExposure: Double?
    var preview: PreviewLumaStats?
    var previewAgeSeconds: Double?
    var targetExposureISOSeconds: Double
    var exposureDeficitEV: Double
    var tripod: Bool
    var gyroRMS: Double?
    /// Seconds the planner waited for gyro samples before planning (nil in older manifests), and whether it
    /// had a shake estimate at all (false: no samples even after the wait, Auto planned handheld).
    var gyroWaitSeconds: Double?
    var gyroAvailable: Bool?
    var handheldShutterCap: Double?
    var totalExposureTargetSeconds: Double
    var maxFrames: Int
    var longFrames: Int
    var iso: Double
    var shutter: Double
    var shortFrames: Int
    var shortISO: Double?
    var shortShutter: Double?
    var highlightsLikelyClipped: Bool
    // Optional so older manifests still decode.
    /// "auto" / "tripod" / "handheld": what the user asked for. `tripod` above is the effective decision.
    var stabilityMode: String?
    /// Auto mode only: true when the gyro RMS was below `stillGyroRMSThreshold`.
    var detectedStill: Bool?
    /// True when the deficit is only a lower bound (AE pinned, preview absent/too dark): full budget planned.
    var unknownDeficit: Bool?
    /// Frames the budget asked for before the frame limit was applied.
    var wantedFrames: Int?
    /// ISO ceiling in force for the chosen split (normal 3200, or the escalated Max ISO setting).
    var isoCeiling: Double?
    /// The Max ISO setting's ceiling (before the format max clamp).
    var isoCeilingSetting: Double?
    /// True when the photon-starved escalation raised the ceiling above `isoCeilingNormal`.
    var isoEscalated: Bool?
    /// Tripod length budget in seconds in force (24/48/60); nil in older manifests.
    var tripodBudgetSeconds: Double?
}

/// Tripod / handheld choice for the night plan.
enum StabilityMode: String, CaseIterable, Codable {
    case auto, tripod, handheld
    var label: String {
        switch self { case .auto: return "Auto"; case .tripod: return "Tripod"; case .handheld: return "Handheld" }
    }
}

/// Total exposure budget for tripod night bursts (each frame is already at the device's 1 s max
/// shutter, so more total time can only come from more frames).
enum TripodLength: Int, CaseIterable, Codable {
    case standard = 24, long = 48, extraLong = 60
    var budgetSeconds: Double { Double(rawValue) }
    var label: String {
        switch self {
        case .standard: return "Standard 24 s"
        case .long: return "Long 48 s"
        case .extraLong: return "Extra long 60 s"
        }
    }
}

struct NightExposurePlanner {
    // MARK: Constants
    /// AE counts as pinned when the metered ISO is at least this fraction of the format max.
    static let aePinnedISOFraction = 0.9
    /// Old AE method: 1 EV of highlight margin below the camera's mid-grey exposure.
    static let aeMarginFactor = 0.5
    /// Preview target: scene mean at 18% grey - 1 EV (linear).
    static let targetMean = 0.18 * 0.5
    /// Keep the preview's 99th percentile below this linear level.
    static let clipTarget = 0.9
    /// The highlight constraint may pull the exposure down by at most this many EV.
    static let maxHighlightPullEV = 2.0
    /// Below this linear mean the preview is mostly noise and cannot be trusted.
    static let minUsableMean = 0.002
    /// Preview statistics older than this are ignored.
    static let maxPreviewAge = 3.0
    /// Normal per-frame ISO ceiling: beyond it extra analog gain mostly amplifies read noise.
    static let isoCeilingNormal = 3200.0
    /// Auto stability: gyro RMS (rad/s, last second) below this counts as "phone is resting still".
    /// Measured: 0.006 on a solid surface (gyro noise floor ~0.002-0.006); 0.045 handheld. 0.01 sits
    /// above the resting floor with margin and far below any hand tremor.
    static let stillGyroRMSThreshold = 0.01
    /// During a tripod-planned burst in Auto stability, gyro RMS above this counts as "picked up":
    /// well above resting (0.006) and wind/tap vibration, below handheld (0.045).
    static let burstMotionGyroRMS = 0.03
    /// Consecutive per-frame checks above `burstMotionGyroRMS` that end the burst early.
    static let burstMotionStrikes = 2

    /// True when a frame-boundary gyro reading says the phone is being held although the burst was
    /// planned as tripod. Only Auto stability reacts: explicit Tripod never stops, handheld plans
    /// already use short shutters. No gyro data counts as not moving.
    static func isMovingDuringTripodBurst(stability: StabilityMode, plannedTripod: Bool, gyroRMS: Double?) -> Bool {
        guard stability == .auto, plannedTripod, let w = gyroRMS else { return false }
        return w > burstMotionGyroRMS
    }

    /// Updates the running strike count with one reading and says whether the burst should end now.
    static func motionStopDecision(strikes: Int, moving: Bool) -> (strikes: Int, stop: Bool) {
        let next = moving ? strikes + 1 : 0
        return (next, next >= burstMotionStrikes)
    }
    /// Upper bound on handheld night-plan long frames (merge streams mmap'd frames, so memory is not
    /// the limit; disk/time are). Tripod bursts use `frameCap(tripod:tripodLength:)` instead.
    static let nightMaxFrames = 30
    /// Tripod frame cap: 1.25 x the budget (24 s -> 30, 48 s -> 60, 60 s -> 75), headroom for
    /// shutters a little under 1 s. Each frame is ~48 MB on disk (.cfa + DNG).
    static let tripodFrameCapFactor = 1.25
    static func frameCap(tripod: Bool, tripodLength: TripodLength) -> Int {
        tripod ? Int((tripodLength.budgetSeconds * tripodFrameCapFactor).rounded(.up)) : nightMaxFrames
    }
    /// Handheld blur budget in pixels for one frame, and the shutter range it maps into.
    static let blurBudgetPixels = 4.0
    static let defaultHandheldShutter = 0.1
    static let handheldShutterRange = (1.0 / 30.0)...0.25
    /// 35 mm-equivalent focal length of the main camera (24 mm) and the sensor width in pixels.
    static let focalLength35mm = 24.0
    static let sensorWidthPixels = 4032.0
    /// Tripod total exposure: 8 s at E = 400 ISO-s, +4 s per stop darker (scaled by budget / 24 s for the
    /// longer Tripod lengths), within 8 s...the Tripod length budget (24 s Standard).
    static let tripodTotalBase = 8.0
    static let tripodTotalPerStop = 4.0
    static let tripodTotalMin = 8.0
    static let standardTripodBudget = 24.0
    static let referenceExposure = 400.0
    /// Handheld total exposure: a quarter of the tripod budget, within 1.5...4 s.
    static let handheldTotalRange = 1.5...4.0
    static let minFrames = 4
    /// Budget used when the deficit is unknown (AE pinned, no usable preview).
    static func tripodMaxBudget(_ length: TripodLength = .standard) -> Double { length.budgetSeconds }
    static var handheldMaxBudget: Double { handheldTotalRange.upperBound }
    /// Short highlight frames: -3 EV via shutter at the same ISO.
    static let shortFrameEV = -3.0

    struct Limits: Equatable {
        var minISO: Double
        var maxISO: Double
        var minShutter: Double
        var maxShutter: Double
        /// The AE's own shutter ceiling (activeMaxExposureDuration), for the record.
        var aeMaxShutter: Double?
    }

    struct Input {
        var meteredISO: Double
        var meteredShutter: Double
        var limits: Limits
        var preview: PreviewLumaStats?
        /// Host-clock "now" used to age the preview statistics.
        var now: TimeInterval
        var stability: StabilityMode = .auto
        /// RMS angular rate (rad/s) over the last second, if the gyro is running.
        var gyroRMS: Double?
        /// User's frame-count setting, used as the maximum number of long frames.
        var maxFrames: Int
        var protectHighlights: Bool
        /// Tripod total-exposure budget (applies when the plan is tripod-style).
        var tripodLength: TripodLength = .standard
        /// Max ISO setting: ceiling used when photon-starved (0 or below = device max). Normal ceiling stays 3200.
        var isoCeilingSetting: Double = NightExposurePlanner.isoCeilingNormal
    }

    enum Source: String {
        case preview, autoExposure = "ae"
        /// AE pinned and the preview is absent or too dark: the deficit is unknown, plan the full budget.
        case autoExposureFloorMaxBudget = "ae-floor-max-budget"
    }

    struct Plan: Equatable {
        var iso: Double
        var shutter: Double
        var longFrames: Int
        var shortFrames: Int
        var shortISO: Double
        var shortShutter: Double
        var record: NightPlanRecord

        var totalFrames: Int { longFrames + shortFrames }
        var totalExposureSeconds: Double { Double(longFrames) * shutter + Double(shortFrames) * shortShutter }
    }

    // MARK: Pieces

    static func isAEPinned(meteredISO: Double, maxISO: Double) -> Bool {
        maxISO > 0 && meteredISO >= maxISO * aePinnedISOFraction
    }

    /// Whether the plan should be tripod-style and whether that was detected.
    static func isStill(_ input: Input) -> (still: Bool, detected: Bool?) {
        switch input.stability {
        case .tripod: return (true, nil)
        case .handheld: return (false, nil)
        case .auto:
            // No gyro data (not running / stale) is treated as handheld.
            guard let w = input.gyroRMS else { return (false, false) }
            let still = w < stillGyroRMSThreshold
            return (still, still)
        }
    }

    /// Per-frame exposure (ISO-s) wanted and where it came from. `unknownDeficit` means the value is
    /// only a lower bound (AE pinned and the preview is absent, stale or below `minUsableMean`).
    static func targetExposure(_ input: Input) -> (exposure: Double, source: Source, pinned: Bool,
                                                   usedPreview: PreviewLumaStats?, unknownDeficit: Bool) {
        let aeExposure = input.meteredISO * input.meteredShutter
        let pinned = isAEPinned(meteredISO: input.meteredISO, maxISO: input.limits.maxISO)
        let aeBased = aeExposure * aeMarginFactor
        guard pinned else { return (aeBased, .autoExposure, false, nil, false) }
        if let p = input.preview, input.now - p.timestamp <= maxPreviewAge, p.exposure > 0, p.meanLinear > 0 {
            let eMean = p.exposure * targetMean / p.meanLinear
            if p.meanLinear >= minUsableMean {
                let eHighlight = p.p99Linear > 0 ? p.exposure * clipTarget / p.p99Linear : eMean
                var e = max(min(eMean, eHighlight), eMean / pow(2, maxHighlightPullEV))
                e = max(e, aeBased)
                return (e, .preview, true, p, false)
            }
            // Mostly noise: only a lower-bound hint, but still extrapolate when it exceeds the AE value.
            return (max(eMean, aeExposure), .autoExposureFloorMaxBudget, true, nil, true)
        }
        return (aeExposure, .autoExposureFloorMaxBudget, true, nil, true)
    }

    /// Longest handheld shutter that keeps rotational blur within the pixel budget.
    static func handheldShutterCap(gyroRMS: Double?) -> Double {
        guard let w = gyroRMS, w > 0 else { return defaultHandheldShutter }
        let focalPixels = sensorWidthPixels * focalLength35mm / 36.0
        let t = blurBudgetPixels / (w * focalPixels)
        return min(max(t, handheldShutterRange.lowerBound), handheldShutterRange.upperBound)
    }

    /// Total exposure time the burst should gather (seconds), darker scenes get more.
    static func totalExposureTarget(exposure: Double, tripod: Bool, unknownDeficit: Bool = false,
                                    tripodLength: TripodLength = .standard) -> Double {
        if unknownDeficit { return tripod ? tripodMaxBudget(tripodLength) : handheldMaxBudget }
        let stops = log2(max(exposure, 1e-6) / referenceExposure)
        // Handheld is always derived from the Standard 24 s curve so it never changes with Tripod length.
        let scale = tripod ? tripodLength.budgetSeconds / standardTripodBudget : 1
        let upper = tripod ? tripodLength.budgetSeconds : standardTripodBudget
        let tripodTotal = min(max(tripodTotalBase + tripodTotalPerStop * scale * stops, tripodTotalMin), upper)
        if tripod { return tripodTotal }
        return min(max(tripodTotal / 4, handheldTotalRange.lowerBound), handheldTotalRange.upperBound)
    }

    /// Splits exposure into shutter (longest allowed, at the lowest ISO) and ISO.
    static func split(exposure: Double, maxShutter: Double, limits: Limits,
                      isoCeiling: Double = isoCeilingNormal) -> (iso: Double, shutter: Double) {
        let ceiling = min(isoCeiling, limits.maxISO)
        var shutter = min(maxShutter, exposure / limits.minISO)
        shutter = min(max(shutter, limits.minShutter), limits.maxShutter)
        let iso = min(max(exposure / shutter, limits.minISO), max(ceiling, limits.minISO))
        return (iso, shutter)
    }

    // MARK: Plan

    static func plan(_ input: Input) -> Plan? {
        guard input.meteredISO > 0, input.meteredShutter > 0, input.limits.minISO > 0,
              input.limits.maxShutter > 0 else { return nil }
        let target = targetExposure(input)
        let (tripod, detected) = isStill(input)
        let cap = tripod ? input.limits.maxShutter : handheldShutterCap(gyroRMS: input.gyroRMS)
        let normalCeiling = min(isoCeilingNormal, input.limits.maxISO)
        let settingCeiling = input.isoCeilingSetting > 0 ? min(input.isoCeilingSetting, input.limits.maxISO)
                                                         : input.limits.maxISO
        var exposure = target.exposure
        if target.unknownDeficit {
            // The scene is at least as dark as the pinned AE says, probably far darker: plan for what the
            // longest shutter at the normal ISO ceiling collects, never less than the lower bound.
            exposure = max(exposure, min(cap, input.limits.maxShutter) * normalCeiling)
        }
        var ceiling = normalCeiling
        var (iso, shutter) = split(exposure: exposure, maxShutter: cap, limits: input.limits, isoCeiling: ceiling)
        var deficit = log2(exposure / (iso * shutter))

        // Photon-starved: the normal ceiling cannot reach the target, so the budget goes to its maximum
        // first and, when the Max ISO setting allows, the ISO ceiling is raised toward it.
        let starved = deficit > 0.05
        var total = totalExposureTarget(exposure: exposure, tripod: tripod, unknownDeficit: target.unknownDeficit,
                                        tripodLength: input.tripodLength)
        if starved { total = max(total, tripod ? tripodMaxBudget(input.tripodLength) : handheldMaxBudget) }
        var escalated = false
        if starved, settingCeiling > normalCeiling {
            ceiling = settingCeiling
            (iso, shutter) = split(exposure: exposure, maxShutter: cap, limits: input.limits, isoCeiling: ceiling)
            deficit = log2(exposure / (iso * shutter))
            escalated = true
        }

        let maxFrames = max(1, input.maxFrames)
        let wanted = Int((total / shutter).rounded(.up))
        let longFrames = min(maxFrames, max(min(minFrames, maxFrames), wanted))

        var shortFrames = 0
        var shortISO = iso
        var shortShutter = shutter
        if input.protectHighlights {
            shortFrames = longFrames >= 8 ? 3 : 2
            let factor = pow(2, shortFrameEV)
            shortShutter = shutter * factor
            if shortShutter < input.limits.minShutter {
                // Shutter floor reached: take the rest of the -3 EV from ISO.
                shortISO = max(input.limits.minISO, iso * shortShutter / input.limits.minShutter)
                shortShutter = input.limits.minShutter
            }
        }

        var clipped = false
        if let p = target.usedPreview ?? input.preview, p.exposure > 0 {
            clipped = p.p99Linear * (iso * shutter) / p.exposure > clipTarget || p.clippedFraction > 0.005
        }

        let record = NightPlanRecord(
            source: target.source.rawValue,
            aePinned: target.pinned,
            meteredISO: input.meteredISO,
            meteredShutter: input.meteredShutter,
            aeMaxExposure: input.limits.aeMaxShutter,
            preview: input.preview,
            previewAgeSeconds: input.preview.map { input.now - $0.timestamp },
            targetExposureISOSeconds: exposure,
            exposureDeficitEV: max(0, deficit),
            tripod: tripod,
            gyroRMS: input.gyroRMS,
            handheldShutterCap: tripod ? nil : cap,
            totalExposureTargetSeconds: total,
            maxFrames: maxFrames,
            longFrames: longFrames,
            iso: iso,
            shutter: shutter,
            shortFrames: shortFrames,
            shortISO: shortFrames > 0 ? shortISO : nil,
            shortShutter: shortFrames > 0 ? shortShutter : nil,
            highlightsLikelyClipped: clipped,
            stabilityMode: input.stability.rawValue,
            detectedStill: detected,
            unknownDeficit: target.unknownDeficit,
            wantedFrames: wanted,
            isoCeiling: ceiling,
            isoCeilingSetting: input.isoCeilingSetting,
            isoEscalated: escalated,
            tripodBudgetSeconds: input.tripodLength.budgetSeconds)
        return Plan(iso: iso, shutter: shutter, longFrames: longFrames, shortFrames: shortFrames,
                    shortISO: shortISO, shortShutter: shortShutter, record: record)
    }

    /// One-line human summary for Settings / the manifest's exposureNote.
    static func summary(_ plan: Plan) -> String {
        let r = plan.record
        let label: String
        switch r.stabilityMode {
        case "auto": label = r.tripod ? "Still (auto)" : "Handheld (auto)"
        default: label = r.tripod ? "Tripod" : "Handheld"
        }
        var s = String(format: "%@: %d x %@ ISO %.0f", label,
                       plan.longFrames, formatShutter(plan.shutter), plan.iso)
        if plan.shortFrames > 0 {
            s += String(format: " + %d short %@ ISO %.0f", plan.shortFrames, formatShutter(plan.shortShutter), plan.shortISO)
        }
        s += String(format: " (%.1fs total)", plan.totalExposureSeconds)
        switch r.source {
        case Source.preview.rawValue:
            if let p = r.preview {
                s += String(format: ". Metered from preview (AE pinned at ISO %.0f, %@): mean %.1f%%, p99 %.0f%%",
                            r.meteredISO, formatShutter(r.meteredShutter), p.meanLinear * 100, p.p99Linear * 100)
            }
        case Source.autoExposureFloorMaxBudget.rawValue:
            s += String(format: ". AE pinned at ISO %.0f, %@ (scene darker than preview can measure: full %.0fs budget)",
                        r.meteredISO, formatShutter(r.meteredShutter), r.totalExposureTargetSeconds)
        default:
            s += String(format: ". Metered ISO %.0f at %@", r.meteredISO, formatShutter(r.meteredShutter))
        }
        if r.exposureDeficitEV > 0.05 { s += String(format: ", %.1f EV under target", r.exposureDeficitEV) }
        if let cap = r.handheldShutterCap {
            s += r.gyroRMS.map { String(format: ", shake %.3f rad/s -> cap %@", $0, formatShutter(cap)) }
                ?? ", cap \(formatShutter(cap))"
        }
        if let w = r.wantedFrames, w > plan.longFrames {
            s += ". Frame limit \(r.maxFrames) reached (\(w) wanted)"
        } else if plan.longFrames > 16 {
            let cap = r.tripod ? frameCap(tripod: true, tripodLength: TripodLength(rawValue: Int(r.tripodBudgetSeconds ?? standardTripodBudget)) ?? .standard)
                              : nightMaxFrames
            s += ". Night plan uses up to \(cap) frames"
        }
        if let c = r.isoCeiling {
            s += String(format: ". ISO ceiling %.0f%@", c, r.isoEscalated == true ? " (photon-starved)" : "")
        }
        if r.highlightsLikelyClipped && plan.shortFrames == 0 { s += ". Highlights may clip: consider Protect highlights" }
        return s
    }

    static func formatShutter(_ t: Double) -> String {
        if t >= 0.3 { return String(format: "%.1fs", t) }
        return String(format: "1/%.0fs", 1 / t)
    }
}
