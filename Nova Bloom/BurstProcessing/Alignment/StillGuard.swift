//
//  StillGuard.swift
//  Nova Bloom
//
//  Pure sanity check on a tile alignment field when the gyro says the phone did not move.
//
//  On dark frames almost every tile is "flat" (C792E50C: 75 of 11970 tiles had texture), so the field is
//  built from a handful of textured tiles whose matches, on periodic structure (shelf slats) in noise,
//  jump to a neighbouring line: vectors of 10-70 px on a phone resting on a base. Merging with those
//  vectors copies each line next to itself (doubled edges, soft stack), while the same frames merged
//  without alignment are sharp. When the gyro-predicted motion is tiny, only a small deviation from the
//  burst-wide translation is believable; anything else is replaced by that translation.
//

import Foundation
import simd

enum StillGuard {
    /// Gyro angular-rate RMS (rad/s, over the window between the two frames) below which the phone counts as
    /// still. Same value as `NightExposurePlanner.stillGyroRMSThreshold` (resting ~0.006, handheld ~0.045).
    static let stillRateRMS = 0.01
    /// Largest believable deviation of a tile from the field's translation while still (half-res pixels).
    static let maxDeviation: Float = 1.0
    /// A burst-wide translation larger than this (half-res pixels) is not believable on a still phone.
    static let maxTranslation: Float = 3.0
    /// Tiles at or below this confidence (flat tiles are capped at 0.5) do not vote for the translation.
    static let voteConfidence: Float = 0.5

    /// Median vector of the confident tiles (zero when there are none).
    static func translation(of field: AlignmentField) -> SIMD2<Float> {
        let idx = field.confidence.indices.filter { field.confidence[$0] > voteConfidence }
        guard !idx.isEmpty else { return .zero }
        let xs = idx.map { field.vectors[$0].x }.sorted(), ys = idx.map { field.vectors[$0].y }.sorted()
        return SIMD2<Float>(xs[xs.count / 2], ys[ys.count / 2])
    }

    /// RMS of the angular rate magnitude of the samples between the two timestamps; nil without samples there.
    /// The attitude quaternion drifts on a resting phone (C792E50C: a 6 px "motion" by the end of 48 s while the
    /// image moved 0.4 px), so stillness is judged from the rates, and the attitude seed is dropped when still.
    static func rateRMS(samples: [GyroSample], from t0: Double, to t1: Double) -> Double? {
        let lo = min(t0, t1), hi = max(t0, t1)
        var sum = 0.0, n = 0
        for s in samples where s.timestamp >= lo - 0.5 && s.timestamp <= hi + 0.5 {
            guard let r = s.rotationRate, r.count >= 3 else { continue }
            sum += r[0] * r[0] + r[1] * r[1] + r[2] * r[2]
            n += 1
        }
        return n > 0 ? (sum / Double(n)).squareRoot() : nil
    }

    static func isStill(samples: [GyroSample], from t0: Double, to t1: Double) -> Bool {
        guard let rms = rateRMS(samples: samples, from: t0, to: t1) else { return false }
        return rms < stillRateRMS
    }

    /// Returns the field with every vector that deviates from the confident-tile translation by more than
    /// `maxDeviation` replaced by that translation (clamped to `maxTranslation`). Call only for a still phone.
    static func apply(to field: AlignmentField) -> (field: AlignmentField, replaced: Int) {
        var t = translation(of: field)
        let len = simd_length(t)
        if len > maxTranslation { t *= maxTranslation / len }
        var out = field
        var replaced = 0
        for i in out.vectors.indices where simd_length(out.vectors[i] - t) > maxDeviation {
            out.vectors[i] = t
            replaced += 1
        }
        return (out, replaced)
    }
}
