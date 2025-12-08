//
//  BlackLevelEstimator.swift
//  Nova Bloom
//
//  Per-burst black pedestal. The DNG BlackLevel is one number, but at high ISO
//  the real pedestal drifts by a count or two and differs between colour channels. In a scene lit
//  only by a sliver of light that is the whole signal in the shadows: after the ~8 stop lift the
//  render applies, a 1 count error in green alone gives a green cast and crushed or clipped blacks.
//  Without a lens-covered calibration we read the pedestal from the data: the darkest 1% of 32x32-pixel
//  blocks (chosen on all four channels together). The result never exceeds the nominal level and
//  falls at most 1 count (14-bit buffer units) below it.
//

import Foundation

enum BlackLevelEstimator {
    /// Black level indexed by 2x2 position (y * 2 + x), the layout `NoiseCalibrationEntry.blackMean` uses.
    static func estimate(frames: [BayerBurstFrame], maxSamples: Int = 6, block: Int = 32) -> [Double]? {
        guard let first = frames.first else { return nil }
        let info = first.info
        let w = info.activeWidth, h = info.activeHeight, bw = info.bufferWidth
        let step = max(1, frames.count / maxSamples)
        let sampled = stride(from: 0, to: frames.count, by: step).prefix(maxSamples).map { frames[$0] }
        let bx = w / block, by = h / block
        guard bx > 8, by > 8 else { return nil }

        var sums = [Double](repeating: 0, count: bx * by * 4)   // per block, per 2x2 position
        var used = 0
        for frame in sampled {
            let fi = frame.info
            guard fi.bufferWidth == bw, fi.activeWidth == w, fi.activeHeight == h,
                  let data = try? Data(contentsOf: frame.cfaURL, options: .mappedIfSafe),
                  data.count >= fi.bufferWidth * fi.bufferHeight * 2 else { continue }
            used += 1
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt16.self)
                for j in 0..<by {
                    for i in 0..<bx {
                        var s = [Double](repeating: 0, count: 4)
                        for y in 0..<block {
                            let row = (fi.cropY + j * block + y) * bw + fi.cropX + i * block
                            let py = (y & 1) * 2
                            for x in 0..<block { s[py + (x & 1)] += Double(p[row + x]) }
                        }
                        let o = (j * bx + i) * 4
                        for k in 0..<4 { sums[o + k] += s[k] }
                    }
                }
            }
        }
        guard used >= 2 else { return nil }
        let perPosition = Double(block * block / 4 * used)
        let blocks = bx * by
        let total = (0..<blocks).map { b in (0..<4).reduce(0.0) { $0 + sums[b * 4 + $1] } }
        let order = (0..<blocks).sorted { total[$0] < total[$1] }
        let take = max(8, blocks / 100)
        var mean = [Double](repeating: 0, count: 4)
        for b in order.prefix(take) { for k in 0..<4 { mean[k] += sums[b * 4 + k] / perPosition } }
        mean = mean.map { $0 / Double(take) }

        // One common pedestal, taken from the position that reads lowest. The sensor's channels share
        // a pedestal to within noise, while dim light does not fall equally on them: under warm light
        // green collects about twice the counts of red or blue, so in the darkest blocks green sits
        // above the pedestal by real signal. Per-channel offsets would subtract that signal and tint
        // the shadows magenta.
        //
        // Only lower the nominal level when every position in the darkest blocks reads below it (the
        // pedestal is then provably lower), and only by the least of them. If any position reads above
        // nominal, those blocks hold light and the lowest position is not evidence of the pedestal: with
        // 1 s frames in a dim room the old "lowest position" rule dropped it by a count and turned a
        // warm wall purple. Across the dev bursts the short-exposure pedestal reads 2-3 counts low,
        // the 1 s one within a count of nominal.
        let nominal = info.blackLevel
        guard let highest = mean.max(), highest < nominal else { return [Double](repeating: nominal, count: 4) }
        let pedestal = max(highest, nominal - 1)
        return [Double](repeating: pedestal, count: 4)
    }
}
