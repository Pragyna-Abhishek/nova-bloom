//
//  GyroSeed.swift
//  Nova Bloom
//
//  Phase 4: rotation between two frames from CoreMotion attitude quaternions, turned into an
//  approximate pixel displacement. Used ONLY to centre/limit coarse search windows.
//

import Foundation
import simd

/// One entry of `<burst>/motion.json` (host clock timestamps, attitude = [x, y, z, w] quaternion).
struct GyroSample: Decodable {
    let timestamp: Double
    let attitude: [Double]
    let rotationRate: [Double]?
    let userAcceleration: [Double]?
}

struct GyroSeed {
    /// Rotation taking directions in the reference camera frame to the moving camera frame.
    var rotation: simd_double3x3
    /// Pixel homography (image coords of the image the seed was built for): reference p -> moving p'.
    var homography: simd_double3x3
    /// Displacement at the image centre, pixels (reference p <-> moving p + shift).
    var shift: SIMD2<Float>
    /// Largest displacement magnitude over the image corners (limits how far a window may need to move).
    var maxDisplacement: Float
    var width: Int
    var height: Int

    /// Pixel displacement predicted at (x, y).
    func displacement(x: Double, y: Double) -> SIMD2<Float> {
        let p = homography * SIMD3<Double>(x, y, 1)
        guard abs(p.z) > 1e-9 else { return shift }
        return SIMD2<Float>(Float(p.x / p.z - x), Float(p.y / p.z - y))
    }

    /// Camera axes expressed in device coordinates (columns): camera x (image right, native sensor
    /// orientation) = device -y, camera y (image down) = device -x, camera z (forward) = device -z.
    /// This is the iPhone rear camera in portrait. If the sign convention turns out to be wrong on a
    /// device the coarse search still tries a zero-centred window, so the result is unaffected.
    static let cameraFromDevice = simd_double3x3(columns: (SIMD3<Double>(0, -1, 0),
                                                           SIMD3<Double>(-1, 0, 0),
                                                           SIMD3<Double>(0, 0, -1)))

    /// Focal length in pixels from the 35mm-equivalent focal length. 35mm equivalence is defined on the
    /// image diagonal (43.27 mm), so this uses the diagonal of the given image size.
    static func focalLengthPx(equivalent35mm: Double, imageWidth: Int, imageHeight: Int) -> Double {
        let diag = (Double(imageWidth * imageWidth + imageHeight * imageHeight)).squareRoot()
        return equivalent35mm / 43.2666 * diag
    }

    static func decodeSamples(_ data: Data) -> [GyroSample] {
        (try? JSONDecoder().decode([GyroSample].self, from: data)) ?? []
    }

    /// Spherically interpolated attitude at `t`; nil if there are no samples within `tolerance` seconds.
    static func attitude(at t: Double, in samples: [GyroSample], tolerance: Double = 0.25) -> simd_quatd? {
        func quat(_ s: GyroSample) -> simd_quatd? {
            guard s.attitude.count >= 4 else { return nil }
            let q = simd_quatd(ix: s.attitude[0], iy: s.attitude[1], iz: s.attitude[2], r: s.attitude[3])
            return q.length > 0.5 ? q.normalized : nil
        }
        // Binary search for the first sample with timestamp >= t (assumes sorted; sort defensively if not).
        let sorted = samples.count < 2 || zip(samples, samples.dropFirst()).allSatisfy({ $0.timestamp <= $1.timestamp })
            ? samples : samples.sorted { $0.timestamp < $1.timestamp }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        if t <= first.timestamp { return t >= first.timestamp - tolerance ? quat(first) : nil }
        if t >= last.timestamp { return t <= last.timestamp + tolerance ? quat(last) : nil }
        var lo = 0, hi = sorted.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if sorted[mid].timestamp <= t { lo = mid } else { hi = mid }
        }
        guard let q0 = quat(sorted[lo]), let q1 = quat(sorted[hi]) else { return nil }
        let dt = sorted[hi].timestamp - sorted[lo].timestamp
        let f = dt > 0 ? (t - sorted[lo].timestamp) / dt : 0
        return simd_slerp(q0, q1, f)
    }

    /// Builds the seed from two device attitudes (device -> world quaternions).
    static func make(attitudeReference: simd_quatd, attitudeMoving: simd_quatd,
                     focalLengthPx f: Double, width: Int, height: Int,
                     cameraFromDevice C: simd_double3x3 = GyroSeed.cameraFromDevice) -> GyroSeed {
        let aRef = simd_double3x3(attitudeReference.normalized)
        let aMov = simd_double3x3(attitudeMoving.normalized)
        // Direction in reference camera frame -> world -> moving camera frame.
        let r = C.transpose * aMov.transpose * aRef * C
        let cx = Double(width) / 2, cy = Double(height) / 2
        let k = simd_double3x3(columns: (SIMD3<Double>(f, 0, 0), SIMD3<Double>(0, f, 0), SIMD3<Double>(cx, cy, 1)))
        let h = k * r * k.inverse
        var seed = GyroSeed(rotation: r, homography: h, shift: .zero, maxDisplacement: 0, width: width, height: height)
        seed.shift = seed.displacement(x: cx, y: cy)
        var m: Float = 0
        for (x, y) in [(0.0, 0.0), (Double(width), 0.0), (0.0, Double(height)), (Double(width), Double(height))] {
            m = max(m, simd_length(seed.displacement(x: x, y: y)))
        }
        seed.maxDisplacement = m
        return seed
    }

    /// Seed for a frame at `frameTime` relative to the reference at `referenceTime` (host clock).
    /// `width`/`height`/`focalLengthPx` describe the image the seed is for (half-resolution luma).
    static func make(samples: [GyroSample], referenceTime: Double, frameTime: Double,
                     focalLengthPx: Double, width: Int, height: Int) -> GyroSeed? {
        guard let qr = attitude(at: referenceTime, in: samples),
              let qm = attitude(at: frameTime, in: samples) else { return nil }
        return make(attitudeReference: qr, attitudeMoving: qm, focalLengthPx: focalLengthPx, width: width, height: height)
    }
}
