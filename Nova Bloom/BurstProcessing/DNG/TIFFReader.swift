//
//  TIFFReader.swift
//  Nova Bloom
//
//  Minimal TIFF/DNG tag reader (Phase 7). Reads IFD0, the IFD chain, SubIFDs and the EXIF/GPS
//  IFDs of a classic TIFF (either byte order) and returns raw tag entries (tag, type, count,
//  value bytes in the file's byte order) so they can be copied verbatim into a new DNG.
//  Pixel data is not decoded.
//

import Foundation

enum TIFFByteOrder: Equatable {
    case little, big
}

/// TIFF field types (TIFF 6.0 + DNG/BigTIFF additions that may appear in classic TIFF).
enum TIFFType: UInt16 {
    case byte = 1, ascii = 2, short = 3, long = 4, rational = 5
    case sbyte = 6, undefined = 7, sshort = 8, slong = 9, srational = 10
    case float = 11, double = 12, ifd = 13

    /// Size in bytes of one element.
    var elementSize: Int {
        switch self {
        case .byte, .ascii, .sbyte, .undefined: return 1
        case .short, .sshort: return 2
        case .long, .slong, .float, .ifd: return 4
        case .rational, .srational, .double: return 8
        }
    }

    /// Size of the unit that is byte-swapped when the byte order changes (rationals swap per
    /// 32-bit half).
    var swapUnit: Int {
        switch self {
        case .rational, .srational: return 4
        default: return elementSize
        }
    }
}

struct TIFFEntry {
    var tag: UInt16
    var type: UInt16
    var count: UInt32
    /// Value bytes (`count * elementSize`), in `byteOrder`.
    var data: Data
    var byteOrder: TIFFByteOrder

    var tiffType: TIFFType? { TIFFType(rawValue: type) }

    /// Value bytes converted to `order` (byte-swapped per element when needed). UNDEFINED/BYTE/ASCII
    /// are never swapped, so e.g. DNG opcode lists (always big-endian internally) stay verbatim.
    func data(in order: TIFFByteOrder) -> Data {
        guard order != byteOrder, let t = tiffType, t.swapUnit > 1 else { return data }
        var out = Data(data)
        let unit = t.swapUnit
        out.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            var i = 0
            while i + unit <= p.count {
                var a = i, b = i + unit - 1
                while a < b { p.swapAt(a, b); a += 1; b -= 1 }
                i += unit
            }
        }
        return out
    }

    /// Numeric values as Double (rationals divided; 0/0 -> 0). Empty for ASCII/UNDEFINED.
    var doubles: [Double] {
        guard let t = tiffType else { return [] }
        let n = Int(count)
        var out: [Double] = []
        out.reserveCapacity(n)
        let le = byteOrder == .little
        func u16(_ o: Int) -> UInt16 {
            let v = UInt16(data[data.startIndex + o]) | (UInt16(data[data.startIndex + o + 1]) << 8)
            return le ? v : v.byteSwapped
        }
        func u32(_ o: Int) -> UInt32 {
            var v: UInt32 = 0
            for k in 0..<4 { v |= UInt32(data[data.startIndex + o + k]) << (8 * UInt32(k)) }
            return le ? v : v.byteSwapped
        }
        func u64(_ o: Int) -> UInt64 {
            var v: UInt64 = 0
            for k in 0..<8 { v |= UInt64(data[data.startIndex + o + k]) << (8 * UInt64(k)) }
            return le ? v : v.byteSwapped
        }
        guard data.count >= n * t.elementSize else { return [] }
        for i in 0..<n {
            switch t {
            case .byte: out.append(Double(data[data.startIndex + i]))
            case .sbyte: out.append(Double(Int8(bitPattern: data[data.startIndex + i])))
            case .short: out.append(Double(u16(i * 2)))
            case .sshort: out.append(Double(Int16(bitPattern: u16(i * 2))))
            case .long, .ifd: out.append(Double(u32(i * 4)))
            case .slong: out.append(Double(Int32(bitPattern: u32(i * 4))))
            case .rational:
                let num = Double(u32(i * 8)), den = Double(u32(i * 8 + 4))
                out.append(den == 0 ? 0 : num / den)
            case .srational:
                let num = Double(Int32(bitPattern: u32(i * 8))), den = Double(Int32(bitPattern: u32(i * 8 + 4)))
                out.append(den == 0 ? 0 : num / den)
            case .float: out.append(Double(Float(bitPattern: u32(i * 4))))
            case .double: out.append(Double(bitPattern: u64(i * 8)))
            case .ascii, .undefined: return []
            }
        }
        return out
    }

    /// ASCII value without the trailing NUL(s).
    var string: String? {
        guard type == TIFFType.ascii.rawValue else { return nil }
        let bytes = data.prefix { $0 != 0 }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct TIFFIFD {
    /// Where this IFD came from: "IFD0", "IFD1", "SubIFD0", "EXIF", "GPS", ...
    var name: String
    var offset: Int
    var entries: [TIFFEntry]

    subscript(tag: UInt16) -> TIFFEntry? { entries.first { $0.tag == tag } }
}

struct TIFFFile {
    var byteOrder: TIFFByteOrder
    /// Main IFD chain (IFD0, IFD1, ...).
    var ifds: [TIFFIFD]
    /// SubIFDs of every chain IFD, in order.
    var subIFDs: [TIFFIFD]
    var exif: TIFFIFD?
    var gps: TIFFIFD?

    var ifd0: TIFFIFD? { ifds.first }

    /// The IFD holding the full-resolution raw image (NewSubfileType 0 and a CFA/LinearRaw
    /// photometric), searching IFD0 and the SubIFDs.
    var rawIFD: TIFFIFD? {
        (ifds + subIFDs).first { ifd in
            let sub = ifd[TIFFTag.newSubfileType]?.doubles.first ?? 0
            let photo = ifd[TIFFTag.photometricInterpretation]?.doubles.first ?? 0
            return sub == 0 && (photo == 32803 || photo == 34892)
        }
    }

    /// Looks a tag up in IFD0, then the raw IFD, then EXIF.
    func entry(_ tag: UInt16) -> TIFFEntry? {
        ifd0?[tag] ?? rawIFD?[tag] ?? exif?[tag]
    }
}

enum TIFFTag {
    static let newSubfileType: UInt16 = 254
    static let imageWidth: UInt16 = 256
    static let imageLength: UInt16 = 257
    static let bitsPerSample: UInt16 = 258
    static let compression: UInt16 = 259
    static let photometricInterpretation: UInt16 = 262
    static let imageDescription: UInt16 = 270
    static let make: UInt16 = 271
    static let model: UInt16 = 272
    static let stripOffsets: UInt16 = 273
    static let orientation: UInt16 = 274
    static let samplesPerPixel: UInt16 = 277
    static let rowsPerStrip: UInt16 = 278
    static let stripByteCounts: UInt16 = 279
    static let xResolution: UInt16 = 282
    static let yResolution: UInt16 = 283
    static let planarConfiguration: UInt16 = 284
    static let resolutionUnit: UInt16 = 296
    static let software: UInt16 = 305
    static let dateTime: UInt16 = 306
    static let subIFDs: UInt16 = 330
    static let cfaRepeatPatternDim: UInt16 = 33421
    static let cfaPattern: UInt16 = 33422
    static let exifIFD: UInt16 = 34665
    static let gpsIFD: UInt16 = 34853

    // DNG
    static let dngVersion: UInt16 = 50706
    static let dngBackwardVersion: UInt16 = 50707
    static let uniqueCameraModel: UInt16 = 50708
    static let cfaPlaneColor: UInt16 = 50710
    static let cfaLayout: UInt16 = 50711
    static let blackLevelRepeatDim: UInt16 = 50713
    static let blackLevel: UInt16 = 50714
    static let whiteLevel: UInt16 = 50717
    static let defaultScale: UInt16 = 50718
    static let defaultCropOrigin: UInt16 = 50719
    static let defaultCropSize: UInt16 = 50720
    static let colorMatrix1: UInt16 = 50721
    static let colorMatrix2: UInt16 = 50722
    static let cameraCalibration1: UInt16 = 50723
    static let cameraCalibration2: UInt16 = 50724
    static let analogBalance: UInt16 = 50727
    static let asShotNeutral: UInt16 = 50728
    static let asShotWhiteXY: UInt16 = 50729
    static let baselineExposure: UInt16 = 50730
    static let baselineNoise: UInt16 = 50731
    static let baselineSharpness: UInt16 = 50732
    static let linearResponseLimit: UInt16 = 50734
    static let lensInfo: UInt16 = 50736
    static let calibrationIlluminant1: UInt16 = 50778
    static let calibrationIlluminant2: UInt16 = 50779
    static let activeArea: UInt16 = 50829
    static let cameraCalibrationSignature: UInt16 = 50931
    static let profileCalibrationSignature: UInt16 = 50932
    static let asShotProfileName: UInt16 = 50934
    static let noiseReductionApplied: UInt16 = 50935
    static let profileName: UInt16 = 50936
    static let profileHueSatMapDims: UInt16 = 50937
    static let profileHueSatMapData1: UInt16 = 50938
    static let profileHueSatMapData2: UInt16 = 50939
    static let profileToneCurve: UInt16 = 50940
    static let profileEmbedPolicy: UInt16 = 50941
    static let profileCopyright: UInt16 = 50942
    static let forwardMatrix1: UInt16 = 50964
    static let forwardMatrix2: UInt16 = 50965
    static let profileLookTableDims: UInt16 = 50981
    static let profileLookTableData: UInt16 = 50982
    static let opcodeList1: UInt16 = 51008
    static let opcodeList2: UInt16 = 51009
    static let opcodeList3: UInt16 = 51022
    static let noiseProfile: UInt16 = 51041
    static let defaultUserCrop: UInt16 = 51125
}

enum TIFFReaderError: Error, LocalizedError {
    case notTIFF
    case truncated(String)

    var errorDescription: String? {
        switch self {
        case .notTIFF: return "Not a TIFF/DNG file"
        case .truncated(let s): return "Truncated TIFF: \(s)"
        }
    }
}

enum TIFFReader {
    static func read(url: URL) throws -> TIFFFile {
        try read(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func read(data: Data) throws -> TIFFFile {
        guard data.count >= 8 else { throw TIFFReaderError.notTIFF }
        let base = data.startIndex
        let order: TIFFByteOrder
        switch (data[base], data[base + 1]) {
        case (0x49, 0x49): order = .little
        case (0x4D, 0x4D): order = .big
        default: throw TIFFReaderError.notTIFF
        }
        let le = order == .little
        func u16(_ o: Int) throws -> UInt16 {
            guard o >= 0, o + 2 <= data.count else { throw TIFFReaderError.truncated("u16 at \(o)") }
            let v = UInt16(data[base + o]) | (UInt16(data[base + o + 1]) << 8)
            return le ? v : v.byteSwapped
        }
        func u32(_ o: Int) throws -> UInt32 {
            guard o >= 0, o + 4 <= data.count else { throw TIFFReaderError.truncated("u32 at \(o)") }
            var v: UInt32 = 0
            for k in 0..<4 { v |= UInt32(data[base + o + k]) << (8 * UInt32(k)) }
            return le ? v : v.byteSwapped
        }
        guard try u16(2) == 42 else { throw TIFFReaderError.notTIFF }

        var visited = Set<Int>()
        func readIFD(at offset: Int, name: String) throws -> (TIFFIFD, next: Int) {
            visited.insert(offset)
            let n = Int(try u16(offset))
            var entries: [TIFFEntry] = []
            entries.reserveCapacity(n)
            for i in 0..<n {
                let e = offset + 2 + 12 * i
                let tag = try u16(e), type = try u16(e + 2), count = try u32(e + 4)
                let size = (TIFFType(rawValue: type)?.elementSize ?? 1) * Int(count)
                let valueOffset = size <= 4 ? e + 8 : Int(try u32(e + 8))
                guard valueOffset >= 0, valueOffset + size <= data.count else {
                    continue  // skip a corrupt entry rather than failing the whole file
                }
                let bytes = Data(data[(base + valueOffset)..<(base + valueOffset + size)])
                entries.append(TIFFEntry(tag: tag, type: type, count: count, data: bytes, byteOrder: order))
            }
            let next = Int(try u32(offset + 2 + 12 * n))
            return (TIFFIFD(name: name, offset: offset, entries: entries), next)
        }

        var file = TIFFFile(byteOrder: order, ifds: [], subIFDs: [], exif: nil, gps: nil)
        var next = Int(try u32(4))
        while next != 0, !visited.contains(next), file.ifds.count < 64 {
            let (ifd, n) = try readIFD(at: next, name: "IFD\(file.ifds.count)")
            file.ifds.append(ifd)
            next = n
        }
        for ifd in file.ifds {
            if let sub = ifd[TIFFTag.subIFDs] {
                for off in sub.doubles.map({ Int($0) }) where !visited.contains(off) {
                    file.subIFDs.append(try readIFD(at: off, name: "SubIFD\(file.subIFDs.count)").0)
                }
            }
            if file.exif == nil, let e = ifd[TIFFTag.exifIFD]?.doubles.first, !visited.contains(Int(e)) {
                file.exif = try readIFD(at: Int(e), name: "EXIF").0
            }
            if file.gps == nil, let g = ifd[TIFFTag.gpsIFD]?.doubles.first, !visited.contains(Int(g)) {
                file.gps = try readIFD(at: Int(g), name: "GPS").0
            }
        }
        return file
    }
}
