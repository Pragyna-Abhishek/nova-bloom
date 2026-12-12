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
                    var a = s[i - 2]
                    var b = s[i + 2]
                    var c = s[i - 2 * w]
                    var d = s[i + 2 * w]
                    var e = s[i - 2 * w - 2]
                    var f = s[i - 2 * w + 2]
                    var g = s[i + 2 * w - 2]
                    var h = s[i + 2 * w + 2]
                    let mx = max(max(max(a, b), max(c, d)), max(max(e, f), max(g, h)))
                    let mn = min(min(min(a, b), min(c, d)), min(min(e, f), min(g, h)))
                    let t = k * vr[i].squareRoot()
                    if v - mx > t || mn - v > t {
                        // Selection network: after the last layer d and e hold the 4th and 5th smallest values (not a full sort).
                        if a > b { swap(&a, &b) }; if c > d { swap(&c, &d) }
                        if e > f { swap(&e, &f) }; if g > h { swap(&g, &h) }
                        if a > c { swap(&a, &c) }; if b > d { swap(&b, &d) }
                        if e > g { swap(&e, &g) }; if f > h { swap(&f, &h) }
                        if b > c { swap(&b, &c) }; if f > g { swap(&f, &g) }
                        if a > e { swap(&a, &e) }; if b > f { swap(&b, &f) }
                        if c > g { swap(&c, &g) }; if d > h { swap(&d, &h) }
                        if c > e { swap(&c, &e) }; if d > f { swap(&d, &f) }
                        if b > c { swap(&b, &c) }; if d > e { swap(&d, &e) }
                        if c > d { swap(&c, &d) }; if e > f { swap(&e, &f) }
                        if d > e { swap(&d, &e) }
                        op[i] = 0.5 * (d + e)
                        n += 1
                    }
                }
                if n > 0 { lock.lock(); replaced += n; lock.unlock() }
            }
        } } }
        return (out, replaced)
    }
}
