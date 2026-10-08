//
//  RenderLowKeyTests.swift
//  Nova BloomTests
//
//  Night look keyed off the merged SNR (RenderAnalysis.lowKey): ramp, noise-capped exposure (hopeless-dark
//  guard), low-key black point, parameter blending, symmetric tint and a noise-only render.
//

import XCTest
@testable import Nova_Bloom

final class RenderLowKeyTests: XCTestCase {
    private struct RNG {
        var state: UInt64
        mutating func uniform() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return (Double(state >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Double { (-2 * log(uniform())).squareRoot() * cos(2 * Double.pi * uniform()) }
    }

    func testLowKeyRampIsMonotonicAndOffForBrightScenes() {
        XCTAssertEqual(RenderAnalysis.lowKey(snr: 0.3), 1)
        XCTAssertEqual(RenderAnalysis.lowKey(snr: 2.9), 0.97, accuracy: 0.03)
        XCTAssertEqual(RenderAnalysis.lowKey(snr: 8), 0)
        XCTAssertEqual(RenderAnalysis.lowKey(snr: 13), 0)
        XCTAssertEqual(RenderAnalysis.lowKey(snr: 1000), 0)
        var prev: Float = 2
        for i in 0...100 {
            let k = RenderAnalysis.lowKey(snr: Double(i) * 0.1)
            XCTAssertLessThanOrEqual(k, prev); prev = k
        }
    }

    func testNoiseCapStopsAmplifyingNoiseOnlyInHopelessScenes() {
        let sigma = 0.0004                                   // raw luma sigma of a 2x2 cell
        let wanted = 1000.0                                  // what the median asks for
        let hopeless = RenderAnalysis.noiseCappedGain(wanted, sigma: sigma, snr: 0.2)
        XCTAssertLessThanOrEqual(hopeless * sigma, RenderAnalysis.maxExposedNoiseSigma * (1 + 1e-9))
        XCTAssertGreaterThan(hopeless, 1)
        // A real lit subject (bright-end SNR high) relaxes the cap to litNoiseSigma: much brighter, still bounded.
        let lit = RenderAnalysis.noiseCappedGain(wanted, sigma: sigma, snr: 0.9, peakSNR: 5)
        XCTAssertGreaterThan(lit, 2 * hopeless)
        XCTAssertLessThanOrEqual(lit * sigma, RenderAnalysis.litNoiseSigma * (1 + 1e-9))
        // Dim but structured (SNR 3): untouched. Bright: untouched.
        XCTAssertEqual(RenderAnalysis.noiseCappedGain(wanted, sigma: sigma, snr: 3), wanted)
        XCTAssertEqual(RenderAnalysis.noiseCappedGain(30, sigma: sigma, snr: 0.2), 30, accuracy: 1e-9, "a gain whose noise is already low is kept")
        // Continuous and monotonic in SNR between the two regimes.
        var prev = 0.0
        for i in 0...40 {
            let g = RenderAnalysis.noiseCappedGain(wanted, sigma: sigma, snr: Double(i) * 0.075)
            XCTAssertGreaterThanOrEqual(g, prev - 1e-9); prev = g
        }
    }

    func testLowKeyBlackPointGoesToBlackOnNoisyDarkFieldsAndIsUnchangedAtZero() {
        var rng = RNG(state: 5)
        var low = FloatPlane(width: 64, height: 64)
        for y in 0..<64 { for x in 0..<64 {
            // top: lit wall (0.05), bottom 40%: dark table (0.012 +- noise)
            low.data[y * 64 + x] = y < 38 ? 0.05 + 0.002 * Float(rng.gaussian()) : 0.012 + 0.003 * Float(rng.gaussian())
        } }
        let plain = TonePlanner.blackPoint(low: low)
        XCTAssertEqual(TonePlanner.blackPoint(low: low, lowKey: 0), plain)
        let key = TonePlanner.blackPoint(low: low, lowKey: 1)
        XCTAssertGreaterThan(key, plain)
        XCTAssertLessThanOrEqual(key, 0.05)
        // After the black point the table (mean 0.012) is near black, the wall is hardly touched.
        XCTAssertLessThan(max(0.012 - key, 0), 0.004)
        XCTAssertGreaterThan(0.05 - key, 0.035)
    }

    func testApplyLowKeyIsIdentityAtZeroAndNightLookAtOne() {
        let base = RenderParams(settings: ProcessingSettings())
        var zero = base; zero.applyLowKey(0)
        XCTAssertEqual(zero.shadowLift, base.shadowLift); XCTAssertEqual(zero.sharpness, base.sharpness)
        XCTAssertEqual(zero.sContrast, base.sContrast); XCTAssertEqual(zero.mlMix, 0); XCTAssertEqual(zero.lowKey, 0)
        var one = base; one.applyLowKey(1)
        XCTAssertEqual(one.shadowLift, 0)
        XCTAssertLessThan(one.sharpness, base.sharpness)
        XCTAssertGreaterThan(one.sContrast, base.sContrast - 1e-6)
        XCTAssertGreaterThan(one.lumaStrength, base.lumaStrength)
        XCTAssertEqual(one.mlMix, RenderParams.lowKeyMLMix)
        var user = RenderParams(settings: { var s = ProcessingSettings(); s.mlDenoise = true; return s }())
        user.applyLowKey(1)
        XCTAssertEqual(user.mlMix, 1, "an explicit mlDenoise stays full ML")
        // The classic stages after a partial ML mix keep part of the luma NLM.
        let partial = LearnedDenoiser.classicParams(after: one, mix: 0.7)
        XCTAssertEqual(partial.lumaStrength, one.lumaStrength * 0.3, accuracy: 1e-6)
        XCTAssertEqual(LearnedDenoiser.classicParams(after: one).lumaStrength, 0)
    }

    func testSingleFrameBaselineIsOffByDefaultButStillSettable() throws {
        XCTAssertFalse(ProcessingSettings().writeSingleFrameBaseline)
        var s = ProcessingSettings(); s.writeSingleFrameBaseline = true
        let back = try JSONDecoder().decode(ProcessingSettings.self, from: JSONEncoder().encode(s))
        XCTAssertTrue(back.writeSingleFrameBaseline)
        XCTAssertFalse(try JSONDecoder().decode(ProcessingSettings.self, from: Data("{}".utf8)).writeSingleFrameBaseline)
    }

    // MARK: White balance tint

    private func quad(_ w: Int, _ h: Int, rgb: (Int, Int) -> (Float, Float, Float)) -> QuadImage {
        var rng = RNG(state: 3)
        var s = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let v = rgb(x, y), q = (y & 1) * 2 + (x & 1)    // BGGR: B at 0, R at 3
            s[y * w + x] = (q == 3 ? v.0 : q == 0 ? v.2 : v.1) + 0.0004 * Float(rng.gaussian())
        } }
        return RenderAnalysis.quad(samples: s, variance: [Float](repeating: 0.0004 * 0.0004, count: w * h), width: w, height: h, pattern: "BGGR")!
    }

    func testGreenExcessWallIsCorrectedSymmetricallyAndNeutralWallIsNot() {
        let asShot = [0.486, 1.0, 0.390]
        func scene(_ r: Float, _ b: Float) -> QuadImage {
            quad(512, 384) { x, y in
                let l = 0.05 + 0.2 * Float((x / 32 + y / 32) % 5) / 4
                return (Float(asShot[0]) * r * l, l, Float(asShot[2]) * b * l)
            }
        }
        let neutral = RenderAnalysis.whiteBalance(scene(1, 1), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertEqual(neutral.neutral[0], asShot[0], accuracy: 0.01 * asShot[0])
        // 2% green excess is inside the dead zone.
        let slight = RenderAnalysis.whiteBalance(scene(0.98, 0.98), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertEqual(slight.logCorrection[0], slight.logCorrection[1], accuracy: 0.011)
        // 18% green excess: both gains up, bounded.
        let green = RenderAnalysis.whiteBalance(scene(0.82, 0.82), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertLessThan(green.neutral[0] / asShot[0], 0.93)
        XCTAssertLessThan(green.neutral[2] / asShot[2], 0.93)
        XCTAssertGreaterThanOrEqual(green.neutral[0] / asShot[0], 1 / 1.15 - 1e-6)
        // Warm lamp wall (R up, B down) never reads as a green wall.
        let golden = RenderAnalysis.whiteBalance(scene(1.3, 0.7), offsets: [0, 0, 0], asShot: asShot)
        XCTAssertGreaterThanOrEqual(golden.neutral[2] / asShot[2], 1 / 1.15 - 1e-6)
        XCTAssertGreaterThan(golden.neutral[0], asShot[0])
    }

    // MARK: Hopeless dark scene

    func testPeakSNRSeparatesALitSubjectFromNoise() {
        let w = 512, h = 384
        func q(lit: Bool) -> QuadImage {
            var rng = RNG(state: 9)
            let sg: Float = 0.0004
            var s = [Float](repeating: 0, count: w * h)
            for y in 0..<h { for x in 0..<w {
                // a lamp-lit patch of 0.6 sigma per pixel: invisible per pixel, clear after block averaging
                let signal: Float = lit && x > 128 && x < 384 && y > 96 && y < 288 ? 0.6 * sg : 0
                s[y * w + x] = signal + sg * Float(rng.gaussian())
            } }
            return RenderAnalysis.quad(samples: s, variance: [Float](repeating: sg * sg, count: w * h), width: w, height: h, pattern: "RGGB")!
        }
        let m = DNGColor.cameraToP3(neutral: [1, 1, 1], cm1: [], cm2: []).matrix.m
        let noise = LowLight.peakSNR(q(lit: false), offsets: [0, 0, 0], neutral: [1, 1, 1], matrix: m)
        let subject = LowLight.peakSNR(q(lit: true), offsets: [0, 0, 0], neutral: [1, 1, 1], matrix: m)
        print("[lowkey] peakSNR noise \(noise), lit \(subject)")
        XCTAssertLessThan(noise, RenderAnalysis.peakLo)
        XCTAssertGreaterThan(subject, RenderAnalysis.peakHi * 0.2)
        XCTAssertGreaterThan(subject, 3 * noise)
    }

    func testMagentaBiasIsLowKeyOnlyAndSmall() {
        XCTAssertGreaterThan(RenderAnalysis.lowKeyMagentaBias, 0)
        XCTAssertLessThanOrEqual(RenderAnalysis.lowKeyMagentaBias, 0.06)
    }

    func testNoiseOnlyBurstRendersDarkAndNeutralNotNeonSnow() {
        let w = 256, h = 192, sigma: Float = 0.0004
        var rng = RNG(state: 11)
        // No photons: zero-mean read noise around the black level (the pedestal is uncertain by a fraction of sigma).
        var samples = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) { samples[i] = -0.2 * sigma + sigma * Float(rng.gaussian()) }
        let variance = [Float](repeating: sigma * sigma, count: w * h)
        let settings = ProcessingSettings()
        guard let plan = RenderAnalysis.plan(samples: samples, variance: variance, width: w, height: h, pattern: "BGGR",
                                             asShotNeutral: [0.486, 1, 0.39], colorMatrix1: [], colorMatrix2: [], settings: settings)
        else { return XCTFail("no plan") }
        XCTAssertEqual(plan.lowKey, 1)
        XCTAssertLessThanOrEqual(plan.noiseSigma, RenderAnalysis.maxExposedNoiseSigma * 1.001, "noise is never amplified past the cap")
        var params = RenderParams(settings: settings)
        params.lowLight = plan.lowLight
        params.chromaNoise = plan.chromaNoise * (1 - params.lowLight)
        params.applyLowKey(plan.lowKey)
        let images = RenderPipelineCPU.render(samples: samples, variance: variance, plan: plan, params: params)
        var sum = [0.0, 0.0, 0.0], bright = 0
        let n = w * h
        for i in 0..<n {
            for c in 0..<3 { sum[c] += Double(images.tone.pointer[i * 4 + c]) / 65535 }
            if images.tone.pointer[i * 4 + 1] > UInt16(0.5 * 65535) { bright += 1 }
        }
        let m = sum.map { $0 / Double(n) }
        print("[lowkey] noise-only render: mean RGB \(m), bright fraction \(Double(bright) / Double(n)), gain \(plan.exposureGain)")
        XCTAssertLessThan(m.max()!, 0.25, "dark frame stays dark")
        XCTAssertLessThan(m.max()! - m.min()!, 0.04, "no coloured (green) snow")
        XCTAssertLessThan(Double(bright) / Double(n), 0.01)
    }
}
