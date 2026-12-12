import XCTest
@testable import Nova_Bloom

final class ExposureHeadroomTests: XCTestCase {
    func testSNRAtOrBelowLowThresholdHasNoHeadroom() {
        for snr in [0.0, 2.0, 3.0] {
            let result = RenderAnalysis.exposureHeadroom(snr: snr, exposedSigma: 0.01, key: 1)
            XCTAssertEqual(result.headroom, 0)
            XCTAssertEqual(result.boost, 0)
            XCTAssertEqual(result.midScale, 0.8)
        }
    }

    func testFullHeadroomAndKeyWeightedBoost() {
        for (key, expectedBoost) in [(Float(1), 1.0), (Float(0.25), 0.5), (Float(0), 0.0)] {
            let result = RenderAnalysis.exposureHeadroom(snr: 4, exposedSigma: 0.02, key: key)
            XCTAssertEqual(result.headroom, 1)
            XCTAssertEqual(result.boost, expectedBoost)
            XCTAssertEqual(result.midScale, 1.45)
        }
    }

    func testHighExposedNoiseRemovesHeadroom() {
        for snr in [0.0, 3.5, 4.0, 10.0] {
            let result = RenderAnalysis.exposureHeadroom(snr: snr, exposedSigma: 0.03, key: 1)
            XCTAssertEqual(result.headroom, 0)
            XCTAssertEqual(result.boost, 0)
            XCTAssertEqual(result.midScale, 0.8)
        }
    }

    func testHeadroomMonotonicityAndOutputBounds() {
        for sigma in stride(from: 0.01, through: 0.04, by: 0.001) {
            var previous = 0.0
            for i in 0...60 {
                let snr = 2.0 + Double(i) * 0.05
                let result = RenderAnalysis.exposureHeadroom(snr: snr, exposedSigma: sigma, key: 1)
                XCTAssertGreaterThanOrEqual(result.headroom, previous)
                previous = result.headroom
                XCTAssertGreaterThanOrEqual(result.headroom, 0)
                XCTAssertLessThanOrEqual(result.headroom, 1)
                XCTAssertGreaterThanOrEqual(result.boost, 0)
                XCTAssertLessThanOrEqual(result.boost, result.headroom)
                XCTAssertGreaterThanOrEqual(result.midScale, 0.8)
                XCTAssertLessThanOrEqual(result.midScale, 1.45)
            }
        }
        for snr in stride(from: 2.0, through: 5.0, by: 0.1) {
            var previous = 1.0
            for i in 0...30 {
                let sigma = 0.01 + Double(i) * 0.001
                let result = RenderAnalysis.exposureHeadroom(snr: snr, exposedSigma: sigma, key: 1)
                XCTAssertLessThanOrEqual(result.headroom, previous)
                previous = result.headroom
            }
        }
    }
}
