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
    ///
    /// This is the slow, general reference (full DNG decode into memory, scalar loops); capture uses
    /// `makeResidual`, which gives the same bytes.
    static func makeResidualReference(plane: Data, width: Int, height: Int, bitDepth: Int?, dng: Data) -> Data? {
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

    // MARK: - Fast path (capture)

    /// How much of the DNG is decoded to prove `(dng << shift) | residual == plane` when a frame is saved.
    enum Verification: Equatable {
        /// Every tile (the full decode, ~20 ms on a 10-core Mac in an optimised build).
        case full
        /// `tiles` of the DNG's tiles, starting at `phase % (tileCount / tiles)` and spaced evenly, so
        /// consecutive frames (phase = frame index) rotate through the whole image.
        case sampled(tiles: Int, phase: Int)
    }

    /// Capture policy. An optimised build verifies every tile. A Debug build (-Onone, about 70x slower
    /// on the entropy decoder: 3 s per frame on a 10-core Mac) samples 4 tiles per frame, rotating, so a
    /// 48-frame burst still covers every tile 6 times; the save then keeps up with a 1 s cadence.
    static func capturePolicy(frameIndex: Int) -> Verification {
        #if DEBUG
        return .sampled(tiles: 4, phase: frameIndex)
        #else
        return .full
        #endif
    }

    /// The tile indices a verification covers.
    static func tilesToVerify(_ verification: Verification, tileCount: Int) -> [Int] {
        switch verification {
        case .full:
            return Array(0..<tileCount)
        case .sampled(let tiles, let phase):
            let k = max(1, min(tiles, tileCount))
            let stride = max(1, tileCount / k)
            let first = ((phase % stride) + stride) % stride
            return (0..<k).map { (first + $0 * stride) % tileCount }
        }
    }

    /// Same result as `makeResidualReference` for 14-bit buffers carrying 12-bit DNGs (shift 2, bit depth
    /// known), but without materialising the decoded mosaic: the DNG's tiles are decoded one by one into
    /// small buffers and compared with the plane (4 pixels per 64-bit word), then the residual is packed
    /// from the plane alone (4 pixels per output byte). Other shifts, unknown bit depth or an undecodable
    /// DNG go through the reference. Returns nil when the DNG does not prove the plane.
    static func makeResidual(plane: Data, width: Int, height: Int, bitDepth: Int?, dng: Data,
                             verification: Verification = .full) -> Data? {
        let count = width * height
        guard width > 0, height > 0, plane.count >= count * 2 else { return nil }
        guard let bitDepth, let layout = try? DNGMosaicDecoder.layout(dng: dng),
              layout.width == width, layout.height == height else {
            return makeResidualReference(plane: plane, width: width, height: height, bitDepth: bitDepth, dng: dng)
        }
        let tiles = tilesToVerify(verification, tileCount: layout.tileCount)
        var precision: Int?
        var matches = false
        plane.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
            dng.withUnsafeBytes { (db: UnsafeRawBufferPointer) in
                let result = verifyTiles(plane: pb.bindMemory(to: UInt16.self).baseAddress!, dng: db.bindMemory(to: UInt8.self),
                                         layout: layout, tiles: tiles, bitDepth: bitDepth)
                precision = result.precision
                matches = result.matches
            }
        }
        guard matches, let precision else { return nil }
        let shift = bitDepth - precision
        guard shift == 2 else {
            return makeResidualReference(plane: plane, width: width, height: height, bitDepth: bitDepth, dng: dng)
        }
        return packResidual2(plane: plane, width: width, height: height)
    }

    /// Decodes `tiles` of the DNG and compares each against `plane >> (bitDepth - precision)`.
    private static func verifyTiles(plane: UnsafePointer<UInt16>, dng: UnsafeBufferPointer<UInt8>,
                                    layout: DNGTileLayout, tiles: [Int], bitDepth: Int) -> (matches: Bool, precision: Int?) {
        let lock = NSLock()
        var ok = true
        var precision: Int?
        func record(_ good: Bool, _ p: Int?) {
            lock.lock()
            if !good { ok = false }
            if let p { precision = p }
            lock.unlock()
        }
        DispatchQueue.concurrentPerform(iterations: tiles.count) { n in
            let t = tiles[n]
            let r = DNGMosaicDecoder.tileRect(layout, t)
            let buffer = UnsafeMutablePointer<UInt16>.allocate(capacity: layout.tileW * layout.tileH)
            defer { buffer.deallocate() }
            guard let p = try? DNGMosaicDecoder.decodeTile(src: dng, layout: layout, tile: t, into: buffer, stride: layout.tileW),
                  p <= bitDepth, bitDepth - p <= 4 else { record(false, nil); return }
            let shift = bitDepth - p
            for y in 0..<r.h {
                if !rowMatches(plane: plane + (r.y0 + y) * layout.width + r.x0, tile: buffer + y * layout.tileW,
                               count: r.w, shift: shift) {
                    record(false, p)
                    return
                }
            }
            record(true, p)
        }
        return (ok, precision)
    }

    /// True when `(plane[i] >> shift) == tile[i]` for `count` samples, four per 64-bit word.
    @inline(__always)
    private static func rowMatches(plane: UnsafePointer<UInt16>, tile: UnsafePointer<UInt16>, count: Int, shift: Int) -> Bool {
        let lane = UInt64((1 << (16 - shift)) - 1)
        let mask = lane | (lane &<< 16) | (lane &<< 32) | (lane &<< 48)
        let s = UInt64(shift)
        let pr = UnsafeRawPointer(plane), tr = UnsafeRawPointer(tile)
        let words = count / 4
        var w = 0
        while w < words {
            let pw = pr.loadUnaligned(fromByteOffset: w &* 8, as: UInt64.self)
            let tw = tr.loadUnaligned(fromByteOffset: w &* 8, as: UInt64.self)
            if ((pw &>> s) & mask) != tw { return false }
            w &+= 1
        }
        var i = words &* 4
        while i < count {
            if plane[i] &>> UInt16(shift) != tile[i] { return false }
            i &+= 1
        }
        return true
    }

    /// `.lsb` contents for shift 2: the two low bits of every pixel, four pixels per byte, LSB first.
    private static func packResidual2(plane: Data, width: Int, height: Int) -> Data {
        let count = width * height
        var out = Data(count: headerSize + (count * 2 + 7) / 8)
        out.replaceSubrange(0..<4, with: magic)
        for (k, v) in [width, height, 2].enumerated() {
            let o = 4 + 4 * k
            for b in 0..<4 { out[o + b] = UInt8((v >> (8 * b)) & 0xFF) }
        }
        let fullBytes = count / 4
        plane.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
            out.withUnsafeMutableBytes { (ob: UnsafeMutableRawBufferPointer) in
                let src = pb.baseAddress!
                let o = ob.bindMemory(to: UInt8.self).baseAddress! + headerSize
                let chunks = 32
                let per = (fullBytes + chunks - 1) / chunks
                DispatchQueue.concurrentPerform(iterations: chunks) { c in
                    let lo = c * per, hi = min(fullBytes, lo + per)
                    var b = lo
                    while b < hi {
                        let x = src.loadUnaligned(fromByteOffset: b &* 8, as: UInt64.self) & 0x0003_0003_0003_0003
                        o[b] = UInt8(truncatingIfNeeded: x | (x &>> 14) | (x &>> 28) | (x &>> 42))
                        b &+= 1
                    }
                }
                if count % 4 != 0 {   // tail pixels, scalar
                    let p = src.bindMemory(to: UInt16.self, capacity: count)
                    var byte: UInt8 = 0
                    for k in 0..<(count % 4) { byte |= UInt8(p[fullBytes * 4 + k] & 3) << UInt8(2 * k) }
                    o[fullBytes] = byte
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
