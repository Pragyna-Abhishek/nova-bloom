//
//  LensShading.swift
//  Nova Bloom
//
//  Vignetting correction from the DNG's OpcodeList3. iPhone 16 Pro Bayer DNGs carry one
//  FixVignetteRadial opcode (DNG 1.3+, opcode ID 3) with a corner gain of about 4x; Apple's raw
//  engine applies it, and without it our renders have dark corners. The gain is purely spatial
//  (same for every channel), so applying it to the merged CFA is equivalent to applying it after
//  demosaic as the DNG spec places it.
//
//  Parameters (big-endian doubles): k0...k4, cx, cy. With (cx, cy) the optical centre relative to
//  the image area and m the distance from it to the farthest corner,
//  r = |p - c| / m and gain = 1 + k0 r^2 + k1 r^4 + k2 r^6 + k3 r^8 + k4 r^10.
//

import Foundation

struct VignetteRadial: Equatable {
    var k: [Double]       // k0...k4
    var cx: Double
    var cy: Double
    /// Exponent on the gain: 1 = full correction as the DNG specifies, 0 = none.
    var strength: Double = 1

    func scaled(strength: Double) -> VignetteRadial {
        var v = self
        v.strength = strength
        return v
    }

    /// Reads the first FixVignetteRadial opcode of OpcodeList3 from a DNG, nil if there is none.
    static func load(dngURL: URL) -> VignetteRadial? {
        guard let file = try? TIFFReader.read(url: dngURL),
              let entry = file.rawIFD?[TIFFTag.opcodeList3] ?? file.entry(TIFFTag.opcodeList3) else { return nil }
        return parse(opcodeList: entry.data)
    }

    /// Opcode lists are always big-endian: count, then per opcode id, version, flags, size, params.
    static func parse(opcodeList data: Data) -> VignetteRadial? {
        let bytes = [UInt8](data)
        func u32(_ o: Int) -> Int? {
            guard o + 4 <= bytes.count else { return nil }
            return Int(bytes[o]) << 24 | Int(bytes[o + 1]) << 16 | Int(bytes[o + 2]) << 8 | Int(bytes[o + 3])
        }
        func f64(_ o: Int) -> Double? {
            guard o + 8 <= bytes.count else { return nil }
            var bits: UInt64 = 0
            for i in 0..<8 { bits = bits << 8 | UInt64(bytes[o + i]) }
            return Double(bitPattern: bits)
        }
        guard let count = u32(0) else { return nil }
        var p = 4
        for _ in 0..<count {
            guard let id = u32(p), let size = u32(p + 12) else { return nil }
            let params = p + 16
            if id == 3, size >= 56 {
                let v = (0..<7).compactMap { f64(params + 8 * $0) }
                guard v.count == 7, v.allSatisfy({ $0.isFinite }) else { return nil }
                return VignetteRadial(k: Array(v[0..<5]), cx: v[5], cy: v[6])
            }
            p = params + size
        }
        return nil
    }

    func gain(x: Double, y: Double, width: Int, height: Int) -> Double {
        let w = Double(width), h = Double(height)
        let cxp = cx * w, cyp = cy * h
        let m = max(hypot(cxp, cyp), hypot(w - cxp, cyp), hypot(cxp, h - cyp), hypot(w - cxp, h - cyp))
        let r2 = ((x - cxp) * (x - cxp) + (y - cyp) * (y - cyp)) / (m * m)
        var g = 1.0, rn = 1.0
        for kk in k { rn *= r2; g += kk * rn }
        return strength == 1 ? g : pow(max(g, 1e-3), strength)
    }

    /// Multiplies samples by the gain and variance by gain^2. Pixel centres are at +0.5.
    func apply(to merged: inout MergedCFA) {
        let w = merged.width, h = merged.height
        guard merged.samples.count == w * h, merged.variance.count == w * h else { return }
        merged.samples.withUnsafeMutableBufferPointer { s in
            merged.variance.withUnsafeMutableBufferPointer { v in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w {
                        let g = Float(gain(x: Double(x) + 0.5, y: Double(y) + 0.5, width: w, height: h))
                        let i = y * w + x
                        s[i] *= g
                        v[i] *= g * g
                    }
                }
            }
        }
    }
}
