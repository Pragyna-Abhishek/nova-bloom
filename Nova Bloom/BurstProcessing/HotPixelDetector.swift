//
//  HotPixelDetector.swift
//  Nova Bloom
//
//  Per-burst hot/warm-pixel detection. A defective pixel sits at the same sensor position in every
//  frame, so stacking cannot average it out and the outlier test cannot reject it (the reference
//  has it too). Worse, stacking *reveals* warm pixels: one 2-3 sigma above its neighbours is
//  invisible in a single frame but stands ~10 sigma out of a 20-frame mean (seen as blue/white
//  specks after white balance on a 1 s / ISO 400 iPhone 16 Pro burst).
//
//  Detection therefore runs on the mean of up to `maxSamples` frames in sensor coordinates (on a
//  handheld burst the scene blurs in that mean while defects stay sharp). A pixel is flagged when
//  it exceeds the maximum of its 8 same-colour neighbours by more than `sigmas` standard deviations
//  of the mean, and its 4 direct (other-colour) neighbours are not lifted with it: light from a real
//  point source is spread over several pixels by the lens, a defect is not.
//

import Foundation

enum HotPixelDetector {
    /// Returns buffer indices (y * bufferWidth + x) of hot pixels.
    static func detect(frames: [BayerBurstFrame], maxSamples: Int = 8,
                       sigmas: Float = 6, maxNeighbourLift: Float = 0.2) -> [Int] {
        guard let first = frames.first, frames.count >= 3 else { return [] }
        let info = first.info
        let w = info.activeWidth, h = info.activeHeight, bw = info.bufferWidth
        let step = max(1, frames.count / maxSamples)
        let sampled = stride(from: 0, to: frames.count, by: step).prefix(maxSamples).map { frames[$0] }

        // Mean of the sampled frames, black subtracted, active area only.
        var mean = [Float](repeating: 0, count: w * h)
        var used = 0
        for frame in sampled {
            let fi = frame.info
            guard fi.bufferWidth == bw, fi.activeWidth == w, fi.activeHeight == h,
                  let data = try? Data(contentsOf: frame.cfaURL, options: .mappedIfSafe),
                  data.count >= fi.bufferWidth * fi.bufferHeight * 2 else { continue }
            used += 1
            let black = Float(fi.blackLevel)
            data.withUnsafeBytes { raw in
                let p = raw.bindMemory(to: UInt16.self)
                mean.withUnsafeMutableBufferPointer { m in
                    for y in 0..<h {
                        let src = (fi.cropY + y) * bw + fi.cropX
                        let dst = y * w
                        for x in 0..<w { m[dst + x] += Float(p[src + x]) - black }
                    }
                }
            }
        }
        guard used >= 3 else { return [] }
        let inv = 1 / Float(used)
        let range = Float(max(1, info.whiteLevel - info.blackLevel))
        let s = Float(info.noiseS ?? 5e-4), o = Float(info.noiseO ?? 1.3e-6)

        var out: [Int] = []
        mean.withUnsafeMutableBufferPointer { m in
            for i in 0..<m.count { m[i] *= inv }
            for y in 3..<(h - 3) {
                for x in 3..<(w - 3) {
                    let i = y * w + x
                    let v = m[i]
                    let l = m[i - 2], r = m[i + 2]
                    if v <= l || v <= r { continue }
                    var mx = max(l, r)
                    mx = max(mx, m[i - 2 * w], m[i + 2 * w])
                    mx = max(mx, m[i - 2 * w - 2], m[i - 2 * w + 2])
                    mx = max(mx, m[i + 2 * w - 2], m[i + 2 * w + 2])
                    let level = max(0, mx / range)
                    let sigma = ((s * level + o) * inv).squareRoot() * range
                    let excess = v - mx
                    guard excess > sigmas * sigma else { continue }
                    // Lift of each direct neighbour over the next same-colour pixel further out.
                    let lift = 0.25 * ((m[i - 1] - m[i - 3]) + (m[i + 1] - m[i + 3])
                                       + (m[i - w] - m[i - 3 * w]) + (m[i + w] - m[i + 3 * w]))
                    if lift < maxNeighbourLift * excess {
                        out.append((info.cropY + y) * bw + info.cropX + x)
                    }
                }
            }
        }
        return out
    }
}
