//
//  SpeckFilter.swift
//  Nova Bloom
//
//  Single-sample outliers of a merged mosaic: pixels whose value sits more than `sigmas` merged standard
//  deviations above the largest (or below the smallest) of their 8 same-colour neighbours. Warm or telegraph
//  pixels that the per-burst hot-pixel list does not catch survive the merge (they are in the reference frame
//  and most others) and show as isolated blue/white or black dots once the exposure gain and the white
//  balance (blue x3) are applied. Real detail is spread over several samples by the lens, so a lone sample
//  that high is a defect; it is replaced by the median of its neighbours. Used only in the night look.
//

import Foundation

enum SpeckFilter {
    /// Number of standard deviations beyond all 8 neighbours.
    static let sigmas: Float = 3.5

    /// Returns the filtered samples and how many were replaced.
    static func apply(samples: [Float], variance: [Float], width w: Int, height h: Int, sigmas k: Float = SpeckFilter.sigmas) -> (samples: [Float], replaced: Int) {
        guard w > 8, h > 8, variance.count >= w * h, samples.count >= w * h else { return (samples, 0) }
        var out = samples
        var replaced = 0
        let lock = NSLock()
        samples.withUnsafeBufferPointer { s in variance.withUnsafeBufferPointer { vr in out.withUnsafeMutableBufferPointer { o in
            let op = o.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h - 4) { yy in
                let y = yy + 2
                var n = 0
                for x in 2..<(w - 2) {
                    let i = y * w + x
                    let v = s[i]
                    let nb = [s[i - 2], s[i + 2], s[i - 2 * w], s[i + 2 * w],
                              s[i - 2 * w - 2], s[i - 2 * w + 2], s[i + 2 * w - 2], s[i + 2 * w + 2]]
                    let mx = nb.max()!, mn = nb.min()!
                    let t = k * vr[i].squareRoot()
                    if v - mx > t || mn - v > t {
                        let sorted = nb.sorted()
                        op[i] = 0.5 * (sorted[3] + sorted[4])
                        n += 1
                    }
                }
                if n > 0 { lock.lock(); replaced += n; lock.unlock() }
            }
        } } }
        return (out, replaced)
    }
}
