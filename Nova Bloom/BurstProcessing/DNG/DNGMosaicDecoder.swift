//
//  DNGMosaicDecoder.swift
//  Nova Bloom
//
//  Pure-Swift decoder for the raw mosaic of a DNG whose pixel data is lossless JPEG (TIFF
//  Compression 7, ITU T.81 SOF3, the codec Apple uses for iPhone Bayer RAW DNGs) or uncompressed
//  16-bit. Output is the full coded image (including padding columns) as row-major UInt16 words,
//  `rowBytes = width * 2`. Tiles (or strips) are independent and are decoded in parallel.
//
//  Used by `RawFrameCodec`: a frame is stored as the DNG plus the few low bits the DNG dropped
//  (Apple writes the DNG as buffer >> 2), instead of the DNG plus a second uncompressed copy.
//

import Foundation

enum DNGMosaicError: Error, LocalizedError {
    case unsupported(String)
    case corrupt(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let s): return "Unsupported DNG raw data: \(s)"
        case .corrupt(let s): return "Corrupt DNG raw data: \(s)"
        }
    }
}

struct DNGMosaic {
    var width: Int
    var height: Int
    /// Bits per sample the DNG stores (SOF precision, e.g. 12 for iPhone 16 Pro).
    var precision: Int
    /// `width * height` UInt16 words, native (little) endian.
    var pixels: Data
}

/// Tile (or strip) geometry of a DNG's raw IFD.
struct DNGTileLayout {
    var width: Int
    var height: Int
    var tileW: Int
    var tileH: Int
    var across: Int
    var down: Int
    var offsets: [Int]
    var counts: [Int]
    var compression: Int
    var bitsPerSample: Int
    var littleEndian: Bool
    var tileCount: Int { offsets.count }
}

enum DNGMosaicDecoder {
    /// Parses the raw IFD's size and tile table (no pixel data is touched).
    static func layout(dng: Data) throws -> DNGTileLayout {
        let file = try TIFFReader.read(data: dng)
        guard let ifd = file.rawIFD else { throw DNGMosaicError.unsupported("no raw IFD") }
        func value(_ tag: UInt16) -> Int? { ifd[tag]?.doubles.first.map { Int($0) } }
        func values(_ tag: UInt16) -> [Int] { ifd[tag]?.doubles.map { Int($0) } ?? [] }

        guard let width = value(TIFFTag.imageWidth), let height = value(TIFFTag.imageLength),
              width > 0, height > 0, width * height <= 1 << 28 else { throw DNGMosaicError.corrupt("image size") }
        let compression = value(TIFFTag.compression) ?? 1
        guard (value(TIFFTag.samplesPerPixel) ?? 1) == 1 else { throw DNGMosaicError.unsupported("samples per pixel") }

        var tileW = width, tileH = height
        var offsets: [Int], counts: [Int]
        if let tw = value(322), let th = value(323) {
            tileW = tw; tileH = th
            offsets = values(324); counts = values(325)
        } else {
            tileH = value(TIFFTag.rowsPerStrip) ?? height
            offsets = values(TIFFTag.stripOffsets); counts = values(TIFFTag.stripByteCounts)
        }
        guard tileW > 0, tileH > 0 else { throw DNGMosaicError.corrupt("tile size") }
        let across = (width + tileW - 1) / tileW, down = (height + tileH - 1) / tileH
        guard offsets.count == across * down, counts.count == offsets.count else { throw DNGMosaicError.corrupt("tile table") }
        for (o, c) in zip(offsets, counts) where o < 0 || c < 0 || o + c > dng.count { throw DNGMosaicError.corrupt("tile range") }
        return DNGTileLayout(width: width, height: height, tileW: tileW, tileH: tileH, across: across, down: down,
                             offsets: offsets, counts: counts, compression: compression,
                             bitsPerSample: value(TIFFTag.bitsPerSample) ?? 16, littleEndian: file.byteOrder == .little)
    }

    /// Position and visible size of tile `t` inside the image.
    static func tileRect(_ layout: DNGTileLayout, _ t: Int) -> (x0: Int, y0: Int, w: Int, h: Int) {
        let x0 = (t % layout.across) * layout.tileW, y0 = (t / layout.across) * layout.tileH
        return (x0, y0, min(layout.tileW, layout.width - x0), min(layout.tileH, layout.height - y0))
    }

    /// Decodes tile `t` into `out` (row stride `stride` words, visible part only). Returns the sample precision.
    static func decodeTile(src: UnsafeBufferPointer<UInt8>, layout: DNGTileLayout, tile t: Int,
                           into out: UnsafeMutablePointer<UInt16>, stride: Int) throws -> Int {
        let r = tileRect(layout, t)
        let tileData = UnsafeBufferPointer(rebasing: src[layout.offsets[t]..<(layout.offsets[t] + layout.counts[t])])
        switch layout.compression {
        case 7:
            return try LosslessJPEG.decode(tileData, tileWidth: layout.tileW, tileHeight: layout.tileH,
                                           into: out, stride: stride, visibleWidth: r.w, visibleHeight: r.h)
        case 1:
            guard layout.bitsPerSample == 16, layout.counts[t] >= layout.tileW * layout.tileH * 2 else {
                throw DNGMosaicError.unsupported("uncompressed \(layout.bitsPerSample)-bit")
            }
            for y in 0..<r.h {
                let row = tileData.baseAddress! + y * layout.tileW * 2
                for x in 0..<r.w {
                    let v = UInt16(row[2 * x]) | (UInt16(row[2 * x + 1]) << 8)
                    out[y * stride + x] = layout.littleEndian ? v : v.byteSwapped
                }
            }
            return 16
        default:
            throw DNGMosaicError.unsupported("compression \(layout.compression)")
        }
    }

    /// Decodes the raw IFD of `dng`. Throws for anything that is not a single-plane
    /// lossless-JPEG or uncompressed 16-bit mosaic.
    static func decode(dng: Data) throws -> DNGMosaic {
        let layout = try layout(dng: dng)
        let width = layout.width, height = layout.height
        var pixels = Data(count: width * height * 2)
        let failure = FailureBox()
        var precision = layout.bitsPerSample
        let precisionBox = FailureBox()   // reused as a lock-protected first-error / precision holder

        dng.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            pixels.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                let out = dst.bindMemory(to: UInt16.self).baseAddress!
                let input = src.bindMemory(to: UInt8.self)
                DispatchQueue.concurrentPerform(iterations: layout.tileCount) { t in
                    if failure.hasError { return }
                    let r = tileRect(layout, t)
                    do {
                        let p = try decodeTile(src: input, layout: layout, tile: t,
                                               into: out + r.y0 * width + r.x0, stride: width)
                        precisionBox.setPrecision(p)
                    } catch {
                        failure.set(error)
                    }
                }
            }
        }
        if let error = failure.error { throw error }
        if let p = precisionBox.precision { precision = p }
        return DNGMosaic(width: width, height: height, precision: precision, pixels: pixels)
    }
}

/// Thread-safe first-error / precision holder for `concurrentPerform`.
private final class FailureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _error: Error?
    private var _precision: Int?
    var hasError: Bool { lock.lock(); defer { lock.unlock() }; return _error != nil }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return _error }
    var precision: Int? { lock.lock(); defer { lock.unlock() }; return _precision }
    func set(_ e: Error) { lock.lock(); if _error == nil { _error = e }; lock.unlock() }
    func setPrecision(_ p: Int) { lock.lock(); _precision = p; lock.unlock() }
}

/// Lossless JPEG (ITU T.81 Annex H, SOF3) decoder for one DNG tile.
enum LosslessJPEG {
    private struct Table {
        var maxLen: Int
        /// Indexed by the next `maxLen` bits: (code length << 8) | symbol, 0 = invalid.
        var lookup: [UInt16]
    }

    /// Decodes into `out` (row stride `stride` words), writing only the visible part of the tile.
    /// The tile's coded size is `tileWidth x tileHeight` samples. Returns the sample precision.
    static func decode(_ data: UnsafeBufferPointer<UInt8>, tileWidth: Int, tileHeight: Int,
                       into out: UnsafeMutablePointer<UInt16>, stride: Int,
                       visibleWidth: Int, visibleHeight: Int) throws -> Int {
        let n = data.count
        guard n > 4, data[0] == 0xFF, data[1] == 0xD8 else { throw DNGMosaicError.corrupt("missing SOI") }
        var pos = 2
        var precision = 0, frameH = 0, frameW = 0, comps = 0
        var tables: [Int: Table] = [:]
        var compTable: [Int] = []
        var predictor = 1, pointTransform = 0
        var haveFrame = false

        func u16(_ i: Int) -> Int { Int(data[i]) << 8 | Int(data[i + 1]) }

        scan: while pos + 4 <= n {
            guard data[pos] == 0xFF else { pos += 1; continue }
            let marker = data[pos + 1]
            if marker == 0xFF || marker == 0x00 { pos += 1; continue }
            if marker == 0xD8 { pos += 2; continue }
            let len = u16(pos + 2)
            let seg = pos + 4, end = pos + 2 + len
            guard len >= 2, end <= n else { throw DNGMosaicError.corrupt("segment length") }
            switch marker {
            case 0xC3:
                guard len >= 8 else { throw DNGMosaicError.corrupt("SOF3") }
                precision = Int(data[seg]); frameH = u16(seg + 1); frameW = u16(seg + 3); comps = Int(data[seg + 5])
                guard (2...16).contains(precision), comps >= 1, comps <= 4, len >= 8 + 3 * comps
                else { throw DNGMosaicError.unsupported("SOF3 parameters") }
                haveFrame = true
            case 0xC0, 0xC1, 0xC2, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
                throw DNGMosaicError.unsupported("not lossless JPEG (SOF \(String(marker, radix: 16)))")
            case 0xC4:
                var p = seg
                while p + 17 <= end {
                    let tc = Int(data[p]), id = tc & 15
                    var counts = [Int](repeating: 0, count: 16)
                    var total = 0
                    for i in 0..<16 { counts[i] = Int(data[p + 1 + i]); total += counts[i] }
                    guard p + 17 + total <= end else { throw DNGMosaicError.corrupt("DHT") }
                    var maxLen = 0
                    for i in 0..<16 where counts[i] > 0 { maxLen = i + 1 }
                    guard maxLen > 0 else { throw DNGMosaicError.corrupt("empty DHT") }
                    var lookup = [UInt16](repeating: 0, count: 1 << maxLen)
                    var code = 0, k = 0
                    for len in 1...maxLen {
                        for _ in 0..<counts[len - 1] {
                            let sym = data[p + 17 + k]; k += 1
                            let shift = maxLen - len
                            let first = code << shift
                            guard first + (1 << shift) <= lookup.count else { throw DNGMosaicError.corrupt("DHT overflow") }
                            let entry = UInt16(len << 8) | UInt16(sym)
                            for i in first..<(first + (1 << shift)) { lookup[i] = entry }
                            code += 1
                        }
                        code <<= 1
                    }
                    tables[id] = Table(maxLen: maxLen, lookup: lookup)
                    p += 17 + total
                }
            case 0xDA:
                let ns = Int(data[seg])
                guard haveFrame, ns == comps, len >= 6 + 2 * ns else { throw DNGMosaicError.unsupported("scan layout") }
                compTable = (0..<ns).map { Int(data[seg + 2 + 2 * $0]) >> 4 }
                predictor = Int(data[seg + 1 + 2 * ns])
                pointTransform = Int(data[seg + 3 + 2 * ns]) & 15
                pos = end
                break scan
            default:
                break
            }
            pos = end
        }
        guard haveFrame, !compTable.isEmpty, (1...7).contains(predictor) else { throw DNGMosaicError.corrupt("missing frame/scan") }
        guard frameW * comps == tileWidth, frameH == tileHeight else {
            throw DNGMosaicError.unsupported("tile \(frameW * comps)x\(frameH) vs \(tileWidth)x\(tileHeight)")
        }
        let ts = try compTable.map { id -> Table in
            guard let t = tables[id] else { throw DNGMosaicError.corrupt("missing Huffman table") }
            return t
        }

        // Bit reader over the entropy-coded segment (FF00 -> FF; any other marker ends the data).
        var acc: UInt64 = 0
        var have = 0
        var p = pos
        @inline(__always) func fill() {
            while have <= 56 {
                var byte: UInt8 = 0
                if p < n {
                    byte = data[p]
                    if byte == 0xFF {
                        if p + 1 < n, data[p + 1] == 0 { p += 2 } else { byte = 0 }   // marker: feed zeros
                    } else {
                        p += 1
                    }
                }
                acc |= UInt64(byte) << UInt64(56 - have)
                have += 8
            }
        }

        let rowSamples = tileWidth
        let initial = Int32(1 << (precision - pointTransform - 1))
        let mask: Int32 = 0xFFFF
        // Two rows of reconstructed samples (previous and current) for prediction.
        var prev = [Int32](repeating: 0, count: rowSamples)
        var cur = [Int32](repeating: 0, count: rowSamples)

        for y in 0..<tileHeight {
            for x in 0..<frameW {
                for c in 0..<comps {
                    let table = ts[c]
                    fill()
                    let peek = Int(acc >> UInt64(64 - table.maxLen))
                    let entry = table.lookup[peek]
                    let codeLen = Int(entry >> 8)
                    guard codeLen > 0 else { throw DNGMosaicError.corrupt("bad Huffman code") }
                    acc <<= UInt64(codeLen); have -= codeLen
                    let category = Int(entry & 0xFF)
                    var diff: Int32 = 0
                    if category == 16 {
                        diff = 32768
                    } else if category > 0 {
                        let raw = Int32(acc >> UInt64(64 - category))
                        acc <<= UInt64(category); have -= category
                        diff = raw < (1 << Int32(category - 1)) ? raw - (1 << Int32(category)) + 1 : raw
                    }
                    let i = x * comps + c
                    let px: Int32
                    if y == 0 {
                        px = x == 0 ? initial : cur[i - comps]
                    } else if x == 0 {
                        px = prev[i]
                    } else {
                        let ra = cur[i - comps], rb = prev[i], rc = prev[i - comps]
                        switch predictor {
                        case 1: px = ra
                        case 2: px = rb
                        case 3: px = rc
                        case 4: px = ra + rb - rc
                        case 5: px = ra + ((rb - rc) >> 1)
                        case 6: px = rb + ((ra - rc) >> 1)
                        default: px = (ra + rb) >> 1
                        }
                    }
                    cur[i] = (px + diff) & mask
                }
            }
            if y < visibleHeight {
                let dst = out + y * stride
                for x in 0..<visibleWidth { dst[x] = UInt16(truncatingIfNeeded: cur[x] << Int32(pointTransform)) }
            }
            swap(&prev, &cur)
        }
        return precision
    }
}
