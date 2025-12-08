//
//  CaptureDiagnostics.swift
//  Nova Bloom
//
//  Per-frame and per-burst capture records (Phase 0 characterization) written
//  as JSON next to the frames, plus helpers for reading DNG metadata.
//

import Foundation
import AVFoundation
import CoreVideo
import ImageIO

/// What the raw pixel buffer of an AVCapturePhoto looked like.
struct PixelBufferInfo: Codable {
    var available: Bool
    var fourCC: String?
    var cfaPattern: String?
    var bitDepth: Int?
    var width: Int?
    var height: Int?
    var bytesPerRow: Int?
    var cfaFile: String?
    /// Value range of the 16-bit words (subsampled), to tell 12/14-bit packing and headroom.
    var sampleMin: Int?
    var sampleMax: Int?
    var sampleMean: Double?

    static let unavailable = PixelBufferInfo(available: false)
}

struct CaptureFrameRecord: Codable {
    var index: Int
    var role: String
    var requestedISO: Double
    var requestedShutter: Double
    /// From the photo's EXIF.
    var actualISO: Double?
    var actualExposure: Double?
    /// Device state read when the frame callback ran.
    var deviceISO: Double?
    var deviceExposure: Double?
    var exposureMatchesRequest: Bool
    var lensPosition: Double?
    var rawPixelFormat: UInt32?
    var isProRAW: Bool
    /// Seconds on the host clock (same clock as CoreMotion timestamps).
    var photoTimestamp: Double
    var intervalFromPrevious: Double?
    var thermalState: String
    var dngFile: String?
    var pixelBuffer: PixelBufferInfo
    /// All keys of the DNG dictionary (black/white level, matrices, AsShotNeutral, NoiseProfile, ...).
    var dng: [String: JSONValue]?
    var exif: [String: JSONValue]?
    var errorDescription: String?
}

struct BurstManifest: Codable {
    var schemaVersion = 1
    var burstID: UUID
    var startedAt: Date
    var captureDurationSeconds: Double = 0
    var meanFrameInterval: Double?
    var tripod: Bool
    var deviceIdentifier: String
    var osVersion: String
    var appVersion: String
    var cameraPosition = "back-wide"
    var mode: String
    var activeFormat: ActiveFormatInfo?
    var focusLensPosition: Double?
    var whiteBalanceGains: [Double]?
    var plannedFrames: Int
    var failedFrames: Int = 0
    var mismatchedFrames: Int = 0
    var frames: [CaptureFrameRecord] = []
    var diagnostics: Bool = false
    /// How the exposure was chosen (auto night plan: metered values and the result).
    var exposureNote: String?
    /// Auto night plan inputs and result (metering source, preview stats, frame budget). Optional: added later.
    var nightPlan: NightPlanRecord?
    /// True when frames were captured as Apple ProRAW (no .cfa sidecars). Optional: added later.
    var proRAW: Bool?
    /// Number of short "protect highlights" frames appended at the end of the burst. Optional: added later.
    var shortFrames: Int?
}

struct ActiveFormatInfo: Codable {
    var width: Int
    var height: Int
    var minISO: Double
    var maxISO: Double
    var minExposure: Double
    var maxExposure: Double
    var availableRawFormats: [UInt32]
    var proRAWFormats: [UInt32]
    var maxPhotoDimensions: [String]
}

/// Minimal JSON value so arbitrary metadata dictionaries can be serialized.
enum JSONValue: Codable, Equatable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    static func from(_ any: Any) -> JSONValue? {
        switch any {
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        case let s as String: return .string(s)
        case let a as [Any]: return .array(a.compactMap { from($0) })
        case let d as [String: Any]:
            return .object(d.compactMapValues { from($0) })
        case let d as Data: return .string("<\(d.count) bytes>")
        default: return nil
        }
    }

    static func dictionary(_ dict: [String: Any]?) -> [String: JSONValue]? {
        guard let dict else { return nil }
        let out = dict.compactMapValues { from($0) }
        return out.isEmpty ? nil : out
    }
}

enum CaptureDiagnostics {
    static func fourCCString(_ code: UInt32) -> String {
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
                     UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }

    /// CFA pattern and bit depth for the Bayer pixel formats AVFoundation can deliver.
    static func bayerLayout(for format: OSType) -> (pattern: String, bits: Int)? {
        switch format {
        case kCVPixelFormatType_14Bayer_GRBG: return ("GRBG", 14)
        case kCVPixelFormatType_14Bayer_RGGB: return ("RGGB", 14)
        case kCVPixelFormatType_14Bayer_BGGR: return ("BGGR", 14)
        case kCVPixelFormatType_14Bayer_GBRG: return ("GBRG", 14)
        default: return nil
        }
    }

    static func thermalDescription(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Copies the Bayer plane out of the pixel buffer as tightly packed rows. Must be
    /// called inside the capture callback (the buffer is recycled afterwards).
    static func copyPixelBuffer(_ buffer: CVPixelBuffer) -> (data: Data, info: PixelBufferInfo)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let layout = bayerLayout(for: format)
        let rowBytes = width * 2
        var data = Data(count: rowBytes * height)
        data.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            for row in 0..<height {
                memcpy(dstBase + row * rowBytes, base + row * stride, rowBytes)
            }
        }
        var lo = Int.max, hi = 0, total = 0.0, n = 0.0
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            var i = 0
            while i < p.count {
                let v = Int(UInt16(littleEndian: p[i]))
                lo = min(lo, v); hi = max(hi, v); total += Double(v); n += 1
                i += 37
            }
        }
        let info = PixelBufferInfo(available: true,
                                   fourCC: fourCCString(format),
                                   cfaPattern: layout?.pattern,
                                   bitDepth: layout?.bits,
                                   width: width,
                                   height: height,
                                   bytesPerRow: stride,
                                   cfaFile: nil,
                                   sampleMin: n > 0 ? lo : nil,
                                   sampleMax: n > 0 ? hi : nil,
                                   sampleMean: n > 0 ? total / n : nil)
        // Only treat it as a CFA plane if the format is a known Bayer layout.
        return layout == nil ? (Data(), info) : (data, info)
    }

    /// Reads the DNG and EXIF dictionaries from DNG data.
    static func dngMetadata(from data: Data) -> (dng: [String: JSONValue]?, exif: [String: JSONValue]?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return (nil, nil)
        }
        let dng = props[kCGImagePropertyDNGDictionary as String] as? [String: Any]
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        return (JSONValue.dictionary(dng), JSONValue.dictionary(exif))
    }

    /// True when the delivered exposure matches the request (shutter within 3%, ISO within 3%).
    static func matches(requestedISO: Double, requestedShutter: Double,
                        actualISO: Double?, actualExposure: Double?) -> Bool {
        guard let actualISO, let actualExposure else { return false }
        let isoOK = abs(actualISO - requestedISO) <= max(1, requestedISO * 0.03)
        let shutterOK = abs(actualExposure - requestedShutter) <= requestedShutter * 0.03
        return isoOK && shutterOK
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
