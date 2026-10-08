//
//  BlackLevelEstimator.swift
//  Nova Bloom
//
//  Per-burst black pedestal read from the data. The DNG BlackLevel is one number and the lens-covered
//  calibration a snapshot taken at another sensor temperature: on long dark bursts the real pedestal
//  sits 2-4 counts (14-bit buffer units) BELOW both, drifts by a further 1-3 counts over the burst, and
//  is not constant across the four 2x2 positions. In a scene lit by a sliver of light that error is
//  most of the signal: the render lifts by up to ~10 stops, so a 2 count error maps the whole picture
//  to black (or to a grey haze).
//
//  A block mean over 64x64 pixels x N frames has a noise of ~0.05 counts, so the pedestal is simply the
//  lowest few of those block means: no block can read below the pedestal except by that noise. The
//  estimate is the 0.5th percentile of the burst-mean block values of each 2x2 position separately,
//  clamped to [lowest prior - maxDrop, prior] where `prior` is the calibration / nominal value. It can
//  therefore only lower the pedestal, and only by data that proves it is too high; the darkest blocks of
//  a scene hold a little light, so it errs slightly high. Per position (not "the lowest position for all",
//  the old rule that tinted dim stacks purple by leaving the other channels' pedestal too high): the
//  darkest blocks then render neutral. It also removes the dark-block light from each channel unevenly
//  (green, the most sensitive, loses most), a magenta bias that the hopeless-scene white balance
//  (`RenderAnalysis.hopelessMaxLogGain`) takes up.
//

import Foundation

enum BlackLevelEstimator {
    /// Largest correction below the prior pedestal, in 14-bit buffer counts.
    static let maxDrop = 12.0
    /// Quantile of the burst-mean block values that defines the pedestal.
    static let quantile = 0.005
    static let block = 64
    /// Burst-mean block spread (p95 - p0.5, counts) below which the data pedestal applies fully / above which not at all.
    static let starvedSpread = 8.0, litSpread = 20.0

    /// Pure core. `blockMeans` holds, per block, the burst-mean value of each 2x2 position
    /// (`blockMeans[b * 4 + k]`, k = y * 2 + x). `prior` is the per-position reference (calibration or
    /// nominal).
    static func pedestal(blockMeans: [Double], prior: [Double]) -> [Double] {
        let blocks = blockMeans.count / 4
        guard blocks >= 16, prior.count == 4 else { return prior }
        var spread = 0.0
        var qs = [Double](repeating: 0, count: 4)
        for k in 0..<4 {
            var v = [Double](); v.reserveCapacity(blocks)
            for b in 0..<blocks { v.append(blockMeans[b * 4 + k]) }
            v.sort()
            let q = v[min(blocks - 1, Int(quantile * Double(blocks)))]
            qs[k] = q
            spread = max(spread, v[min(blocks - 1, Int(0.95 * Double(blocks)))] - q)
        }
        // Only for photon-starved bursts: when the 5%..95% spread of the scene is a handful of counts the
        // pedestal error is as large as the picture. A scene with real contrast keeps its calibrated level
        // (its look was tuned on it and a count or two does not matter there).
        let t = ((spread - starvedSpread) / (litSpread - starvedSpread)).clamped01
        let weight = 1 - t * t * (3 - 2 * t)
        let ceiling = prior.min() ?? 0
        return (0..<4).map { k in
            let wanted = min(prior[k], max(qs[k], ceiling - maxDrop))
            return prior[k] + weight * (wanted - prior[k])
        }
    }

    /// Black level indexed by 2x2 position (y * 2 + x), the layout `NoiseCalibrationEntry.blackMean` uses.
    /// `prior` defaults to the nominal DNG level.
    static func estimate(frames: [BayerBurstFrame], prior: [Double]? = nil,
                         maxSamples: Int = 12) -> [Double]? {
        guard let first = frames.first else { return nil }
        let info = first.info
        let w = info.activeWidth, h = info.activeHeight, bw = info.bufferWidth
        let step = max(1, frames.count / maxSamples)
        let sampled = stride(from: 0, to: frames.count, by: step).prefix(maxSamples).map { frames[$0] }
        let bx = w / block, by = h / block
        guard bx > 8, by > 8 else { return nil }
        let nominal = info.blackLevel
        // Hot / saturated pixels must not move a block mean: clamp to a window around nominal that is
        // wide (several read-noise sigmas) compared with the faint signals this is about.
        let lo = Float(nominal - 64), hi = Float(nominal + 64)

        var sums = [Double](repeating: 0, count: bx * by * 4)
        var used = 0
        for frame in sampled {
            let fi = frame.info
            guard fi.bufferWidth == bw, fi.activeWidth == w, fi.activeHeight == h,
                  let data = try? frame.loadCFA(),
                  data.count >= fi.bufferWidth * fi.bufferHeight * 2 else { continue }
            used += 1
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt16.self)
                for j in 0..<by {
                    for i in 0..<bx {
                        var s = [Float](repeating: 0, count: 4)
                        for y in 0..<block {
                            let row = (fi.cropY + j * block + y) * bw + fi.cropX + i * block
                            let py = (y & 1) * 2
                            var a: Float = 0, b: Float = 0
                            var x = 0
                            while x < block {
                                a += min(max(Float(p[row + x]), lo), hi)
                                b += min(max(Float(p[row + x + 1]), lo), hi)
                                x += 2
                            }
                            s[py] += a; s[py + 1] += b
                        }
                        let o = (j * bx + i) * 4
                        for k in 0..<4 { sums[o + k] += Double(s[k]) }
                    }
                }
            }
        }
        guard used >= 2 else { return nil }
        let perPosition = Double(block * block / 4 * used)
        let means = sums.map { $0 / perPosition }
        return pedestal(blockMeans: means, prior: prior ?? [Double](repeating: nominal, count: 4))
    }
}

private extension Double {
    var clamped01: Double { min(max(self, 0), 1) }
}
