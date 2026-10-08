//
//  ThermalPolicyTests.swift
//  Nova BloomTests
//
//  The thermal rule for long bursts (never stop on fair, pause on serious, stop only after the cooldown
//  budget is spent) and the metadata/format-survey records.
//

import XCTest
@testable import Nova_Bloom

final class ThermalPolicyTests: XCTestCase {
    private func run(_ levels: [ThermalPolicy.Level], planned: Int = 48, startFrames: Int = 0) -> (actions: [ThermalPolicy.Action], state: ThermalPolicy.State) {
        var state = ThermalPolicy.State()
        var actions: [ThermalPolicy.Action] = []
        for (i, level) in levels.enumerated() {
            let r = ThermalPolicy.decide(level: level, framesCaptured: startFrames + i, plannedFrames: planned, state: state)
            state = r.state
            actions.append(r.action)
        }
        return (actions, state)
    }

    func testNominalAndFairNeverAffectABurst() {
        let r = run(Array(repeating: .fair, count: 60) + Array(repeating: .nominal, count: 10), planned: 75)
        XCTAssertTrue(r.actions.allSatisfy { $0 == .proceed })
        XCTAssertEqual(r.state.cooldownSeconds, 0)
    }

    func testShortBurstsAreNeverTouched() {
        let r = run(Array(repeating: .critical, count: 10), planned: NightExposurePlanner.nightMaxFrames)
        XCTAssertTrue(r.actions.allSatisfy { $0 == .proceed })
    }

    func testSeriousBeforeMinimumFramesIsIgnored() {
        let r = run(Array(repeating: .serious, count: ThermalPolicy.minFramesBeforeStop))
        XCTAssertTrue(r.actions.allSatisfy { $0 == .proceed })
    }

    func testSeriousAfterMinimumPausesThenStopsOnceCooldownBudgetIsSpent() {
        let steps = Int(ThermalPolicy.maxCooldownSeconds / ThermalPolicy.cooldownStep)
        let r = run(Array(repeating: .serious, count: steps + 2), startFrames: 20)
        XCTAssertEqual(Array(r.actions.prefix(steps)), Array(repeating: .cooldown(seconds: ThermalPolicy.cooldownStep), count: steps))
        XCTAssertEqual(r.actions[steps], .stop)
        XCTAssertEqual(r.state.cooldownSeconds, ThermalPolicy.maxCooldownSeconds)
    }

    func testRecoveryToFairResumesWithoutStopping() {
        // The 57CBD2BA case: fair, one serious reading at frame 20, fair again after a pause.
        let r = run([.fair, .serious, .fair, .fair, .serious, .fair], startFrames: 19)
        XCTAssertEqual(r.actions, [.proceed, .cooldown(seconds: 4), .proceed, .proceed, .cooldown(seconds: 4), .proceed])
        XCTAssertEqual(r.state.seriousReadings, 0)
    }

    func testCriticalStopsOnceAFewFramesExist() {
        let early = ThermalPolicy.decide(level: .critical, framesCaptured: 2, plannedFrames: 48, state: .init())
        XCTAssertEqual(early.action, .proceed)
        let later = ThermalPolicy.decide(level: .critical, framesCaptured: 5, plannedFrames: 48, state: .init())
        XCTAssertEqual(later.action, .stop)
    }

    func testLevelMapping() {
        XCTAssertEqual(ThermalPolicy.Level(.nominal), .nominal)
        XCTAssertEqual(ThermalPolicy.Level(.fair), .fair)
        XCTAssertEqual(ThermalPolicy.Level(.serious), .serious)
        XCTAssertEqual(ThermalPolicy.Level(.critical), .critical)
    }

    func testManifestKeepsThermalAndSurveyFieldsAndOldManifestsStillDecode() throws {
        var m = BurstManifest(burstID: UUID(), startedAt: Date(), tripod: true, deviceIdentifier: "iPhone17,1",
                              osVersion: "27.0", appVersion: "1.0 (1)", mode: "bayer-fixed", plannedFrames: 48)
        m.thermalPausedSeconds = 8
        m.endThermalState = "serious"
        m.formatSurvey = [FormatSurveyEntry(camera: "Back Camera", width: 4032, height: 3024, minExposure: 0.00001, maxExposure: 1,
                                            minISO: 54, maxISO: 12096, maxPhotoDimensions: ["4032x3024"], fieldOfView: 69,
                                            binned: false, active: true),
                          FormatSurveyEntry(camera: "Back Camera", width: 1920, height: 1080, minExposure: 0.00001, maxExposure: 0.5,
                                            minISO: 54, maxISO: 6000, maxPhotoDimensions: [], fieldOfView: 69, binned: true, active: false)]
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(m)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let back = try decoder.decode(BurstManifest.self, from: data)
        XCTAssertEqual(back.thermalPausedSeconds, 8)
        XCTAssertEqual(back.endThermalState, "serious")
        XCTAssertEqual(FormatSurveyEntry.longestExposure(back.formatSurvey ?? []), 1)
        XCTAssertNil(FormatSurveyEntry.longestExposure([]))
        // A manifest written before these fields existed decodes with them nil.
        var legacy = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        for key in ["thermalPausedSeconds", "endThermalState", "formatSurvey"] { legacy.removeValue(forKey: key) }
        let old = try decoder.decode(BurstManifest.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.formatSurvey)
        XCTAssertNil(old.endThermalState)
    }
}
