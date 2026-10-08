//
//  NoiseCalibration.swift
//  Nova Bloom
//
//  Lens-covered calibration. A grid of (ISO, shutter) dark frames yields, per ISO:
//  the black offset of each CFA channel, the read-noise variance (the `b` term of
//  var = a*signal + b), and a shared hot-pixel list. The `a` (shot-noise gain) term
//  comes from the DNG NoiseProfile when present.
//
//  Values are in stored sensor DN (the 16-bit words of the Bayer pixel buffer).
//

import Foundation

struct ChannelStats: Codable, Equatable {
    /// Channel order is the 2x2 position in the CFA: (0,0), (1,0), (0,1), (1,1).
    var mean: [Double]
    var variance: [Double]
}

struct DarkAnalysis {
    var stats: ChannelStats
    var hotPixels: [Int]
}

struct NoiseCalibrationEntry: Codable, Equatable {
    var iso: Double
    var shutter: Double
    var blackMean: [Double]
    var readNoiseVariance: [Double]
    /// From the DNG NoiseProfile of the same frames, when present: (S, O) per channel.
    var noiseProfile: [Double]?
}

struct NoiseCalibration: Codable, Equatable {
    var version = 1
    var createdAt = Date()
    var deviceIdentifier: String
    var width: Int
    var height: Int
    var cfaPattern: String?
    var entries: [NoiseCalibrationEntry]
    /// Linear pixel indices (y * width + x) that read high in dark frames.
    var hotPixels: [Int]

    static var storageURL: URL {
        FrameStore.documents.appendingPathComponent("calibration/noise.json")
    }

    static func load() -> NoiseCalibration? {
        guard let data = try? Data(contentsOf: storageURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(NoiseCalibration.self, from: data)
    }

    func save() {
        FrameStore.ensureDirectory(Self.storageURL.deletingLastPathComponent())
        CaptureDiagnostics.writeJSON(self, to: Self.storageURL)
    }

    /// Black offset per position at the nearest calibrated (ISO, shutter).
    func blackOffset(iso: Double, shutter: Double? = nil) -> [Double]? {
        nearest(iso: iso, shutter: shutter)?.blackMean
    }

    func readNoiseVariance(iso: Double, shutter: Double? = nil) -> [Double]? {
        nearest(iso: iso, shutter: shutter)?.readNoiseVariance
    }

    /// Nearest entry in log space; ISO dominates, shutter breaks ties between entries at the same
    /// ISO (the black pedestal moves by ~2 counts between 1/4 s and 1 s at ISO 3200).
    private func nearest(iso: Double, shutter: Double?) -> NoiseCalibrationEntry? {
        func distance(_ e: NoiseCalibrationEntry) -> Double {
            var d = abs(log(e.iso / iso))
            if let s = shutter, s > 0, e.shutter > 0 { d += 0.5 * abs(log(e.shutter / s)) }
            return d
        }
        return entries.min { distance($0) < distance($1) }
    }

    // MARK: - Analysis

    /// Per-channel mean/variance of a 16-bit little-endian tightly packed Bayer plane, plus hot pixels
    /// (above mean + `hotSigma` * sigma of their channel).
    /// `activeWidth` excludes the zero padding on the right of the buffer (4224 vs 4032 on the 16 Pro),
    /// which would otherwise drag the black mean down by ~100 counts. Hot-pixel indices stay in
    /// buffer coordinates.
    static func analyzeDark(cfa: Data, width: Int, height: Int, activeWidth: Int? = nil,
                            hotSigma: Double = 8) -> DarkAnalysis? {
        guard width >= 2, height >= 2, cfa.count >= width * height * 2 else { return nil }
        let columns = min(width, max(2, activeWidth ?? width))
        var sum = [Double](repeating: 0, count: 4)
        var sumSq = [Double](repeating: 0, count: 4)
        var count = [Double](repeating: 0, count: 4)
        cfa.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            for y in 0..<height {
                for x in 0..<columns {
                    let c = (y & 1) * 2 + (x & 1)
                    let v = Double(UInt16(littleEndian: p[y * width + x]))
                    sum[c] += v
                    sumSq[c] += v * v
                    count[c] += 1
                }
            }
        }
        let mean = (0..<4).map { sum[$0] / max(1, count[$0]) }
        let variance = (0..<4).map { max(0, sumSq[$0] / max(1, count[$0]) - mean[$0] * mean[$0]) }
        var hot: [Int] = []
        cfa.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            let threshold = (0..<4).map { mean[$0] + hotSigma * variance[$0].squareRoot() }
            for y in 0..<height {
                for x in 0..<columns {
                    let c = (y & 1) * 2 + (x & 1)
                    if Double(UInt16(littleEndian: p[y * width + x])) > threshold[c] {
                        hot.append(y * width + x)
                    }
                }
            }
        }
        return DarkAnalysis(stats: ChannelStats(mean: mean, variance: variance), hotPixels: hot)
    }

    /// Right edge of the DNG ActiveArea (top, left, bottom, right), if it lies inside the buffer.
    static func activeWidth(_ dng: [String: JSONValue]?, bufferWidth: Int) -> Int? {
        guard case .array(let area)? = dng?["ActiveArea"], area.count == 4,
              case .number(let right) = area[3], right > 0, Int(right) <= bufferWidth else { return nil }
        return Int(right)
    }

    /// Builds a calibration table from a finished calibration burst directory.
    static func build(fromBurstAt dir: URL) -> NoiseCalibration? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let manifest = try? decoder.decode(BurstManifest.self, from: data) else { return nil }

        struct Key: Hashable { var iso: Double; var shutterMicros: Int }
        var byISO: [Key: [NoiseCalibrationEntry]] = [:]
        var hotCounts: [Int: Int] = [:]
        var analyzed = 0
        var width = 0, height = 0
        var pattern: String?

        for frame in manifest.frames {
            guard let name = frame.pixelBuffer.cfaFile,
                  let w = frame.pixelBuffer.width, let h = frame.pixelBuffer.height,
                  let cfa = try? RawFrameCodec.loadPlane(rawURL: dir.appendingPathComponent(name),
                                                        dngURL: dir.appendingPathComponent(frame.dngFile ?? name)),
                  let result = analyzeDark(cfa: cfa, width: w, height: h,
                                           activeWidth: activeWidth(frame.dng, bufferWidth: w)) else { continue }
            width = w; height = h; pattern = frame.pixelBuffer.cfaPattern
            analyzed += 1
            let iso = frame.actualISO ?? frame.requestedISO
            var profile: [Double]?
            if let np = frame.dng?["NoiseProfile"], case .array(let values) = np {
                profile = values.compactMap { if case .number(let n) = $0 { return n } else { return nil } }
            }
            let shutter = frame.actualExposure ?? frame.requestedShutter
            byISO[Key(iso: iso, shutterMicros: Int((shutter * 1e6).rounded())), default: []].append(NoiseCalibrationEntry(
                iso: iso,
                shutter: shutter,
                blackMean: result.stats.mean,
                readNoiseVariance: result.stats.variance,
                noiseProfile: profile))
            for index in result.hotPixels { hotCounts[index, default: 0] += 1 }
        }
        guard analyzed > 0 else { return nil }

        // Average repeats at each (ISO, shutter): the black pedestal is not shutter independent
        // (it moves by ~2 counts between 1/4 s and 1 s at ISO 3200).
        let keys = byISO.keys.sorted { ($0.iso, $0.shutterMicros) < ($1.iso, $1.shutterMicros) }
        let entries: [NoiseCalibrationEntry] = keys.map { key in
            let group = byISO[key]!
            let iso = key.iso
            func avg(_ keyPath: KeyPath<NoiseCalibrationEntry, [Double]>) -> [Double] {
                (0..<4).map { c in group.map { $0[keyPath: keyPath][c] }.reduce(0, +) / Double(group.count) }
            }
            return NoiseCalibrationEntry(iso: iso,
                                         shutter: group.map { $0.shutter }.reduce(0, +) / Double(group.count),
                                         blackMean: avg(\.blackMean),
                                         readNoiseVariance: avg(\.readNoiseVariance),
                                         noiseProfile: group.first?.noiseProfile)
        }
        // Keep pixels flagged in at least half of the analyzed frames.
        let hot = hotCounts.filter { $0.value * 2 >= analyzed }.keys.sorted()
        return NoiseCalibration(deviceIdentifier: manifest.deviceIdentifier,
                                width: width, height: height, cfaPattern: pattern,
                                entries: entries, hotPixels: hot)
    }
}
