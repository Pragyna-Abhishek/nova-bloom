//
//  RawFrameCodecTests.swift
//  Nova BloomTests
//
//  Lossless-JPEG DNG mosaic decoding and the DNG + residual storage format (bit-exact round trips on
//  synthetic data), and loading of legacy .cfa frames.
//

import XCTest
@testable import Nova_Bloom

final class RawFrameCodecTests: XCTestCase {
    // MARK: - Synthetic DNG (big-endian TIFF, tiled lossless JPEG, 2 components, predictor 1)

    private func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    private func be32(_ v: Int) -> [UInt8] { [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

    /// One lossless JPEG tile: `tileW` samples (tileW / 2 pixels x 2 components) x `tileH` rows.
    private func encodeTile(_ samples: [UInt16], tileW: Int, tileH: Int, precision: Int) -> Data {
        var out: [UInt8] = [0xFF, 0xD8]
        out += [0xFF, 0xC3] + be16(14) + [UInt8(precision)] + be16(tileH) + be16(tileW / 2) + [2, 1, 0x11, 0, 2, 0x11, 0]
        // One table, 17 symbols (categories 0...16) all with 5-bit codes: code == category.
        var counts = [UInt8](repeating: 0, count: 16); counts[4] = 17
        out += [0xFF, 0xC4] + be16(2 + 1 + 16 + 17) + [0x00] + counts + (0..<17).map { UInt8($0) }
        out += [0xFF, 0xDA] + be16(10) + [2, 1, 0x00, 2, 0x00, 1, 0, 0]

        var acc: UInt32 = 0, nbits = 0
        var scan: [UInt8] = []
        func put(_ value: Int, _ bits: Int) {
            guard bits > 0 else { return }
            acc = (acc << UInt32(bits)) | UInt32(value & ((1 << bits) - 1)); nbits += bits
            while nbits >= 8 {
                let b = UInt8((acc >> UInt32(nbits - 8)) & 0xFF)
                scan.append(b); if b == 0xFF { scan.append(0) }
                nbits -= 8
            }
        }
        let initial = 1 << (precision - 1)
        for y in 0..<tileH {
            for i in 0..<tileW {
                let v = Int(samples[y * tileW + i])
                let pred: Int
                if y == 0 { pred = i < 2 ? initial : Int(samples[i - 2]) }
                else if i < 2 { pred = Int(samples[(y - 1) * tileW + i]) }
                else { pred = Int(samples[y * tileW + i - 2]) }
                let diff = v - pred
                var cat = 0
                while (1 << cat) <= abs(diff) { cat += 1 }
                put(cat, 5)
                if cat > 0 { put(diff >= 0 ? diff : diff + (1 << cat) - 1, cat) }
            }
        }
        if nbits > 0 { put((1 << (8 - nbits)) - 1, 8 - nbits) }
        return Data(out + scan + [0xFF, 0xD9])
    }

    private func makeDNG(plane: [UInt16], width: Int, height: Int, tileW: Int, tileH: Int, precision: Int) -> Data {
        let across = width / tileW, down = height / tileH
        var tiles: [Data] = []
        for ty in 0..<down {
            for tx in 0..<across {
                var s = [UInt16](); s.reserveCapacity(tileW * tileH)
                for y in 0..<tileH { for x in 0..<tileW { s.append(plane[(ty * tileH + y) * width + tx * tileW + x]) } }
                tiles.append(encodeTile(s, tileW: tileW, tileH: tileH, precision: precision))
            }
        }
        let entryCount = 11
        let ifdSize = 2 + 12 * entryCount + 4
        let tableStart = 8 + ifdSize
        let tableBytes = tiles.count * 4
        var cursor = tableStart + 2 * tableBytes
        var offsetsBytes: [UInt8] = [], countsBytes: [UInt8] = []
        for t in tiles { offsetsBytes += be32(cursor); countsBytes += be32(t.count); cursor += t.count }

        func entry(_ tag: Int, _ type: Int, _ count: Int, _ value: [UInt8]) -> [UInt8] {
            be16(tag) + be16(type) + be32(count) + Array((value + [0, 0, 0, 0]).prefix(4))
        }
        var file: [UInt8] = [0x4D, 0x4D, 0, 42] + be32(8) + be16(entryCount)
        file += entry(254, 4, 1, be32(0))
        file += entry(256, 4, 1, be32(width))
        file += entry(257, 4, 1, be32(height))
        file += entry(258, 3, 1, be16(16))
        file += entry(259, 3, 1, be16(7))
        file += entry(262, 3, 1, be16(32803))
        file += entry(277, 3, 1, be16(1))
        file += entry(322, 4, 1, be32(tileW))
        file += entry(323, 4, 1, be32(tileH))
        file += entry(324, 4, tiles.count, be32(tableStart))
        file += entry(325, 4, tiles.count, be32(tableStart + tableBytes))
        file += be32(0)
        file += offsetsBytes + countsBytes
        var data = Data(file)
        for t in tiles { data.append(t) }
        return data
    }

    private func randomPlane(width: Int, height: Int, bits: Int, seed: UInt64) -> [UInt16] {
        var state = seed
        func next() -> UInt64 { state = state &* 6364136223846793005 &+ 1442695040888963407; return state >> 33 }
        let maxValue = (1 << bits) - 1
        return (0..<(width * height)).map { i in
            let base = (i % width) * maxValue / (width * 2) + 200
            return UInt16(min(maxValue, max(0, base + Int(next() % 120) - 60 + (i % 7 == 0 ? 1500 : 0))))
        }
    }

    // MARK: - Decoder

    func testDecodesTiledLosslessJPEGBitExact() throws {
        let width = 64, height = 48
        let plane = randomPlane(width: width, height: height, bits: 12, seed: 1)
        let dng = makeDNG(plane: plane, width: width, height: height, tileW: 16, tileH: 12, precision: 12)
        let mosaic = try DNGMosaicDecoder.decode(dng: dng)
        XCTAssertEqual(mosaic.width, width)
        XCTAssertEqual(mosaic.height, height)
        XCTAssertEqual(mosaic.precision, 12)
        let decoded = mosaic.pixels.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        XCTAssertEqual(decoded, plane)
    }

    func testDecoderHandlesByteStuffingAndExtremes() throws {
        // Values that force 0xFF bytes in the entropy stream and the full 12-bit range.
        let width = 16, height = 8
        var plane = [UInt16](repeating: 0, count: width * height)
        for i in plane.indices { plane[i] = i % 3 == 0 ? 4095 : (i % 3 == 1 ? 0 : 255) }
        let dng = makeDNG(plane: plane, width: width, height: height, tileW: 8, tileH: 8, precision: 12)
        let decoded = try DNGMosaicDecoder.decode(dng: dng).pixels.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        XCTAssertEqual(decoded, plane)
    }

    func testRejectsTruncatedDNG() {
        let plane = randomPlane(width: 32, height: 16, bits: 12, seed: 2)
        let dng = makeDNG(plane: plane, width: 32, height: 16, tileW: 16, tileH: 8, precision: 12)
        XCTAssertThrowsError(try DNGMosaicDecoder.decode(dng: dng.prefix(dng.count / 2)))
    }

    // MARK: - Residual format

    private func bytes(_ words: [UInt16]) -> Data { words.withUnsafeBytes { Data($0) } }

    func testResidualRoundTripIsBitExact() throws {
        let width = 64, height = 32
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 3)
        var state: UInt64 = 99
        let full: [UInt16] = dngPlane.map {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return ($0 << 2) | UInt16((state >> 40) & 3)
        }
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 32, tileH: 16, precision: 12)
        let residual = try XCTUnwrap(RawFrameCodec.makeResidual(plane: bytes(full), width: width, height: height, bitDepth: 14, dng: dng))
        XCTAssertEqual(residual.count, 16 + width * height / 4)
        let rebuilt = try RawFrameCodec.combine(dng: dng, residual: residual)
        XCTAssertEqual(rebuilt, bytes(full))
        // Depth unknown: the shift is inferred from the data.
        let inferred = try XCTUnwrap(RawFrameCodec.makeResidual(plane: bytes(full), width: width, height: height, bitDepth: nil, dng: dng))
        XCTAssertEqual(try RawFrameCodec.combine(dng: dng, residual: inferred), bytes(full))
    }

    func testResidualWithoutDroppedBitsIsHeaderOnly() throws {
        let width = 32, height = 16
        let plane = randomPlane(width: width, height: height, bits: 12, seed: 4)
        let dng = makeDNG(plane: plane, width: width, height: height, tileW: 16, tileH: 8, precision: 12)
        let residual = try XCTUnwrap(RawFrameCodec.makeResidual(plane: bytes(plane), width: width, height: height, bitDepth: 12, dng: dng))
        XCTAssertEqual(residual.count, 16)
        XCTAssertEqual(try RawFrameCodec.combine(dng: dng, residual: residual), bytes(plane))
    }

    func testResidualRefusesWhenDNGIsNotAShiftedCopy() {
        let width = 32, height = 16
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 5)
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 16, tileH: 8, precision: 12)
        var full = dngPlane.map { $0 << 2 }
        full[100] = full[100] &+ 7       // differs by more than the dropped bits
        XCTAssertNil(RawFrameCodec.makeResidual(plane: bytes(full), width: width, height: height, bitDepth: 14, dng: dng))
        // Wrong geometry.
        XCTAssertNil(RawFrameCodec.makeResidual(plane: bytes(full), width: 16, height: 32, bitDepth: 14, dng: dng))
        // Not a DNG at all.
        XCTAssertNil(RawFrameCodec.makeResidual(plane: bytes(full), width: width, height: height, bitDepth: 14, dng: Data([1, 2, 3])))
    }

    // MARK: - Fast capture path

    private func shiftedPlane(_ dngPlane: [UInt16], seed: UInt64) -> [UInt16] {
        var state = seed
        return dngPlane.map {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return ($0 << 2) | UInt16((state >> 40) & 3)
        }
    }

    func testFastResidualMatchesReferenceOnSyntheticData() throws {
        for (width, height, tileW, tileH) in [(64, 32, 32, 16), (96, 48, 32, 16), (48, 24, 16, 8)] {
            let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 21)
            let full = bytes(shiftedPlane(dngPlane, seed: 7))
            let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: tileW, tileH: tileH, precision: 12)
            let reference = try XCTUnwrap(RawFrameCodec.makeResidualReference(plane: full, width: width, height: height, bitDepth: 14, dng: dng))
            let fast = try XCTUnwrap(RawFrameCodec.makeResidual(plane: full, width: width, height: height, bitDepth: 14, dng: dng))
            XCTAssertEqual(fast, reference, "\(width)x\(height)")
            let sampled = try XCTUnwrap(RawFrameCodec.makeResidual(plane: full, width: width, height: height, bitDepth: 14, dng: dng,
                                                                   verification: .sampled(tiles: 2, phase: 1)))
            XCTAssertEqual(sampled, reference)
            XCTAssertEqual(try RawFrameCodec.combine(dng: dng, residual: fast), full)
        }
    }

    func testFastResidualHandlesWidthsNotMultipleOfFour() throws {
        // 30 x 8 pixels in 10 x 4 tiles: rows end inside a 64-bit word.
        let width = 30, height = 8
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 22)
        let full = bytes(shiftedPlane(dngPlane, seed: 8))
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 10, tileH: 4, precision: 12)
        let reference = try XCTUnwrap(RawFrameCodec.makeResidualReference(plane: full, width: width, height: height, bitDepth: 14, dng: dng))
        XCTAssertEqual(RawFrameCodec.makeResidual(plane: full, width: width, height: height, bitDepth: 14, dng: dng), reference)
        XCTAssertEqual(try RawFrameCodec.combine(dng: dng, residual: reference), full)
    }

    func testFastResidualDetectsAnyTileMismatchWhenVerifyingFully() throws {
        let width = 64, height = 32
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 23)
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 32, tileH: 16, precision: 12)
        let good = shiftedPlane(dngPlane, seed: 9)
        // One corrupted pixel in each of the four tiles, one at a time.
        for (x, y) in [(3, 2), (40, 2), (5, 20), (63, 31)] {
            var bad = good
            bad[y * width + x] ^= 0x10        // beyond the two dropped bits
            XCTAssertNil(RawFrameCodec.makeResidual(plane: bytes(bad), width: width, height: height, bitDepth: 14, dng: dng),
                         "pixel \(x),\(y)")
        }
        XCTAssertNotNil(RawFrameCodec.makeResidual(plane: bytes(good), width: width, height: height, bitDepth: 14, dng: dng))
    }

    func testSampledVerificationRotatesThroughEveryTile() {
        var seen = Set<Int>()
        for frame in 0..<8 {
            let tiles = RawFrameCodec.tilesToVerify(.sampled(tiles: 4, phase: frame), tileCount: 32)
            XCTAssertEqual(tiles.count, 4)
            XCTAssertEqual(Set(tiles).count, 4)
            seen.formUnion(tiles)
        }
        XCTAssertEqual(seen, Set(0..<32))
        XCTAssertEqual(RawFrameCodec.tilesToVerify(.full, tileCount: 5), [0, 1, 2, 3, 4])
        XCTAssertEqual(RawFrameCodec.tilesToVerify(.sampled(tiles: 9, phase: 3), tileCount: 4).count, 4)
    }

    func testSampledVerificationOnlySeesSampledTiles() throws {
        // Documents the trade-off of the Debug policy: a corrupted pixel in an unsampled tile is not seen
        // by this frame's check (the rotation covers it on a later frame), one in a sampled tile is.
        let width = 64, height = 32
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 24)
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 32, tileH: 16, precision: 12)
        var bad = shiftedPlane(dngPlane, seed: 10)
        bad[2 * width + 3] ^= 0x10                // tile 0
        let verification = RawFrameCodec.Verification.sampled(tiles: 1, phase: 1)   // 4 tiles / 1: stride 4, first = 1
        XCTAssertEqual(RawFrameCodec.tilesToVerify(verification, tileCount: 4), [1])
        XCTAssertNotNil(RawFrameCodec.makeResidual(plane: bytes(bad), width: width, height: height, bitDepth: 14, dng: dng, verification: verification))
        XCTAssertNil(RawFrameCodec.makeResidual(plane: bytes(bad), width: width, height: height, bitDepth: 14, dng: dng,
                                                verification: .sampled(tiles: 1, phase: 0)))
    }

    // MARK: - Loading old and new layouts

    func testLoadsLegacyCFAAndResidualFrames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rawcodec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let width = 32, height = 16
        let dngPlane = randomPlane(width: width, height: height, bits: 12, seed: 6)
        let full = dngPlane.map { ($0 << 2) | 3 }
        let dng = makeDNG(plane: dngPlane, width: width, height: height, tileW: 16, tileH: 8, precision: 12)
        let dngURL = dir.appendingPathComponent("frame_000.dng")
        try dng.write(to: dngURL)

        // Legacy: plain plane.
        let cfaURL = dir.appendingPathComponent("frame_000.cfa")
        try bytes(full).write(to: cfaURL)
        XCTAssertEqual(try RawFrameCodec.loadPlane(rawURL: cfaURL, dngURL: dngURL), bytes(full))
        XCTAssertFalse(RawFrameCodec.isResidualFile(cfaURL))

        // Current: DNG + residual.
        let lsbURL = dir.appendingPathComponent("frame_000.lsb")
        try XCTUnwrap(RawFrameCodec.makeResidual(plane: bytes(full), width: width, height: height, bitDepth: 14, dng: dng)).write(to: lsbURL)
        XCTAssertTrue(RawFrameCodec.isResidualFile(lsbURL))
        XCTAssertEqual(try RawFrameCodec.loadPlane(rawURL: lsbURL, dngURL: dngURL), bytes(full))
        XCTAssertTrue(RawFrameCodec.isAvailable(rawURL: lsbURL, dngURL: dngURL))

        // The DNG is required for the residual format, not for a legacy plane.
        try FileManager.default.removeItem(at: dngURL)
        XCTAssertFalse(RawFrameCodec.isAvailable(rawURL: lsbURL, dngURL: dngURL))
        XCTAssertThrowsError(try RawFrameCodec.loadPlane(rawURL: lsbURL, dngURL: dngURL))
        XCTAssertTrue(RawFrameCodec.isAvailable(rawURL: cfaURL, dngURL: dngURL))
        XCTAssertThrowsError(try RawFrameCodec.loadPlane(rawURL: dir.appendingPathComponent("nope.cfa"), dngURL: dngURL))
    }
}
