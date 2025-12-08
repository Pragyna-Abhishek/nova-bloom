//
//  ReferenceSelector.swift
//  Nova Bloom
//
//  Phase 4: choose the sharpest of the first few frames by gradient energy of the Bayer-luma image.
//

import Foundation

enum ReferenceSelector {
    /// Mean squared gradient of `pyramid.levels[level]` normalized by squared mean brightness (so
    /// frames with different exposure compare fairly). Level 1 by default: the 2x2 average suppresses
    /// noise, which would otherwise inflate gradient energy of noisy-but-blurry frames.
    static func sharpness(of pyramid: LumaPyramid, level: Int = 1) -> Float {
        let img = pyramid.levels[min(level, pyramid.levels.count - 1)]
        let w = img.width, h = img.height
        guard w > 2, h > 2 else { return 0 }
        var total = 0.0
        img.data.withUnsafeBufferPointer { p in
            for y in 1..<(h - 1) {
                var rowSum: Float = 0
                let r = y * w
                for x in 1..<(w - 1) {
                    let gx = p[r + x + 1] - p[r + x - 1]
                    let gy = p[r + x + w] - p[r + x - w]
                    rowSum += gx * gx + gy * gy
                }
                total += Double(rowSum)
            }
        }
        let energy = Float(total / Double((w - 2) * (h - 2)))
        let m = max(img.mean, 1e-4)
        return energy / (m * m)
    }

    /// Index (into `pyramids`) of the sharpest of the first `limit` frames.
    static func select(from pyramids: [LumaPyramid], limit: Int = 3) -> Int {
        var best = 0
        var bestScore: Float = -1
        for i in 0..<min(limit, pyramids.count) {
            let s = sharpness(of: pyramids[i])
            if s > bestScore { bestScore = s; best = i }
        }
        return best
    }
}
