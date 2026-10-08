//
//  ThermalPolicy.swift
//  Nova Bloom
//
//  Pure thermal rule for long (tripod) bursts, evaluated at every frame boundary.
//
//  History: the first rule stopped a burst at the first `serious` reading once 4 frames existed. A phone
//  that had just finished processing the previous burst sits at `fair`, flips to `serious` for a moment
//  and the burst ended at 20 of 48 frames (57CBD2BA). Now:
//    - nominal / fair never affect a burst;
//    - serious before `minFramesBeforeStop` frames is ignored (the burst is short enough to finish);
//    - serious after that pauses the capture for `cooldownStep` s per frame boundary, up to
//      `maxCooldownSeconds` in total, re-reading the state after each pause (it usually drops back to
//      fair), and only then stops, keeping what was captured;
//    - critical stops once `criticalMinFrames` frames exist.
//

import Foundation

enum ThermalPolicy {
    /// Mirrors `ProcessInfo.ThermalState` so the rule is testable without the system state.
    enum Level: Int, Comparable {
        case nominal = 0, fair, serious, critical
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        init(_ state: ProcessInfo.ThermalState) {
            switch state {
            case .nominal: self = .nominal
            case .fair: self = .fair
            case .serious: self = .serious
            case .critical: self = .critical
            @unknown default: self = .serious
            }
        }
    }

    struct State: Equatable {
        /// Seconds spent cooling down in this burst.
        var cooldownSeconds = 0.0
        /// Consecutive boundary readings at serious or worse.
        var seriousReadings = 0
    }

    enum Action: Equatable {
        case proceed
        case cooldown(seconds: Double)
        case stop
    }

    /// Bursts of at most this many planned frames are never touched (they are short).
    static var minPlannedFrames: Int { NightExposurePlanner.nightMaxFrames }
    static let minFramesBeforeStop = 12
    static let criticalMinFrames = 4
    static let cooldownStep = 4.0
    static let maxCooldownSeconds = 24.0

    static func decide(level: Level, framesCaptured: Int, plannedFrames: Int, state: State) -> (action: Action, state: State) {
        var next = state
        guard plannedFrames > minPlannedFrames else { return (.proceed, next) }
        guard level >= .serious else {
            next.seriousReadings = 0
            return (.proceed, next)
        }
        next.seriousReadings += 1
        if level == .critical {
            return (framesCaptured >= criticalMinFrames ? .stop : .proceed, next)
        }
        if framesCaptured < minFramesBeforeStop { return (.proceed, next) }
        if next.cooldownSeconds + cooldownStep <= maxCooldownSeconds {
            next.cooldownSeconds += cooldownStep
            return (.cooldown(seconds: cooldownStep), next)
        }
        return (.stop, next)
    }
}
