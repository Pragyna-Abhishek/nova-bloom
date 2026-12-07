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
    /// Seconds the frame's save took (DNG + residual + sidecar + Core Data) and how the .lsb was proven:
    /// "full", "sampled4" (Debug build) or "cfa-fallback". Optional: added later.
    var saveSeconds: Double?
    var rawCheck: String?
    /// Seconds spent applying the requested exposure before this frame, how many times it was applied, and
    /// whether the device reported it when the frame was taken (`ExposureSettle`). `recapture` is true for
    /// a frame taken again after a wrong-exposure frame was discarded. Optional: added later.
    var settleSeconds: Double?
    var settleAttempts: Int?
    var settleVerified: Bool?
    var recapture: Bool?
}

/// Lifecycle of a burst folder, written to `manifest.json` (`BurstManifest.status`).
/// The manifest exists from the start of the burst: `capturing` while frames are still being taken and
/// saved, `complete` once every planned (or early-ended) frame is saved, `cancelled` after a user stop,
/// `interrupted` for a burst whose app died mid-capture (set on the next launch).
enum BurstStatus: String, Codable, CaseIterable {
    case capturing, complete, cancelled, interrupted
}

/// Why a burst ended before its plan (`BurstManifest.endReason`).
enum BurstEndReason {
    static let user = "user"
    static let motion = "motion"
    static let thermal = "thermal"
    static let stalled = "stalled"
    static let storage = "storage"
    /// Frame saves stopped making progress (a save hung); the burst was finalized with what was saved.
    static let saveStalled = "save-stalled"
}

/// Per-burst bookkeeping of the background frame saves: the group the finalizer waits on, how many saves
/// are queued or running, and when one last made progress. One instance per burst, so a save that hangs
/// (or finishes very late) can never hold up, or write into, a later burst.
final class SaveTracker: @unchecked Sendable {
    let group = DispatchGroup()
    private let lock = NSLock()
    private var _pending = 0
    private var _lastProgress = ProcessInfo.processInfo.systemUptime

    var pending: Int { lock.lock(); defer { lock.unlock() }; return _pending }

    /// A save was queued. Call exactly once per `end()`.
    func begin() {
        group.enter()
        lock.lock()
        if _pending == 0 { _lastProgress = ProcessInfo.processInfo.systemUptime }
        _pending += 1
        lock.unlock()
    }

    /// A save finished (successfully or not). Always call, on every path.
    func end() {
        lock.lock()
        _pending -= 1
        _lastProgress = ProcessInfo.processInfo.systemUptime
        lock.unlock()
        group.leave()
    }

    func secondsSinceProgress(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.lock(); defer { lock.unlock() }
        return now - _lastProgress
    }
}

/// When to stop waiting for frame saves: they are I/O and CPU work that normally finishes in seconds, so
/// when none has finished for `stallLimit` seconds while some are outstanding, one is hung.
enum SaveWatchdog {
    static let stallLimit: TimeInterval = 120
    static let checkInterval: TimeInterval = 5

    static func isStalled(pending: Int, secondsSinceProgress: Double, limit: Double = stallLimit) -> Bool {
        pending > 0 && secondsSinceProgress >= limit
    }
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
    /// Whether autofocus had settled when focus was locked (false: the lens was still hunting), and how the
    /// locked position was chosen (FocusLockChoice.source). Optional: added later.
    var focusConverged: Bool?
    var focusSource: String?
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
    /// `BurstStatus` raw value. Optional: absent in bursts written before the incremental manifest
    /// (treat those as complete). A String so unknown future values still decode.
    var status: String?
    /// Why the burst ended before its plan (`BurstEndReason`); nil for a full run.
    var endReason: String?
    /// Last time the manifest was rewritten (after each saved frame).
    var updatedAt: Date?
    /// Frames the plan wanted before the free-space check shortened it, and the free bytes then.
    var shortenedFromFrames: Int?
    var freeBytesAtStart: Int64?
    /// Frames whose files could not be fully written (disk full, I/O error).
    var saveFailures: Int?
    /// Seconds the capture paused to let a `serious` thermal state cool down (ThermalPolicy), and the
    /// thermal state read when the burst was ended for heat. Optional: added later.
    var thermalPausedSeconds: Double?
    var endThermalState: String?
    /// Frames delivered with the wrong exposure (> 10% off) that were discarded and captured again.
    /// Optional: added later.
    var discardedFrames: [DiscardedFrameRecord]?
    /// Every format of every back camera (diagnostics bursts only). Optional: added later.
    var formatSurvey: [FormatSurveyEntry]?

    var burstStatus: BurstStatus? { status.flatMap(BurstStatus.init(rawValue:)) }
}

/// One `AVCaptureDevice.Format` of a back camera: what exposure the hardware allows. Recorded in the
/// manifest of diagnostics bursts (`BurstManifest.formatSurvey`) to settle whether any format allows
/// frames longer than the active format's `maxExposure`.
struct FormatSurveyEntry: Codable, Equatable {
    var camera: String
    var width: Int
    var height: Int
    var minExposure: Double
    var maxExposure: Double
    var minISO: Double
    var maxISO: Double
    var maxPhotoDimensions: [String]
    var fieldOfView: Double
    var binned: Bool
    var active: Bool
    /// Highest `maxExposure` over a list of entries (nil for an empty list).
    static func longestExposure(_ entries: [FormatSurveyEntry]) -> Double? { entries.map(\.maxExposure).max() }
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
        var data: Data
        if stride == rowBytes {
            data = Data(bytes: base, count: rowBytes * height)   // one copy, no zero-fill pass
        } else {
            data = Data(count: rowBytes * height)
            data.withUnsafeMutableBytes { dst in
                guard let dstBase = dst.baseAddress else { return }
                for row in 0..<height {
                    memcpy(dstBase + row * rowBytes, base + row * stride, rowBytes)
                }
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

    /// Atomic (temp file + rename) JSON write; returns false when encoding or writing failed (disk full).
    @discardableResult
    static func writeJSON<T: Encodable>(_ value: T, to url: URL) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
