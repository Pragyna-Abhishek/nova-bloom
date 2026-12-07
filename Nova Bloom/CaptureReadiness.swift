//
//  CaptureReadiness.swift
//  Nova Bloom
//
//  Pure decisions that make sure a burst starts from a known state (no AVFoundation / CoreMotion, so they
//  are unit-testable, like BurstOwnership / NightExposurePlanner):
//   * ExposureSettle: the requested shutter/ISO must be in effect on the device before a frame is taken,
//     and a delivered frame whose EXIF exposure is off by more than 10% is discarded and recaptured
//     (bounded). Cause in 765DACD2: frame 0 of a 0.1 s / ISO 3200 burst was taken at 1 s / ISO 12500.
//   * GyroWindow: the shake estimate for the stability decision, and how long the planner waits for it.
//   * DiagnosticsArming: wording of the diagnostics-burst badge and confirmation.
//

import Foundation

enum ExposureSettle {
    /// Relative tolerance for "the requested exposure is in effect" (device read-back or EXIF).
    static let tolerance = 0.10
    /// `setExposureModeCustom` is applied at most this many times per frame before capturing anyway.
    static let maxApplyAttempts = 2
    /// Recaptures of one frame / of the whole burst after a delivered frame had the wrong exposure.
    static let maxRecapturesPerFrame = 1
    static let maxRecapturesPerBurst = 3

    static func matches(requestedISO: Double, requestedShutter: Double,
                        actualISO: Double?, actualShutter: Double?, tolerance: Double = tolerance) -> Bool {
        guard let actualISO, let actualShutter, requestedISO > 0, requestedShutter > 0 else { return false }
        return abs(actualISO - requestedISO) <= requestedISO * tolerance
            && abs(actualShutter - requestedShutter) <= requestedShutter * tolerance
    }

    /// How long to wait for the completion handler of `setExposureModeCustom`. A change takes several
    /// preview frames to reach the sensor pipeline and each takes as long as the exposure in force: with
    /// the preview AE at 1 s the old 4 x shutter + 2 s (2.4 s for 0.1 s frames) expired first.
    static func deadline(requestedShutter: Double, currentShutter: Double) -> Double {
        min(20, max(requestedShutter * 4 + 2, currentShutter * 5 + 2))
    }

    enum ApplyOutcome: Equatable {
        case capture
        /// The device does not report the requested exposure yet: set it again.
        case reapply
        /// Attempts used up: capture, the sidecar records the mismatch (and the post-check may recapture).
        case captureAnyway
    }

    /// After the completion handler fired or its deadline passed. `attempt` counts from 0.
    static func afterApply(deviceMatches: Bool, attempt: Int) -> ApplyOutcome {
        if deviceMatches { return .capture }
        return attempt + 1 < maxApplyAttempts ? .reapply : .captureAnyway
    }

    enum Verdict: Equatable {
        case keep
        /// Discard the frame and capture its index again.
        case recapture
        /// Wrong exposure but no retries left (or the burst is ending): keep it, flagged in the sidecar.
        case keepMismatched
    }

    static func verdict(matches: Bool, frameRecaptures: Int, burstRecaptures: Int, stopping: Bool) -> Verdict {
        if matches { return .keep }
        if stopping || frameRecaptures >= maxRecapturesPerFrame || burstRecaptures >= maxRecapturesPerBurst {
            return .keepMismatched
        }
        return .recapture
    }
}

/// What happened while a frame's exposure was being applied (sidecar `settle*` keys).
struct ExposureSettleInfo: Equatable {
    var seconds: Double
    var attempts: Int
    /// The device reported the requested exposure when the frame was taken.
    var verified: Bool
}

/// A frame that was delivered with the wrong exposure and discarded (manifest `discardedFrames`).
struct DiscardedFrameRecord: Codable, Equatable {
    var index: Int
    var requestedISO: Double
    var requestedShutter: Double
    var actualISO: Double?
    var actualExposure: Double?
}

enum GyroWindow {
    /// Samples (30 Hz) needed in the analysis window, and the shortest history that is still accepted when
    /// the window is not full yet (about 0.5 s).
    static let minSamples = 10
    static let minimumSpan = 0.5
    static let minimumSamplesForSpan = 15
    /// Longest the planner waits for samples before planning without them.
    static let maxWait = 1.0
    static let freshness = 1.0

    /// RMS angular rate (rad/s) from `(timestamp, squared rate)` samples, nil without enough recent data.
    /// Skips the newest 0.3 s (the jolt of tapping the shutter) and uses the second before it; a short
    /// history (just started) is accepted when it spans >= 0.5 s.
    static func rms(samples: [(t: TimeInterval, w2: Double)], now: TimeInterval) -> Double? {
        guard let last = samples.last, now - last.t < freshness else { return nil }
        let recent = samples.filter { last.t - $0.t >= 0.3 && last.t - $0.t <= 1.3 }
        if recent.count >= minSamples { return mean(recent) }
        guard let first = samples.first, samples.count >= minimumSamplesForSpan,
              last.t - first.t >= minimumSpan else { return nil }
        return mean(samples)
    }

    private static func mean(_ s: [(t: TimeInterval, w2: Double)]) -> Double {
        (s.reduce(0) { $0 + $1.w2 } / Double(s.count)).squareRoot()
    }

    enum Readiness: Equatable {
        case ready
        case wait
        /// Waited `maxWait` without a usable estimate: plan as before (handheld in Auto) and record it.
        case giveUp
    }

    static func readiness(haveEstimate: Bool, waited: Double) -> Readiness {
        if haveEstimate { return .ready }
        return waited >= maxWait ? .giveUp : .wait
    }

    /// The gyro stream is dead or stalled and must be restarted. `sampleAge`: seconds since the newest
    /// sample (nil: none yet), `secondsSinceStart`: since the updates were started.
    static func needsRestart(isActive: Bool, sampleAge: Double?, secondsSinceStart: Double?) -> Bool {
        guard isActive else { return true }
        return (sampleAge ?? secondsSinceStart ?? 0) > 1.5
    }
}

enum DiagnosticsArming {
    static let badge = "Diagnostics burst armed"
    static let badgeHint = "Next shutter press takes a diagnostics burst. Tap to disarm."

    /// Confirmation shown when a diagnostics burst has been saved (it disarms itself).
    static func savedMessage(frames: Int, status: BurstStatus) -> String {
        let what = frames == 1 ? "1 frame" : "\(frames) frames"
        let tail = status == .cancelled ? " (stopped early)" : ""
        return "Diagnostics burst saved: \(what)\(tail). It is listed in Photos as \"Diagnostics\" and is not processed. Diagnostics is disarmed again."
    }
}
