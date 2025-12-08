//
//  NoiseStats.swift
//  Nova Bloom
//
//  Pure noise measurement helpers used by the evaluation UI and tests.
//

import Foundation
import CoreImage
import CoreGraphics

enum NoiseStats {
    /// Sample standard deviation of Rec.709 luminance (values 0...1) inside `rect`.
    /// `rect` is in pixel coordinates with a top-left origin. Returns nil if the
    /// patch is empty or smaller than 2 pixels after clipping to the image.
    static func sigma(of image: CGImage, in rect: CGRect) -> Double? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let r = rect.integral.intersection(bounds)
        guard !r.isNull, r.width >= 1, r.height >= 1, r.width * r.height >= 2,
              let patch = image.cropping(to: r) else { return nil }
        guard let luma = luminance(of: patch) else { return nil }
        return sigma(ofLuma: luma)
    }

    /// `rect` is in Core Image coordinates (bottom-left origin, same space as `image.extent`).
    static func sigma(of image: CIImage, in rect: CGRect, context: CIContext = CIContext()) -> Double? {
        let r = rect.integral.intersection(image.extent)
        guard !r.isNull, r.width * r.height >= 2,
              let cg = context.createCGImage(image, from: r,
                                             format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return sigma(of: cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
    }

    static func sigma(ofLuma values: [Float]) -> Double? {
        guard values.count >= 2 else { return nil }
        var mean = 0.0
        for v in values { mean += Double(v) }
        mean /= Double(values.count)
        var acc = 0.0
        for v in values {
            let d = Double(v) - mean
            acc += d * d
        }
        return (acc / Double(values.count - 1)).squareRoot()
    }

    static func luminance(of image: CGImage) -> [Float]? {
        let w = image.width, h = image.height
        guard w > 0, h > 0,
              let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var pixels = [UInt16](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let ok = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h,
                                      bitsPerComponent: 16, bytesPerRow: w * 8,
                                      space: cs, bitmapInfo: info) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var out = [Float](repeating: 0, count: w * h)
        let scale: Float = 1.0 / 65535.0
        for i in 0..<(w * h) {
            let r = Float(UInt16(littleEndian: pixels[i * 4])) * scale
            let g = Float(UInt16(littleEndian: pixels[i * 4 + 1])) * scale
            let b = Float(UInt16(littleEndian: pixels[i * 4 + 2])) * scale
            out[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return out
    }
}
