//
//  BayerDebug.swift
//  Nova Bloom
//
//  Environment-gated diagnostics for the merge (Mac CLI only; the app never sets these):
//  NOVA_DUMP_EFFN=1      writes <run>-effn.png, the per-pixel effective N (var_ref / var_merged), 2x2 averaged,
//                        scaled so that N = framesMerged is white.
//  NOVA_REF_INDEX=<n>    forces the reference to the n-th kept frame (bypasses the sharpest-of-3 choice).
//  NOVA_MAX_FRAMES=<n>   merges only the first n kept frames (the forced reference is kept inside them).
//

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum BayerDebug {
    static let env = ProcessInfo.processInfo.environment
    static var dumpEffN: String? { env["NOVA_DUMP_EFFN"] }
    static var forcedReference: Int? { env["NOVA_REF_INDEX"].flatMap(Int.init) }
    static var maxFrames: Int? { env["NOVA_MAX_FRAMES"].flatMap(Int.init) }

    /// Writes the effective-N map as an 8-bit grayscale PNG (half resolution).
    static func writeEffN(_ merged: MergedCFA, to url: URL) {
        guard let n = merged.effectiveN, merged.width > 1, merged.height > 1 else { return }
        let w = merged.width / 2, h = merged.height / 2
        let top = Float(max(1, merged.framesMerged))
        var bytes = [UInt8](repeating: 0, count: w * h)
        var hist = [Int](repeating: 0, count: 9)
        for y in 0..<h {
            for x in 0..<w {
                let i = (2 * y) * merged.width + 2 * x
                let m = 0.25 * (n[i] + n[i + 1] + n[i + merged.width] + n[i + merged.width + 1])
                bytes[y * w + x] = UInt8(max(0, min(255, m / top * 255)))
                hist[min(8, Int(m / top * 8))] += 1
            }
        }
        let total = Float(w * h)
        print("effn histogram (share of pixels per N/frames octile 0..1): " + hist.map { String(format: "%.3f", Float($0) / total) }.joined(separator: " "))
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}
