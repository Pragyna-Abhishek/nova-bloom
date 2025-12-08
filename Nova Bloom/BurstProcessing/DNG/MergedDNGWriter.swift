//
//  MergedDNGWriter.swift
//  Nova Bloom
//
//  Phase 7: writes a merged Bayer mosaic (`MergedCFA`) as a DNG 1.4 that any raw developer
//  (Apple's CIRAWFilter, Lightroom, darktable, ...) can open.
//
//  Layout: little-endian classic TIFF, IFD0 = the raw image (NewSubfileType 0), uncompressed
//  16-bit CFA in strips, cropped to the source DNG's ActiveArea so ActiveArea = the whole image.
//  Colour/profile tags, Make/Model/Orientation and a subset of EXIF are copied from the reference
//  frame's DNG. OpcodeList3 is copied verbatim only when the written image covers exactly the
//  source ActiveArea: on iPhone it holds one FixVignetteRadial (opcode ID 3: k0..k4, cx, cy), whose
//  centre and radius are normalized to the stage-3 image, i.e. the ActiveArea. Apple's raw engine
//  applies it (corner gain ~4x on iPhone 16 Pro main camera); without it the corners render dark.
//
//  Levels: samples (0 = black, 1 = white) are written as `black + s * (white - black)` with a small
//  black pedestal so slightly negative merged values survive (clipping noise at zero would lift
//  the shadows); values above 1 clip at white like a saturated photosite.
//
//  NoiseProfile: DNG noise model var(x) = S*x + O with x in the same normalized 0..1 units as the
//  samples. Merging is exposure-normalized to the reference, so the reference's (S, O) describe one
//  frame in these units; the merge averages ~meanEffectiveN frames, so both are divided by it.
//

import Foundation

enum MergedDNGWriterError: Error, LocalizedError {
    case noRawIFD
    case emptyActiveArea
    case badMerged(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .noRawIFD: return "Source DNG has no raw CFA image"
        case .emptyActiveArea: return "Merged mosaic does not overlap the source ActiveArea"
        case .badMerged(let s): return "Invalid merged mosaic: \(s)"
        case .writeFailed(let s): return "DNG write failed: \(s)"
        }
    }
}

enum MergedDNGWriter {
    struct Options {
        /// Stored value of normalized 0 (black pedestal) and 1 (white).
        var blackLevel: UInt16 = 1024
        var whiteLevel: UInt16 = 65535
        /// Copy OpcodeList3 when the geometry allows it.
        var copyOpcodeList3 = true
        /// Overrides the NoiseProfile (S, O) in normalized units.
        var noiseProfile: (s: Double, o: Double)? = nil
        var rowsPerStrip = 256
        /// Copy the EXIF MakerNote (Apple's is self-contained, offsets relative to its own header).
        var copyMakerNote = false
        var software = "Nova Bloom"

        init() {}
    }

    struct Result {
        var url: URL
        var width: Int
        var height: Int
        var noiseProfile: (s: Double, o: Double)?
        var opcodeList3Copied: Bool
        var notes: [String]
    }

    /// Writes `merged` as a DNG next to the reference metadata. `reference.info` gives the crop of
    /// the merged mosaic inside the raw buffer; `reference.dngURL` supplies the copied tags.
    @discardableResult
    static func write(merged: MergedCFA, reference: BayerBurstFrame, to url: URL,
                      options: Options = Options()) throws -> Result {
        try write(merged: merged, info: reference.info, sourceDNG: reference.dngURL, to: url, options: options)
    }

    @discardableResult
    static func write(merged: MergedCFA, info: BayerFrameInfo, sourceDNG: URL, to url: URL,
                      options: Options = Options()) throws -> Result {
        let source = try TIFFReader.read(url: sourceDNG)
        return try write(merged: merged, cropX: info.cropX, cropY: info.cropY, source: source,
                         to: url, options: options)
    }

    /// `cropX/cropY`: position of merged pixel (0, 0) in the source raw buffer (= DNG raw image).
    @discardableResult
    static func write(merged: MergedCFA, cropX: Int, cropY: Int, source: TIFFFile, to url: URL,
                      options: Options = Options()) throws -> Result {
        guard merged.width > 0, merged.height > 0, merged.samples.count == merged.width * merged.height else {
            throw MergedDNGWriterError.badMerged("\(merged.width)x\(merged.height), \(merged.samples.count) samples")
        }
        guard let raw = source.rawIFD else { throw MergedDNGWriterError.noRawIFD }
        var notes: [String] = []

        // --- Geometry: intersect the merged mosaic with the source ActiveArea (buffer coords).
        let srcW = Int(raw[TIFFTag.imageWidth]?.doubles.first ?? 0)
        let srcH = Int(raw[TIFFTag.imageLength]?.doubles.first ?? 0)
        let aa = raw[TIFFTag.activeArea]?.doubles.map { Int($0) } ?? []
        let (aTop, aLeft, aBottom, aRight) = aa.count == 4 ? (aa[0], aa[1], aa[2], aa[3]) : (0, 0, srcH, srcW)
        let bx0 = max(aLeft, cropX), bx1 = min(aRight, cropX + merged.width)
        let by0 = max(aTop, cropY), by1 = min(aBottom, cropY + merged.height)
        guard bx1 > bx0, by1 > by0 else { throw MergedDNGWriterError.emptyActiveArea }
        let mx0 = bx0 - cropX, my0 = by0 - cropY
        let outW = bx1 - bx0, outH = by1 - by0
        let coversActiveArea = bx0 == aLeft && by0 == aTop && bx1 == aRight && by1 == aBottom
        if !coversActiveArea {
            notes.append("written area \(outW)x\(outH)+\(bx0)+\(by0) differs from ActiveArea \(aLeft),\(aTop)-\(aRight),\(aBottom)")
        }

        // CFA pattern at the written origin.
        guard let pattern = shiftedPattern(merged.pattern, dx: mx0, dy: my0) else {
            throw MergedDNGWriterError.badMerged("unsupported CFA pattern \(merged.pattern)")
        }

        // Default crop: the source crop (relative to its ActiveArea) mapped into the written area.
        let srcCropOrigin = source.entry(TIFFTag.defaultCropOrigin)?.doubles ?? [0, 0]
        let srcCropSize = source.entry(TIFFTag.defaultCropSize)?.doubles ?? [Double(aRight - aLeft), Double(aBottom - aTop)]
        let cropOX = max(0, Int(srcCropOrigin.first ?? 0) + aLeft - bx0)
        let cropOY = max(0, Int(srcCropOrigin.last ?? 0) + aTop - by0)
        let cropW = max(1, min(Int(srcCropSize.first ?? Double(outW)), outW - cropOX))
        let cropH = max(1, min(Int(srcCropSize.last ?? Double(outH)), outH - cropOY))

        // --- Noise profile.
        let n = Double(max(1, merged.meanEffectiveN))
        var noise: (s: Double, o: Double)? = options.noiseProfile
        if noise == nil, let np = source.entry(TIFFTag.noiseProfile)?.doubles, np.count >= 2 {
            noise = (np[0] / n, np[1] / n)
        }
        if noise == nil { noise = fitNoiseProfile(merged) }

        // --- Pixels.
        let black = Float(options.blackLevel), white = Float(options.whiteLevel)
        let range = white - black
        var pixels = [UInt16](repeating: 0, count: outW * outH)
        merged.samples.withUnsafeBufferPointer { src in
            pixels.withUnsafeMutableBufferPointer { dst in
                for y in 0..<outH {
                    let srow = (my0 + y) * merged.width + mx0
                    let drow = y * outW
                    for x in 0..<outW {
                        var v = black + src[srow + x] * range
                        if !(v >= 0) { v = 0 }  // also catches NaN
                        if v > white { v = white }
                        dst[drow + x] = UInt16(v.rounded()).littleEndian
                    }
                }
            }
        }

        // --- IFD0.
        let le = TIFFByteOrder.little
        var ifd0 = TIFFIFDBuilder()
        let copyOpcodes = options.copyOpcodeList3 && coversActiveArea && source.entry(TIFFTag.opcodeList3) != nil
        if options.copyOpcodeList3, source.entry(TIFFTag.opcodeList3) != nil, !coversActiveArea {
            notes.append("OpcodeList3 dropped (geometry differs from the source ActiveArea)")
        }
        ifd0.long(TIFFTag.newSubfileType, [0])
        ifd0.long(TIFFTag.imageWidth, [UInt32(outW)])
        ifd0.long(TIFFTag.imageLength, [UInt32(outH)])
        ifd0.short(TIFFTag.bitsPerSample, [16])
        ifd0.short(TIFFTag.compression, [1])
        ifd0.short(TIFFTag.photometricInterpretation, [32803])
        ifd0.short(TIFFTag.samplesPerPixel, [1])
        ifd0.short(TIFFTag.planarConfiguration, [1])
        let rowsPerStrip = max(1, min(options.rowsPerStrip, outH))
        let stripCount = (outH + rowsPerStrip - 1) / rowsPerStrip
        ifd0.long(TIFFTag.rowsPerStrip, [UInt32(rowsPerStrip)])
        ifd0.long(TIFFTag.stripByteCounts, (0..<stripCount).map {
            UInt32(min(rowsPerStrip, outH - $0 * rowsPerStrip) * outW * 2)
        })
        ifd0.long(TIFFTag.stripOffsets, [UInt32](repeating: 0, count: stripCount))  // patched below
        ifd0.ascii(TIFFTag.software, "\(options.software) merge of \(merged.framesMerged) frames (N_eff \(String(format: "%.1f", merged.meanEffectiveN)))")
        ifd0.short(TIFFTag.cfaRepeatPatternDim, [2, 2])
        ifd0.bytes(TIFFTag.cfaPattern, pattern, type: .byte)
        ifd0.bytes(TIFFTag.cfaPlaneColor, [0, 1, 2], type: .byte)
        ifd0.short(TIFFTag.cfaLayout, [1])
        ifd0.bytes(TIFFTag.dngVersion, [1, 4, 0, 0], type: .byte)
        // Opcode lists need a DNG 1.3 reader.
        ifd0.bytes(TIFFTag.dngBackwardVersion, copyOpcodes ? [1, 3, 0, 0] : [1, 1, 0, 0], type: .byte)
        ifd0.short(TIFFTag.blackLevelRepeatDim, [1, 1])
        ifd0.long(TIFFTag.blackLevel, [UInt32(options.blackLevel)])
        ifd0.long(TIFFTag.whiteLevel, [UInt32(options.whiteLevel)])
        ifd0.long(TIFFTag.defaultCropOrigin, [UInt32(cropOX), UInt32(cropOY)])
        ifd0.long(TIFFTag.defaultCropSize, [UInt32(cropW), UInt32(cropH)])
        ifd0.long(TIFFTag.activeArea, [0, 0, UInt32(outH), UInt32(outW)])
        if let noise {
            ifd0.doubles(TIFFTag.noiseProfile, [noise.s, noise.o])
        }
        if let bn = source.entry(TIFFTag.baselineNoise)?.doubles.first, bn > 0 {
            ifd0.rational(TIFFTag.baselineNoise, bn / n.squareRoot())
        }

        let verbatim: [UInt16] = [
            TIFFTag.make, TIFFTag.model, TIFFTag.orientation, TIFFTag.dateTime,
            TIFFTag.uniqueCameraModel, TIFFTag.colorMatrix1, TIFFTag.colorMatrix2,
            TIFFTag.cameraCalibration1, TIFFTag.cameraCalibration2, TIFFTag.analogBalance,
            TIFFTag.asShotNeutral, TIFFTag.asShotWhiteXY, TIFFTag.baselineExposure,
            TIFFTag.baselineSharpness, TIFFTag.linearResponseLimit, TIFFTag.lensInfo,
            TIFFTag.calibrationIlluminant1, TIFFTag.calibrationIlluminant2,
            TIFFTag.cameraCalibrationSignature, TIFFTag.profileCalibrationSignature,
            TIFFTag.asShotProfileName, TIFFTag.profileName, TIFFTag.profileHueSatMapDims,
            TIFFTag.profileHueSatMapData1, TIFFTag.profileHueSatMapData2, TIFFTag.profileToneCurve,
            TIFFTag.profileEmbedPolicy, TIFFTag.profileCopyright, TIFFTag.forwardMatrix1,
            TIFFTag.forwardMatrix2, TIFFTag.profileLookTableDims, TIFFTag.profileLookTableData,
        ] + (copyOpcodes ? [TIFFTag.opcodeList3] : [])
        for tag in verbatim {
            if let e = source.ifd0?[tag] ?? source.rawIFD?[tag] { ifd0.copy(e, order: le) }
        }

        // --- EXIF subset.
        var exif = TIFFIFDBuilder()
        let exifTags: [UInt16] = [
            0x829A, 0x829D, 0x8822, 0x8827, 0x8830, 0x9000, 0x9003, 0x9004, 0x9010, 0x9011, 0x9012,
            0x9201, 0x9202, 0x9203, 0x9204, 0x9205, 0x9207, 0x9209, 0x920A, 0x9291, 0x9292,
            0xA217, 0xA402, 0xA403, 0xA405, 0xA432, 0xA433, 0xA434,
        ]
        if let src = source.exif {
            for tag in exifTags + (options.copyMakerNote ? [0x927C] : []) {
                if let e = src[tag] { exif.copy(e, order: le) }
            }
        }
        let hasExif = !exif.isEmpty
        if hasExif { ifd0.long(TIFFTag.exifIFD, [0]) }  // patched below

        // --- Layout: header | IFD0 + values | EXIF + values | strips.
        let ifd0Offset = 8
        let exifOffset = ifd0Offset + ifd0.byteSize
        let pixelOffset = (exifOffset + (hasExif ? exif.byteSize : 0) + 15) & ~15
        if hasExif { ifd0.long(TIFFTag.exifIFD, [UInt32(exifOffset)]) }
        let stripBytes = rowsPerStrip * outW * 2
        ifd0.long(TIFFTag.stripOffsets, (0..<stripCount).map { UInt32(pixelOffset + $0 * stripBytes) })
        guard UInt64(pixelOffset) + UInt64(outW * outH * 2) < UInt64(UInt32.max) else {
            throw MergedDNGWriterError.writeFailed("image too large for classic TIFF")
        }

        var out = Data(capacity: pixelOffset + outW * outH * 2)
        out.append(contentsOf: [0x49, 0x49, 42, 0])
        out.appendLE(UInt32(ifd0Offset))
        out.append(ifd0.serialize(at: ifd0Offset))
        if hasExif { out.append(exif.serialize(at: exifOffset)) }
        if out.count < pixelOffset { out.append(Data(count: pixelOffset - out.count)) }
        pixels.withUnsafeBytes { out.append(contentsOf: $0) }

        do {
            try out.write(to: url, options: .atomic)
        } catch {
            throw MergedDNGWriterError.writeFailed(error.localizedDescription)
        }
        return Result(url: url, width: outW, height: outH, noiseProfile: noise,
                      opcodeList3Copied: copyOpcodes, notes: notes)
    }

    /// CFAPattern bytes (0 R, 1 G, 2 B) of `pattern` after moving the origin by (dx, dy).
    static func shiftedPattern(_ pattern: String, dx: Int, dy: Int) -> [UInt8]? {
        let letters = Array(pattern.uppercased())
        guard letters.count == 4 else { return nil }
        var out: [UInt8] = []
        for y in 0..<2 {
            for x in 0..<2 {
                switch letters[((y + dy) & 1) * 2 + ((x + dx) & 1)] {
                case "R": out.append(0)
                case "G": out.append(1)
                case "B": out.append(2)
                default: return nil
                }
            }
        }
        return out
    }

    /// Least-squares fit of variance = S * signal + O over the merged mosaic (fallback when the
    /// source has no NoiseProfile).
    static func fitNoiseProfile(_ merged: MergedCFA) -> (s: Double, o: Double)? {
        guard merged.variance.count == merged.samples.count, !merged.samples.isEmpty else { return nil }
        var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, cnt = 0.0
        let step = max(1, merged.samples.count / 200_000)
        var i = 0
        while i < merged.samples.count {
            let x = Double(merged.samples[i]), y = Double(merged.variance[i])
            if x > 0, x < 0.95, y.isFinite {
                sx += x; sy += y; sxx += x * x; sxy += x * y; cnt += 1
            }
            i += step
        }
        guard cnt > 10 else { return nil }
        let den = cnt * sxx - sx * sx
        guard abs(den) > 1e-20 else { return nil }
        let s = (cnt * sxy - sx * sy) / den
        let o = (sy - s * sx) / cnt
        return (max(s, 1e-9), max(o, 1e-12))
    }
}

// MARK: - IFD builder (little-endian)

private struct TIFFIFDBuilder {
    private struct Field {
        var tag: UInt16
        var type: UInt16
        var count: UInt32
        var data: Data
    }
    private var fields: [UInt16: Field] = [:]

    var isEmpty: Bool { fields.isEmpty }

    private mutating func set(_ tag: UInt16, _ type: TIFFType, _ count: Int, _ data: Data) {
        fields[tag] = Field(tag: tag, type: type.rawValue, count: UInt32(count), data: data)
    }

    mutating func short(_ tag: UInt16, _ v: [UInt16]) {
        var d = Data(); v.forEach { d.appendLE($0) }; set(tag, .short, v.count, d)
    }
    mutating func long(_ tag: UInt16, _ v: [UInt32]) {
        var d = Data(); v.forEach { d.appendLE($0) }; set(tag, .long, v.count, d)
    }
    mutating func doubles(_ tag: UInt16, _ v: [Double]) {
        var d = Data(); v.forEach { d.appendLE($0.bitPattern) }; set(tag, .double, v.count, d)
    }
    mutating func rational(_ tag: UInt16, _ v: Double) {
        let den: UInt32 = 1_000_000
        var d = Data(); d.appendLE(UInt32(max(0, min(4000, v)) * Double(den))); d.appendLE(den)
        set(tag, .rational, 1, d)
    }
    mutating func bytes(_ tag: UInt16, _ v: [UInt8], type: TIFFType) {
        set(tag, type, v.count, Data(v))
    }
    mutating func ascii(_ tag: UInt16, _ s: String) {
        var d = Data(s.utf8); d.append(0); set(tag, .ascii, d.count, d)
    }
    mutating func copy(_ e: TIFFEntry, order: TIFFByteOrder) {
        fields[e.tag] = Field(tag: e.tag, type: e.type, count: e.count, data: e.data(in: order))
    }

    /// Entry table + out-of-line values (each word-aligned).
    var byteSize: Int {
        2 + 12 * fields.count + 4 + fields.values.reduce(0) { $0 + ($1.data.count > 4 ? ($1.data.count + 1) & ~1 : 0) }
    }

    /// Serializes the IFD placed at absolute file offset `offset` (next-IFD pointer 0).
    func serialize(at offset: Int) -> Data {
        let sorted = fields.values.sorted { $0.tag < $1.tag }
        var table = Data(), values = Data()
        table.appendLE(UInt16(sorted.count))
        let valuesBase = offset + 2 + 12 * sorted.count + 4
        for f in sorted {
            table.appendLE(f.tag); table.appendLE(f.type); table.appendLE(f.count)
            if f.data.count <= 4 {
                var inline = f.data
                inline.append(Data(count: 4 - f.data.count))
                table.append(inline)
            } else {
                table.appendLE(UInt32(valuesBase + values.count))
                values.append(f.data)
                if values.count & 1 == 1 { values.append(0) }
            }
        }
        table.appendLE(UInt32(0))
        return table + values
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        var le = v.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
