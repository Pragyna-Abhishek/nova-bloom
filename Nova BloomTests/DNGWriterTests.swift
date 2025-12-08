//
//  DNGWriterTests.swift
//  Nova BloomTests
//
//  Round trip of MergedDNGWriter through TIFFReader with a synthetic big-endian source IFD.
//

import XCTest
@testable import Nova_Bloom

final class DNGWriterTests: XCTestCase {
    private func beEntry(_ tag: UInt16, _ type: TIFFType, _ values: [UInt32]) -> TIFFEntry {
        var d = Data()
        for v in values {
            switch type {
            case .short: withUnsafeBytes(of: UInt16(v).bigEndian) { d.append(contentsOf: $0) }
            default: withUnsafeBytes(of: v.bigEndian) { d.append(contentsOf: $0) }
            }
        }
        let count = type == .rational || type == .srational ? values.count / 2 : values.count
        return TIFFEntry(tag: tag, type: type.rawValue, count: UInt32(count), data: d, byteOrder: .big)
    }

    private func source(width: Int, height: Int, activeArea: [UInt32]) -> TIFFFile {
        var np = Data()
        for v in [0.0005, 1e-6] { withUnsafeBytes(of: v.bitPattern.bigEndian) { np.append(contentsOf: $0) } }
        let entries = [
            beEntry(TIFFTag.newSubfileType, .long, [0]),
            beEntry(TIFFTag.imageWidth, .long, [UInt32(width)]),
            beEntry(TIFFTag.imageLength, .long, [UInt32(height)]),
            beEntry(TIFFTag.photometricInterpretation, .short, [32803]),
            beEntry(TIFFTag.orientation, .short, [6]),
            beEntry(TIFFTag.activeArea, .long, activeArea),
            beEntry(TIFFTag.asShotNeutral, .rational, [1, 2, 1, 1, 1, 3]),
            TIFFEntry(tag: TIFFTag.noiseProfile, type: TIFFType.double.rawValue, count: 2, data: np, byteOrder: .big),
            TIFFEntry(tag: TIFFTag.opcodeList3, type: TIFFType.undefined.rawValue, count: 4,
                      data: Data([0, 0, 0, 0]), byteOrder: .big),
        ]
        return TIFFFile(byteOrder: .big, ifds: [TIFFIFD(name: "IFD0", offset: 8, entries: entries)],
                        subIFDs: [], exif: nil, gps: nil)
    }

    private func merged(width: Int, height: Int) -> MergedCFA {
        var samples = [Float](repeating: 0, count: width * height)
        for i in samples.indices { samples[i] = Float(i) / Float(samples.count) }
        samples[0] = -0.5
        samples[1] = 1.5
        return MergedCFA(width: width, height: height, pattern: "BGGR", samples: samples,
                         variance: samples.map { _ in 1e-6 }, meanEffectiveN: 4, framesMerged: 5)
    }

    func testRoundTripFullActiveArea() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dngtest-\(UUID().uuidString).dng")
        defer { try? FileManager.default.removeItem(at: url) }
        let m = merged(width: 8, height: 6)
        var options = MergedDNGWriter.Options()
        options.rowsPerStrip = 4
        let result = try MergedDNGWriter.write(merged: m, cropX: 0, cropY: 0,
                                               source: source(width: 10, height: 6, activeArea: [0, 0, 6, 8]),
                                               to: url, options: options)
        XCTAssertEqual(result.width, 8)
        XCTAssertEqual(result.height, 6)
        XCTAssertTrue(result.opcodeList3Copied)
        XCTAssertEqual(result.noiseProfile?.s ?? 0, 0.0005 / 4, accuracy: 1e-12)
        XCTAssertEqual(result.noiseProfile?.o ?? 0, 1e-6 / 4, accuracy: 1e-15)

        let data = try Data(contentsOf: url)
        let tiff = try TIFFReader.read(data: data)
        XCTAssertEqual(tiff.byteOrder, .little)
        let ifd = try XCTUnwrap(tiff.rawIFD)
        XCTAssertEqual(ifd[TIFFTag.imageWidth]?.doubles, [8])
        XCTAssertEqual(ifd[TIFFTag.cfaPattern]?.doubles, [2, 1, 1, 0])
        XCTAssertEqual(ifd[TIFFTag.orientation]?.doubles, [6])
        XCTAssertEqual(ifd[TIFFTag.asShotNeutral]?.doubles ?? [], [0.5, 1, 1.0 / 3], accuracy: 1e-12)
        XCTAssertEqual(ifd[TIFFTag.opcodeList3]?.data, Data([0, 0, 0, 0]))
        XCTAssertEqual(ifd[TIFFTag.stripOffsets]?.count, 2)

        let black = Float(options.blackLevel), range = Float(options.whiteLevel) - black
        let offset = Int(ifd[TIFFTag.stripOffsets]!.doubles[0])
        func pixel(_ i: Int) -> UInt16 { UInt16(data[offset + 2 * i]) | UInt16(data[offset + 2 * i + 1]) << 8 }
        XCTAssertEqual(pixel(0), 0)                     // clipped below the pedestal
        XCTAssertEqual(pixel(1), options.whiteLevel)    // clipped at white
        XCTAssertEqual(pixel(20), UInt16((black + m.samples[20] * range).rounded()))
        // Second strip continues the rows.
        XCTAssertEqual(pixel(47), UInt16((black + m.samples[47] * range).rounded()))
    }

    func testCropOutsideActiveAreaDropsOpcodesAndShiftsPattern() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dngtest-\(UUID().uuidString).dng")
        defer { try? FileManager.default.removeItem(at: url) }
        let result = try MergedDNGWriter.write(merged: merged(width: 8, height: 6), cropX: 1, cropY: 0,
                                               source: source(width: 10, height: 6, activeArea: [0, 0, 6, 8]),
                                               to: url)
        XCTAssertEqual(result.width, 7)
        XCTAssertFalse(result.opcodeList3Copied)
        let ifd = try XCTUnwrap(TIFFReader.read(url: url).rawIFD)
        XCTAssertNil(ifd[TIFFTag.opcodeList3])
        XCTAssertEqual(ifd[TIFFTag.cfaPattern]?.doubles, [2, 1, 1, 0])  // origin unchanged (merged x 0)
        XCTAssertEqual(MergedDNGWriter.shiftedPattern("BGGR", dx: 1, dy: 0), [1, 2, 0, 1])
    }
}

private func XCTAssertEqual(_ a: [Double], _ b: [Double], accuracy: Double,
                            file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(a.count, b.count, file: file, line: line)
    for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: accuracy, file: file, line: line) }
}
