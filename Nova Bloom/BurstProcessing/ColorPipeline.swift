//
//  ColorPipeline.swift
//  Nova Bloom
//
//  Pure-Swift color math and tone mapping for the minimal Phase 3 renderer (no Apple ISP,
//  no Core Image). Phase 6 replaces the simple pieces; the matrix math stays.
//

import Foundation

/// Row-major 3x3 matrix.
struct Mat3: Equatable {
    var m: [Double]   // 9 values

    static let identity = Mat3(m: [1, 0, 0, 0, 1, 0, 0, 0, 1])

    init(m: [Double]) {
        precondition(m.count == 9)
        self.m = m
    }

    static func *(a: Mat3, b: Mat3) -> Mat3 {
        var r = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 {
            r[i * 3 + j] = (0..<3).reduce(0.0) { $0 + a.m[i * 3 + $1] * b.m[$1 * 3 + j] }
        } }
        return Mat3(m: r)
    }

    func apply(_ v: [Double]) -> [Double] {
        (0..<3).map { i in m[i * 3] * v[0] + m[i * 3 + 1] * v[1] + m[i * 3 + 2] * v[2] }
    }

    func inverted() -> Mat3? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
        guard abs(det) > 1e-12 else { return nil }
        let inv = 1 / det
        return Mat3(m: [(e * i - f * h) * inv, (c * h - b * i) * inv, (b * f - c * e) * inv,
                        (f * g - d * i) * inv, (a * i - c * g) * inv, (c * d - a * f) * inv,
                        (d * h - e * g) * inv, (b * g - a * h) * inv, (a * e - b * d) * inv])
    }

    var rowSums: [Double] { (0..<3).map { m[$0 * 3] + m[$0 * 3 + 1] + m[$0 * 3 + 2] } }
}

enum ColorMath {
    /// Linear sRGB (D65) -> CIE XYZ (D65).
    static let srgbToXYZ = Mat3(m: [0.4124564, 0.3575761, 0.1804375,
                                    0.2126729, 0.7151522, 0.0721750,
                                    0.0193339, 0.1191920, 0.9503041])

    /// Camera (white-balanced) -> linear sRGB, derived from the DNG ColorMatrix.
    ///
    /// Choice: DNG's ColorMatrix maps XYZ to camera-native RGB for a calibration illuminant.
    /// ColorMatrix2 of Apple DNGs is for D65 (CalibrationIlluminant2), which is also sRGB's white,
    /// so no chromatic adaptation is needed: camFromSRGB = ColorMatrix * XYZ(sRGB). Each row is
    /// normalized to sum to 1 (the dcraw approach) so that a neutral camera value, after the
    /// AsShotNeutral white balance has equalized the channels to (1,1,1), maps to sRGB (1,1,1).
    /// The result is the inverse of that normalized matrix. Falls back to identity if the matrix
    /// is missing or singular.
    static func cameraToLinearSRGB(colorMatrix: [Double]) -> Mat3 {
        guard colorMatrix.count >= 9 else { return .identity }
        let cm = Mat3(m: Array(colorMatrix.prefix(9)))
        var camFromSRGB = cm * srgbToXYZ
        let sums = camFromSRGB.rowSums
        guard sums.allSatisfy({ abs($0) > 1e-9 }) else { return .identity }
        for i in 0..<3 { for j in 0..<3 { camFromSRGB.m[i * 3 + j] /= sums[i] } }
        return camFromSRGB.inverted() ?? .identity
    }

    /// Gains that make AsShotNeutral (camera RGB of a neutral surface) neutral, green = 1.
    static func whiteBalanceGains(asShotNeutral: [Double]) -> [Double] {
        guard asShotNeutral.count >= 3, asShotNeutral.allSatisfy({ $0 > 1e-6 }) else { return [1, 1, 1] }
        let g = asShotNeutral[1]
        return [g / asShotNeutral[0], 1, g / asShotNeutral[2]]
    }

    static func srgbEncode(_ x: Double) -> Double {
        let v = min(max(x, 0), 1)
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }
}

enum ToneMath {
    /// Extended Reinhard: x (1 + x / w^2) / (1 + x). Maps 0 -> 0 and `white` -> 1, monotonic.
    static func curve(_ x: Double, white: Double = 2.0) -> Double {
        let v = max(x, 0)
        return min(1, v * (1 + v / (white * white)) / (1 + v))
    }

    /// Exposure gain that lifts a dark scene: brings the `percentile` (0...1) of the sorted
    /// luminance samples to `target`, clamped to `minGain...maxGain`.
    static func autoGain(sortedLuminance: [Float], percentile: Double = 0.995, target: Double = 0.6,
                         minGain: Double = 1, maxGain: Double = 64) -> Double {
        guard !sortedLuminance.isEmpty else { return 1 }
        let idx = min(sortedLuminance.count - 1, max(0, Int(Double(sortedLuminance.count - 1) * percentile)))
        let p = Double(sortedLuminance[idx])
        guard p > 1e-6 else { return maxGain }
        return min(max(target / p, minGain), maxGain)
    }
}

struct RenderOptions {
    var asShotNeutral: [Double]
    var colorMatrix: [Double]
    /// Extra exposure in stops on top of the automatic gain.
    var exposureEV: Double = 0
    /// Fixed gain overriding auto exposure (tests).
    var fixedGain: Double?
    var toneWhitePoint: Double = 2.0
}

struct RenderedRGB {
    let width: Int
    let height: Int
    /// 8-bit sRGB-encoded RGBA (alpha 255), row-major.
    var rgba8: [UInt8]
    /// 16-bit linear sRGB RGBA after exposure gain (no tone curve), clamped to 0...1.
    var linear16: [UInt16]
    var exposureGain: Double
}

enum RawRenderMath {
    /// Half-res RGGB -> RGB (greens averaged) -> WB -> camera->sRGB -> exposure -> tone curve -> sRGB gamma.
    static func render(planes: [Float], width: Int, height: Int, options: RenderOptions) -> RenderedRGB {
        let wb = ColorMath.whiteBalanceGains(asShotNeutral: options.asShotNeutral)
        let m = ColorMath.cameraToLinearSRGB(colorMatrix: options.colorMatrix)
        let count = width * height

        // Linear sRGB at the merge's exposure scale.
        var lin = [Float](repeating: 0, count: count * 3)
        var lum = [Float]()
        lum.reserveCapacity(min(count, 200_000))
        let stride = max(1, count / 200_000)
        let k = m.m
        for i in 0..<count {
            let r = Double(planes[i * 4]) * wb[0]
            let g = 0.5 * Double(planes[i * 4 + 1] + planes[i * 4 + 2]) * wb[1]
            let b = Double(planes[i * 4 + 3]) * wb[2]
            let lr = Float(max(k[0] * r + k[1] * g + k[2] * b, 0))
            let lg = Float(max(k[3] * r + k[4] * g + k[5] * b, 0))
            let lb = Float(max(k[6] * r + k[7] * g + k[8] * b, 0))
            lin[i * 3] = lr; lin[i * 3 + 1] = lg; lin[i * 3 + 2] = lb
            if i % stride == 0 { lum.append(0.2126 * lr + 0.7152 * lg + 0.0722 * lb) }
        }
        lum.sort()
        let baseGain = options.fixedGain ?? ToneMath.autoGain(sortedLuminance: lum)
        let gain = baseGain * pow(2, options.exposureEV)

        var rgba8 = [UInt8](repeating: 255, count: count * 4)
        var lin16 = [UInt16](repeating: 65535, count: count * 4)
        for i in 0..<count {
            for c in 0..<3 {
                let v = Double(lin[i * 3 + c]) * gain
                lin16[i * 4 + c] = UInt16((min(max(v, 0), 1) * 65535).rounded())
                let t = ToneMath.curve(v, white: options.toneWhitePoint)
                rgba8[i * 4 + c] = UInt8((ColorMath.srgbEncode(t) * 255).rounded())
            }
        }
        return RenderedRGB(width: width, height: height, rgba8: rgba8, linear16: lin16, exposureGain: gain)
    }
}

// MARK: - DNG colour (Phase 6): camera -> XYZ (D50) -> linear Display P3

/// Colour management for the full-resolution renderer.
///
/// Output space: **Display P3** (D65 white, sRGB transfer curve), tagged by an embedded ICC profile
/// through `CGColorSpace.displayP3`. P3 keeps the saturated sodium/LED colours of night scenes that
/// sRGB would clip; every P3-capable display (all iPhones since the 7) shows it correctly and
/// colour-managed viewers convert it down for sRGB screens.
///
/// Method (DNG spec, "mapping camera color space to CIE XYZ", no ForwardMatrix):
/// 1. ColorMatrix1 is for CalibrationIlluminant1 (Apple: StdA, 2856 K), ColorMatrix2 for D65 (6504 K).
///    The sidecar carries no illuminant tags, so those Apple values are assumed.
/// 2. The camera neutral `n` (AsShotNeutral, possibly corrected by the low-light white balance) fixes
///    the scene colour temperature T: ColorMatrix(T) is interpolated linearly in inverse temperature
///    (mired) between the two matrices and T is the fixed point where the CCT of
///    `XYZ_white = ColorMatrix(T)^-1 * n` equals T (solved by bisection in mired).
/// 3. Camera -> XYZ(D50) = Bradford(XYZ_white -> D50) * ColorMatrix(T)^-1, XYZ(D50) -> XYZ(D65) by Bradford,
///    -> linear P3. The returned matrix takes **white-balanced** camera values (camera / n, so the
///    neutral is (1,1,1)) and a neutral input maps to P3 (1,1,1) exactly.
enum DNGColor {
    static let illuminant1Kelvin = 2856.0
    static let illuminant2Kelvin = 6504.0
    static let d50 = [0.96422, 1.0, 0.82521]
    /// D65 as used by Display P3 / sRGB (x 0.3127, y 0.3290), i.e. P3 (1,1,1) in XYZ.
    static let d65 = [0.9504559, 1.0, 1.0890578]

    static let bradford = Mat3(m: [0.8951, 0.2664, -0.1614,
                                   -0.7502, 1.7135, 0.0367,
                                   0.0389, -0.0685, 1.0296])

    /// Display P3 (D65) linear RGB -> XYZ (D65).
    static let p3ToXYZ = Mat3(m: [0.4865709, 0.2656677, 0.1982173,
                                  0.2289746, 0.6917385, 0.0792869,
                                  0.0000000, 0.0451134, 1.0439444])

    static var xyzToP3: Mat3 { p3ToXYZ.inverted() ?? .identity }

    /// CIE xy of a Planckian (black body) illuminant, Kim et al. cubic fit (1667-25000 K).
    static func planckianXY(kelvin: Double) -> (x: Double, y: Double) {
        let t = min(max(kelvin, 1667), 25000)
        let x = t <= 4000
            ? -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
            : -3.0258469e9 / (t * t * t) + 2.1070379e6 / (t * t) + 0.2226347e3 / t + 0.240390
        let y: Double
        if t <= 2222 { y = -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683 }
        else if t <= 4000 { y = -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867 }
        else { y = 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483 }
        return (x, y)
    }

    /// Per-channel gains (linear P3, luminance-preserving) that keep part of the scene illuminant's
    /// colour after white balance. Full white balance renders warm night light (tungsten, sodium,
    /// candles) as a neutral grey, which reads as wrong: people remember it warm and Apple's Night
    /// mode keeps it warm (stock shot of the test scene: R/G 1.40, B/G 0.69 vs 1.15 / 0.93 for a full
    /// balance). `amount` 0 = full balance, 1 = no adaptation; it is faded out above ~5000 K so
    /// daylight scenes are untouched.
    static func illuminantRetention(kelvin: Double, amount: Double) -> [Double] {
        let a = min(max(amount, 0), 1) * min(max((6000 - kelvin) / 3000, 0), 1)
        guard a > 1e-4 else { return [1, 1, 1] }
        let (x, y) = planckianXY(kelvin: kelvin)
        let xyz = [x / y, 1, (1 - x - y) / y]
        let rgb = xyzToP3.apply(xyz).map { max($0, 1e-3) }
        var g = rgb.map { pow($0, a) }
        let lum = p3Luma[0] * g[0] + p3Luma[1] * g[1] + p3Luma[2] * g[2]
        g = g.map { $0 / lum }
        return g
    }

    /// Bradford chromatic adaptation taking white `src` to white `dst` (XYZ).
    static func adaptation(from src: [Double], to dst: [Double]) -> Mat3 {
        let s = bradford.apply(src), d = bradford.apply(dst)
        let scale = Mat3(m: [d[0] / s[0], 0, 0, 0, d[1] / s[1], 0, 0, 0, d[2] / s[2]])
        return (bradford.inverted() ?? .identity) * scale * bradford
    }

    static func chromaticity(_ xyz: [Double]) -> (x: Double, y: Double) {
        let s = max(xyz[0] + xyz[1] + xyz[2], 1e-12)
        return (xyz[0] / s, xyz[1] / s)
    }

    /// McCamy's CCT approximation (accurate to a few kelvin between 2000 and 10000 K).
    static func cct(x: Double, y: Double) -> Double {
        let d = 0.1858 - y
        let n = (x - 0.3320) / (abs(d) < 1e-6 ? -1e-6 : d)
        return 449 * n * n * n + 3525 * n * n + 6823.3 * n + 5520.33
    }

    /// ColorMatrix(T): linear interpolation in inverse temperature, clamped to the two calibrations.
    static func interpolatedColorMatrix(cm1: [Double], cm2: [Double], temperature: Double) -> Mat3? {
        let has1 = cm1.count >= 9, has2 = cm2.count >= 9
        if has1 && !has2 { return Mat3(m: Array(cm1.prefix(9))) }
        if has2 && !has1 { return Mat3(m: Array(cm2.prefix(9))) }
        guard has1 && has2 else { return nil }
        let m1 = 1 / illuminant1Kelvin, m2 = 1 / illuminant2Kelvin
        let w = min(max((1 / max(temperature, 1) - m2) / (m1 - m2), 0), 1)   // 1 -> illuminant 1
        return Mat3(m: (0..<9).map { w * cm1[$0] + (1 - w) * cm2[$0] })
    }

    /// Scene colour temperature (K) for a camera neutral (DNG-style fixed point, bisection in mired).
    static func temperature(neutral: [Double], cm1: [Double], cm2: [Double]) -> Double {
        guard neutral.count >= 3, cm1.count >= 9 || cm2.count >= 9 else { return illuminant2Kelvin }
        func residual(_ mired: Double) -> Double {
            let t = 1e6 / mired
            guard let cm = interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: t),
                  let inv = cm.inverted() else { return 0 }
            let xyz = inv.apply(neutral)
            let c = chromaticity(xyz)
            return 1e6 / min(max(cct(x: c.x, y: c.y), 1500), 20000) - mired
        }
        var lo = 1e6 / 12000.0, hi = 1e6 / 2000.0      // mired range (83 ... 500)
        var rlo = residual(lo), rhi = residual(hi)
        if rlo * rhi > 0 { return abs(rlo) < abs(rhi) ? 1e6 / lo : 1e6 / hi }
        for _ in 0..<40 {
            let mid = 0.5 * (lo + hi), rm = residual(mid)
            if rm * rlo > 0 { lo = mid; rlo = rm } else { hi = mid; rhi = rm }
        }
        return 1e6 / (0.5 * (lo + hi))
    }

    /// sRGB (D65) linear -> Display P3 linear, used when a file carries no ColorMatrix.
    static var srgbToP3: Mat3 { xyzToP3 * ColorMath.srgbToXYZ }

    /// White-balanced camera RGB (neutral = (1,1,1)) -> linear Display P3.
    static func cameraToP3(neutral: [Double], cm1: [Double], cm2: [Double]) -> (matrix: Mat3, temperature: Double) {
        guard neutral.count >= 3, neutral.allSatisfy({ $0 > 1e-6 }) else {
            return (srgbToP3, illuminant2Kelvin)
        }
        let t = temperature(neutral: neutral, cm1: cm1, cm2: cm2)
        guard let cm = interpolatedColorMatrix(cm1: cm1, cm2: cm2, temperature: t), let inv = cm.inverted() else {
            return (srgbToP3, illuminant2Kelvin)
        }
        let diagN = Mat3(m: [neutral[0], 0, 0, 0, neutral[1], 0, 0, 0, neutral[2]])
        let xyzWhite = inv.apply(neutral)
        let toD50 = adaptation(from: xyzWhite, to: d50) * inv * diagN
        let toP3 = xyzToP3 * adaptation(from: d50, to: d65) * toD50
        return (toP3, t)
    }

    /// P3 luminance weights (Y row of P3 -> XYZ).
    static let p3Luma: [Double] = [0.2289746, 0.6917385, 0.0792869]
}
