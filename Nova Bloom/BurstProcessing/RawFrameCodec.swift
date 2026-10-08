//
//  RawFrameCodec.swift
//  Nova Bloom
//
//  Storage formats for one captured Bayer frame (the raw pixel-buffer plane the pipeline reads):
//
//    frame_NNN.cfa   legacy: the plane as tightly packed UInt16 LE words (~25.5 MB on iPhone 16 Pro).
//    frame_NNN.lsb   current: only the low bits the DNG dropped. Apple writes the frame's DNG as
//                    `buffer >> 2` (14-bit buffer, 12-bit DNG), so `plane = (dng << shift) | low`
//                    and the DNG (lossless JPEG, ~9.6 MB) plus the 2-bit residual (~3.2 MB) replace
//                    the 25.5 MB copy bit-exactly: 12.8 MB of raw per frame instead of 35.
//
//  .lsb layout: "NBL1", UInt32 LE width, UInt32 LE height, UInt32 LE shift (0, 1, 2 or 4), then
//  width*height*shift/8 bytes of residuals, pixel i at bit i*shift (LSB first) of the stream.
//  Capture only writes .lsb after proving the round trip is exact (`makeResidual`), else .cfa.
//

import Foundation

enum RawFrameCodecError: Error, LocalizedError {
    case missingFile(String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .missingFile(let s): return "Raw frame file missing: \(s)"
        case .invalid(let s): return "Invalid raw frame: \(s)"
        }
    }
}

enum RawFrameCodec {
    static let residualExtension = "lsb"
    static let legacyExtension = "cfa"
    private static let magic: [UInt8] = [0x4E, 0x42, 0x4C, 0x31]   // "NBL1"
    private static let headerSize = 16
    static let supportedShifts: Set<Int> = [0, 1, 2, 4]

    /// True when the sidecar's raw-plane file name denotes the DNG + residual format.
    static func isResidualFile(_ url: URL) -> Bool { url.pathExtension.lowercased() == residualExtension }

    /// Loads the full plane of a frame. `rawURL` is the file named by the sidecar (`.cfa` or `.lsb`),
    /// `dngURL` the frame's DNG (needed for `.lsb`).
    static func loadPlane(rawURL: URL, dngURL: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: rawURL.path) else { throw RawFrameCodecError.missingFile(rawURL.lastPathComponent) }
        if !isResidualFile(rawURL) {
            return try Data(contentsOf: rawURL, options: .mappedIfSafe)
        }
        guard FileManager.default.fileExists(atPath: dngURL.path) else { throw RawFrameCodecError.missingFile(dngURL.lastPathComponent) }
        let residual = try Data(contentsOf: rawURL, options: .mappedIfSafe)
        let dng = try Data(contentsOf: dngURL, options: .mappedIfSafe)
        return try combine(dng: dng, residual: residual)
    }

    /// True when every file `loadPlane` needs for this frame exists.
    static func isAvailable(rawURL: URL, dngURL: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rawURL.path) else { return false }
        return !isResidualFile(rawURL) || fm.fileExists(atPath: dngURL.path)
    }

    /// Rebuilds the plane from the DNG's decoded mosaic and the residual file contents.
    static func combine(dng: Data, residual: Data) throws -> Data {
        let (width, height, shift) = try parseHeader(residual)
        let mosaic = try DNGMosaicDecoder.decode(dng: dng)
        guard mosaic.width == width, mosaic.height == height else {
            throw RawFrameCodecError.invalid("DNG \(mosaic.width)x\(mosaic.height) vs residual \(width)x\(height)")
        }
        var plane = mosaic.pixels
        if shift == 0 { return plane }
        let count = width * height
        residual.withUnsafeBytes { (rbuf: UnsafeRawBufferPointer) in
            let r = rbuf.bindMemory(to: UInt8.self).baseAddress! + headerSize
            plane.withUnsafeMutableBytes { (pbuf: UnsafeMutableRawBufferPointer) in
                let p = pbuf.bindMemory(to: UInt16.self).baseAddress!
                let chunks = 64
                let per = ((count + chunks - 1) / chunks + 7) & ~7   // multiple of 8 pixels: whole bytes
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let lo = c * per, hi = min(count, lo + per)
                    if lo >= hi { return }
                    merge(p, r, lo, hi, shift)
                }
            }
        }
        return plane
    }

    private static func merge(_ p: UnsafeMutablePointer<UInt16>, _ r: UnsafePointer<UInt8>,
                              _ lo: Int, _ hi: Int, _ shift: Int) {
        let mask = UInt16((1 << shift) - 1)
        let perByte = 8 / shift
        let s = UInt16(shift)
        var i = lo
        while i < hi {
            var byte = UInt16(r[i * shift / 8])
            let n = min(perByte, hi - i)
            for k in 0..<n {
                p[i + k] = (p[i + k] << s) | (byte & mask)
                byte >>= s
            }
            i += perByte
        }
    }

    /// Splits `plane` (width x height UInt16 words) against `dng`: returns the `.lsb` file contents if
    /// `(dngPixel << shift) | residual == plane` holds for every pixel with `shift` in `supportedShifts`
    /// (shift derived from the buffer bit depth when known, else the smallest that fits), else nil.
    static func makeResidual(plane: Data, width: Int, height: Int, bitDepth: Int?, dng: Data) -> Data? {
        let count = width * height
        guard width > 0, height > 0, plane.count >= count * 2,
              let mosaic = try? DNGMosaicDecoder.decode(dng: dng),
              mosaic.width == width, mosaic.height == height else { return nil }
        var shift = bitDepth.map { $0 - mosaic.precision } ?? -1
        if shift < 0 || !supportedShifts.contains(shift) {
            // Unknown or unsupported depth: infer from the data.
            shift = supportedShifts.sorted().first { fits(plane: plane, dng: mosaic.pixels, count: count, shift: $0) } ?? -1
        }
        guard supportedShifts.contains(shift), fits(plane: plane, dng: mosaic.pixels, count: count, shift: shift) else { return nil }

        var out = Data(count: headerSize + (count * shift + 7) / 8)
        out.replaceSubrange(0..<4, with: magic)
        for (k, v) in [width, height, shift].enumerated() {
            let o = 4 + 4 * k
            for b in 0..<4 { out[o + b] = UInt8((v >> (8 * b)) & 0xFF) }
        }
        if shift > 0 {
            let mask = UInt16((1 << shift) - 1)
            let perByte = 8 / shift
            plane.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
                mosaic.pixels.withUnsafeBytes { (db: UnsafeRawBufferPointer) in
                    out.withUnsafeMutableBytes { (ob: UnsafeMutableRawBufferPointer) in
                        let p = pb.bindMemory(to: UInt16.self).baseAddress!
                        let d = db.bindMemory(to: UInt16.self).baseAddress!
                        let o = ob.bindMemory(to: UInt8.self).baseAddress! + headerSize
                        var i = 0
                        var byteIndex = 0
                        while i < count {
                            var byte: UInt16 = 0
                            for k in 0..<min(perByte, count - i) {
                                byte |= ((p[i + k] - (d[i + k] << UInt16(shift))) & mask) << UInt16(k * shift)
                            }
                            o[byteIndex] = UInt8(truncatingIfNeeded: byte)
                            byteIndex += 1
                            i += perByte
                        }
                    }
                }
            }
        }
        return out
    }

    /// True when `plane - (dng << shift)` is in `0 ..< 2^shift` for every pixel.
    private static func fits(plane: Data, dng: Data, count: Int, shift: Int) -> Bool {
        plane.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
            dng.withUnsafeBytes { (db: UnsafeRawBufferPointer) in
                let p = pb.bindMemory(to: UInt16.self).baseAddress!
                let d = db.bindMemory(to: UInt16.self).baseAddress!
                let limit = UInt32(1) << UInt32(shift)
                for i in 0..<count {
                    let base = UInt32(d[i]) << UInt32(shift)
                    let v = UInt32(p[i])
                    if v < base || v - base >= limit { return false }
                }
                return true
            }
        }
    }

    private static func parseHeader(_ residual: Data) throws -> (Int, Int, Int) {
        guard residual.count >= headerSize, Array(residual.prefix(4)) == magic else { throw RawFrameCodecError.invalid("bad .lsb header") }
        func u32(_ o: Int) -> Int { (0..<4).reduce(0) { $0 | Int(residual[residual.startIndex + o + $1]) << (8 * $1) } }
        let w = u32(4), h = u32(8), s = u32(12)
        guard w > 0, h > 0, w * h <= 1 << 28, supportedShifts.contains(s),
              residual.count >= headerSize + (w * h * s + 7) / 8 else { throw RawFrameCodecError.invalid("bad .lsb dimensions") }
        return (w, h, s)
    }
}
