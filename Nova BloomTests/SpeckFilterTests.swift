import XCTest
@testable import Nova_Bloom

final class SpeckFilterTests: XCTestCase {
    func testNoisyFlatFieldIsAlmostNeverChanged() {
        let width = 96, height = 80
        var random = SeededGenerator(seed: 0xC0FFEE)
        let samples = (0..<(width * height)).map { _ in 100 + Float(random.next() % 1001) / 1000 - 0.5 }
        let variance = Array(repeating: Float(1) / 12, count: samples.count)
        let result = SpeckFilter.apply(samples: samples, variance: variance, width: width, height: height)
        XCTAssertLessThan(result.replaced, samples.count / 1000)
        for i in samples.indices where result.samples[i] != samples[i] {
            XCTAssertEqual(result.samples[i], samples[i])
        }
        XCTAssertEqual(result.replaced, changedCount(samples, result.samples))
    }

    func testBrightSpikeReplacedByNeighbourMedianAndOthersUnchanged() {
        assertSingleOutlier(delta: 20, expectedMedian: true)
    }

    func testDarkPitReplacedByNeighbourMedianAndOthersUnchanged() {
        assertSingleOutlier(delta: -20, expectedMedian: true)
    }

    func testTwoSampleWideBrightLineIsNotReplaced() {
        let width = 32, height = 24
        var samples = Array(repeating: Float(10), count: width * height)
        let first = 10 * width + 12
        samples[first] += 20
        samples[first + 2] += 20
        let result = SpeckFilter.apply(samples: samples, variance: Array(repeating: 1, count: samples.count), width: width, height: height)
        XCTAssertEqual(result.replaced, 0)
        XCTAssertEqual(result.samples, samples)
    }

    func testTwoPixelBorderIsNeverModified() {
        let width = 24, height = 20
        var samples = Array(repeating: Float(10), count: width * height)
        for y in 0..<height { for x in 0..<width where x < 2 || x >= width - 2 || y < 2 || y >= height - 2 { samples[y * width + x] = 1000 } }
        let result = SpeckFilter.apply(samples: samples, variance: Array(repeating: 0.01, count: samples.count), width: width, height: height)
        for y in 0..<height { for x in 0..<width where x < 2 || x >= width - 2 || y < 2 || y >= height - 2 {
            XCTAssertEqual(result.samples[y * width + x], samples[y * width + x])
        } }
        XCTAssertEqual(result.replaced, changedCount(samples, result.samples))
    }

    func testSmallDimensionsAndShortArraysReturnInputUnchanged() {
        let samples = Array(repeating: Float(12), count: 400)
        let variance = Array(repeating: Float(1), count: 400)
        for (width, height) in [(8, 20), (20, 8)] {
            let result = SpeckFilter.apply(samples: samples, variance: variance, width: width, height: height)
            XCTAssertEqual(result.samples, samples)
            XCTAssertEqual(result.replaced, 0)
        }
        var outlier = samples
        outlier[10 * 20 + 10] = 100
        for (shortSamples, shortVariance) in [(Array(outlier.dropLast()), variance), (outlier, Array(variance.dropLast()))] {
            let result = SpeckFilter.apply(samples: shortSamples, variance: shortVariance, width: 20, height: 20)
            XCTAssertEqual(result.samples, shortSamples)
            XCTAssertEqual(result.replaced, 0)
        }
    }

    func testReplacedCountEqualsChangedSamples() {
        var samples = Array(repeating: Float(10), count: 24 * 24)
        samples[8 * 24 + 8] = 100
        samples[15 * 24 + 15] = -100
        let result = SpeckFilter.apply(samples: samples, variance: Array(repeating: 1, count: samples.count), width: 24, height: 24)
        XCTAssertEqual(result.replaced, changedCount(samples, result.samples))
        XCTAssertEqual(result.replaced, 2)
    }

    func testMatchesArrayBasedReferenceOnRandomMosaicWithOutliers() {
        let width = 64, height = 48
        var random = SeededGenerator(seed: 0x12345678)
        let samples = (0..<(width * height)).map { _ in Float(random.next() % 100_000) / 10_000 }
        let variance = (0..<(width * height)).map { _ in Float(random.next() % 1000 + 1) / 1000 }
        var input = samples
        let injected: [(Int, Int, Float)] = [(12, 10, 20), (28, 18, -20), (42, 30, 35), (50, 12, -30), (34, 34, 25)]
        for (x, y, delta) in injected {
            input[y * width + x] += delta * variance[y * width + x].squareRoot()
        }
        let actual = SpeckFilter.apply(samples: input, variance: variance, width: width, height: height, sigmas: 3.5)
        let expected = referenceApply(samples: input, variance: variance, width: width, height: height, sigmas: 3.5)
        XCTAssertEqual(actual.samples, expected.samples)
        XCTAssertEqual(actual.replaced, expected.replaced)
    }

    private func assertSingleOutlier(delta: Float, expectedMedian: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let width = 32, height = 28, x = 14, y = 12
        let samples = Array(repeating: Float(10), count: width * height).enumerated().map { index, value in
            index == y * width + x ? value + delta : value
        }
        let variance = Array(repeating: Float(1), count: samples.count)
        let result = SpeckFilter.apply(samples: samples, variance: variance, width: width, height: height)
        let i = y * width + x
        XCTAssertEqual(result.replaced, 1, file: file, line: line)
        XCTAssertEqual(result.samples[i], 10, file: file, line: line)
        XCTAssertEqual(result.replaced, changedCount(samples, result.samples), file: file, line: line)
        if expectedMedian {
            for j in samples.indices where j != i { XCTAssertEqual(result.samples[j], samples[j], file: file, line: line) }
        }
    }

    private func changedCount(_ lhs: [Float], _ rhs: [Float]) -> Int {
        zip(lhs, rhs).reduce(0) { $0 + ($1.0 == $1.1 ? 0 : 1) }
    }
}

private struct SeededGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private func referenceApply(samples: [Float], variance: [Float], width w: Int, height h: Int, sigmas k: Float) -> (samples: [Float], replaced: Int) {
    guard w > 8, h > 8, variance.count >= w * h, samples.count >= w * h else { return (samples, 0) }
    var out = samples
    var replaced = 0
    let lock = NSLock()
    samples.withUnsafeBufferPointer { s in variance.withUnsafeBufferPointer { vr in out.withUnsafeMutableBufferPointer { o in
        let op = o.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h - 4) { yy in
            let y = yy + 2
            var n = 0
            for x in 2..<(w - 2) {
                let i = y * w + x
                let v = s[i]
                let nb = [s[i - 2], s[i + 2], s[i - 2 * w], s[i + 2 * w],
                          s[i - 2 * w - 2], s[i - 2 * w + 2], s[i + 2 * w - 2], s[i + 2 * w + 2]]
                let mx = nb.max()!, mn = nb.min()!
                let t = k * vr[i].squareRoot()
                if v - mx > t || mn - v > t {
                    let sorted = nb.sorted()
                    op[i] = 0.5 * (sorted[3] + sorted[4])
                    n += 1
                }
            }
            if n > 0 { lock.lock(); replaced += n; lock.unlock() }
        }
    } } }
    return (out, replaced)
}
