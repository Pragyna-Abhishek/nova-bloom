//
//  AppActivity.swift
//  Nova Bloom
//
//  iOS refuses GPU work from a backgrounded app ("Insufficient Permission (to submit GPU work
//  from background)"). Processing waits for the app to be active before submitting GPU work and
//  keeps the screen awake while a burst is processed.
//
//  Exception: while a BGContinuedProcessingTask that was granted the `.gpu` resource is running
//  (iOS 26+, see ProcessingQueue), the system allows GPU work in the background. The queue sets
//  `backgroundGPUAllowed` for the lifetime of such a task and `waitUntilActive()` does not block.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif
import Metal

enum AppActivity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _backgroundGPUAllowed = false

    /// True while a continued-processing background task with GPU permission is running.
    /// Set by ProcessingQueue; read from any thread.
    static var backgroundGPUAllowed: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _backgroundGPUAllowed }
        set { lock.lock(); _backgroundGPUAllowed = newValue; lock.unlock() }
    }

    /// Returns immediately when the app is active (or background GPU work is currently permitted),
    /// otherwise suspends until one of those becomes true or the calling task is cancelled.
    static func waitUntilActive() async {
        #if canImport(UIKit)
        while !Task.isCancelled {
            if backgroundGPUAllowed { return }
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            if active { return }
            // Polling keeps this simple and also picks up `backgroundGPUAllowed` flips; the
            // process is usually suspended while backgrounded anyway, so this costs nothing.
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        #endif
    }

    static func isGPUNotPermitted(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == MTLCommandBufferErrorDomain
            && ns.code == MTLCommandBufferError.Code.notPermitted.rawValue
    }

    @MainActor private static var keepAwakeCount = 0

    /// Reference-counted: every `true` must be balanced by exactly one `false`. The idle timer is
    /// disabled while at least one holder (a BurstProcessingController run, the queue) is active.
    @MainActor
    static func setKeepAwake(_ enabled: Bool) {
        keepAwakeCount = max(0, keepAwakeCount + (enabled ? 1 : -1))
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = keepAwakeCount > 0
        #endif
    }
}
