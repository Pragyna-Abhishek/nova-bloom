//
//  BlackLevelTests.swift
//  Nova BloomTests
//
//  Data-derived black pedestal (BlackLevelEstimator) and the denoise-only share of the low-light stage.
//

import XCTest
import Foundation
@testable import Nova_Bloom

final class BlackLevelTests: XCTestCase {

    private struct RNG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    /// Block means (4 positions per block): `floorLevel` + `spread` * u (u uniform 0...1, a faint scene) + tiny noise.
    private func blocks(count: Int = 2000, floorLevel: Double, spread: Double, seed: UInt64 = 1,
                        perPosition: [Double] = [0, 0, 0, 0]) -> [Double] {
        var rng = RNG(state: seed)
        var out = [Double](repeating: 0, count: count * 4)
        for b in 0..<count {
            let u = Double(b) / Double(count - 1)
            for k in 0..<4 { out[b * 4 + k] = floorLevel + perPosition[k] + spread * u + 0.05 * rng.gaussian() }
        }
        return out
    }

    func testPedestalFollowsDataBelowNominalWhenSceneIsStarved() {
        let prior = [Double](repeating: 2114, count: 4)
        let p = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2111, spread: 2), prior: prior)
        for v in p { XCTAssertEqual(v, 2111, accuracy: 0.2, "the lowest blocks of a starved scene are the pedestal") }
        // Noise cannot pull it below the data: a second seed gives the same answer within noise.
        let q = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2111, spread: 2, seed: 9), prior: prior)
        XCTAssertEqual(p[0], q[0], accuracy: 0.15)
    }

    func testPedestalNeverRisesAboveThePriorAndDropIsBounded() {
        let prior = [Double](repeating: 2114, count: 4)
        // Data above the prior: keep the prior.
        let above = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2116, spread: 2), prior: prior)
        XCTAssertEqual(above, prior)
        // Absurdly low data: bounded drop.
        let low = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2050, spread: 2), prior: prior)
        for v in low { XCTAssertEqual(v, 2114 - BlackLevelEstimator.maxDrop, accuracy: 1e-9) }
    }

    func testLitScenesKeepTheirCalibratedLevel() {
        let prior = [2114.15, 2114.18, 2114.18, 2114.73]
        // 60 count spread between dark and bright blocks: the correction is off even though the data sits below.
        let p = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2111, spread: 60), prior: prior)
        XCTAssertEqual(p, prior)
        // In between it blends (monotonic in the spread).
        let mid = BlackLevelEstimator.pedestal(blockMeans: blocks(floorLevel: 2111, spread: 14), prior: prior)
        XCTAssertLessThan(mid[0], prior[0])
        XCTAssertGreaterThan(mid[0], 2111)
    }

    func testEachPositionGetsItsOwnPedestal() {
        let prior = [2114.0, 2114.0, 2114.0, 2114.6]
        let data = blocks(floorLevel: 2111, spread: 2, perPosition: [0, 0.8, 0.8, 1.6])
        let p = BlackLevelEstimator.pedestal(blockMeans: data, prior: prior)
        XCTAssertEqual(p[0], 2111, accuracy: 0.2)
        XCTAssertEqual(p[1], 2111.8, accuracy: 0.2)
        XCTAssertEqual(p[3], 2112.6, accuracy: 0.2)
    }

    func testDecodeUsesTheBurstOverrideOverCalibration() {
        var info = BayerFrameInfo(bufferWidth: 8, bufferHeight: 8, cropX: 0, cropY: 0, activeWidth: 8, activeHeight: 8,
                                  pattern: "BGGR", blackLevel: 2113.5, whiteLevel: 16000, iso: 3200, exposure: 1,
                                  photoTimestamp: 0, asShotNeutral: [1, 1, 1], colorMatrix1: [], colorMatrix2: [],
                                  noiseS: nil, noiseO: nil)
        let plain = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
        XCTAssertEqual(plain.black[0], 2113.5, accuracy: 1e-3)
        info.blackOverride = [2110, 2111, 2112, 2113]   // positions y*2+x: B G / G R
        let over = BayerDecodeParams.make(info: info, calibration: nil, gain: 1)
        // channels (R, G1, G2, B) = positions (3, 2, 1, 0) for BGGR (G1 shares the red row)
        XCTAssertEqual(over.black, [2113, 2112, 2111, 2110])
    }

    // MARK: Denoise-only low-light share

    func testNoiseStrengthOnlyForNoisyExposedScenesOfLowSNR() {
        XCTAssertEqual(LowLight.noiseStrength(exposedSigma: 0.015, snr: 0.5), 0)
        XCTAssertEqual(LowLight.noiseStrength(exposedSigma: 0.05, snr: 4), 0)
        XCTAssertEqual(LowLight.noiseStrength(exposedSigma: 0.05, snr: 0.5), 1)
        let mid = LowLight.noiseStrength(exposedSigma: 0.03, snr: 1)
        XCTAssertGreaterThan(mid, 0); XCTAssertLessThan(mid, 1)
    }

    func testDenoiseOnlyGradeSmoothsWithoutBrighteningAndPureNoiseStaysDark() {
        let w = 160, h = 128
        var rng = RNG(state: 5)
        var img = RGBAImage(width: w, height: h)
        // A faint step (0.02 -> 0.05) under heavy noise (sigma 0.04), every channel equal.
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            let s: Float = x < w / 2 ? 0.02 : 0.05
            for c in 0..<3 { img.data[i + c] = s + 0.04 * Float(rng.gaussian()) }
            img.data[i + 3] = 0.04
        } }
        let out = LowLightCPU.run(img, strength: 1, grade: 0)
        func mean(_ im: RGBAImage, _ x0: Int, _ x1: Int) -> Double {
            var s = 0.0, n = 0.0
            for y in 16..<(h - 16) { for x in x0..<x1 { s += Double(im.data[(y * w + x) * 4 + 1]); n += 1 } }
            return s / n
        }
        func sd(_ im: RGBAImage, _ x0: Int, _ x1: Int) -> Double {
            let m = mean(im, x0, x1); var s = 0.0, n = 0.0
            for y in 16..<(h - 16) { for x in x0..<x1 { let d = Double(im.data[(y * w + x) * 4 + 1]) - m; s += d * d; n += 1 } }
            return (s / n).squareRoot()
        }
        XCTAssertLessThan(sd(out, 16, 64), 0.4 * sd(img, 16, 64), "noise is smoothed")
        XCTAssertEqual(mean(out, 16, 64), mean(img, 16, 64), accuracy: 0.01, "no pedestal removal or boost at grade 0")
        XCTAssertEqual(mean(out, 96, 144), mean(img, 96, 144), accuracy: 0.01)
        XCTAssertGreaterThan(mean(out, 96, 144), mean(out, 16, 64), "the faint step survives")
        // Pure noise: still dark and flat (nothing brightened).
        var flat = RGBAImage(width: w, height: h)
        for i in 0..<(w * h) { for c in 0..<3 { flat.data[i * 4 + c] = 0.04 * Float(rng.gaussian()) }; flat.data[i * 4 + 3] = 0.04 }
        let f = LowLightCPU.run(flat, strength: 1, grade: 0)
        XCTAssertLessThan(abs(mean(f, 16, 144)), 0.01)
    }
}
