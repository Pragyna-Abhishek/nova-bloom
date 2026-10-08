//
//  CameraPreferences.swift
//  Nova Bloom
//
//  "Behave like a camera" settings and logic: process a burst automatically once it is saved, and put
//  the finished photo in the Photos library. Defaults and the auto-process decision are pure so they are
//  unit tested (CameraBehaviorTests); `PhotosExport` is the only part touching PHPhotoLibrary.
//

import Foundation
#if os(iOS)
import Photos
import UIKit
#endif

enum CameraPreferences {
    /// "Process automatically" (Settings): enqueue every saved burst. Default ON.
    static let autoProcessKey = "nb.autoProcess"
    /// "Save to Photos" (Settings): add the finished HEIC to the library. Default ON.
    static let saveToPhotosKey = "nb.saveToPhotos"
    /// Set once the "Photos access is off" notice has been shown.
    static let photosDeniedNoticeKey = "nb.photosDeniedNoticeShown"

    static func autoProcess(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoProcessKey) as? Bool ?? true
    }

    static func saveToPhotos(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: saveToPhotosKey) as? Bool ?? true
    }
}

/// Self-timer before a burst starts, so the tap on the shutter does not shake the phone during the first
/// frames (and does not make Auto stability read the phone as handheld). Diagnostics and calibration
/// bursts never wait.
enum StartDelay: Int, CaseIterable {
    case off = 0, three = 3, ten = 10

    static let key = "nb.startDelaySeconds"
    static let `default`: StartDelay = .three

    var label: String { self == .off ? "Off" : "\(rawValue) s" }

    static func stored(_ defaults: UserDefaults = .standard) -> StartDelay {
        guard let raw = defaults.object(forKey: key) as? Int else { return .default }
        return StartDelay(rawValue: raw) ?? .default
    }

    func save(_ defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.key) }

    /// Seconds to count down for a shutter tap.
    func seconds(diagnostics: Bool) -> Int { diagnostics ? 0 : rawValue }
}

/// What the camera tells the app when a burst has been fully saved.
struct FinishedBurst: Equatable {
    var id: UUID
    var status: BurstStatus
    /// Frames with a saved raw plane.
    var frames: Int
    /// Calibration grid or diagnostics burst (never processed automatically).
    var isDiagnostic: Bool
}

enum AutoProcessPolicy {
    /// Fewest frames worth stacking.
    static let minFrames = 3

    /// Complete bursts, and user-stopped bursts that kept at least `minFrames`, are processed when the
    /// setting is on. Interrupted/capturing bursts, diagnostics and calibration never are.
    static func shouldProcess(enabled: Bool, status: BurstStatus, frames: Int, isDiagnostic: Bool) -> Bool {
        guard enabled, !isDiagnostic, frames >= minFrames else { return false }
        switch status {
        case .complete, .cancelled: return true
        case .capturing, .interrupted: return false
        }
    }

    static func shouldProcess(_ burst: FinishedBurst, enabled: Bool = CameraPreferences.autoProcess()) -> Bool {
        shouldProcess(enabled: enabled, status: burst.status, frames: burst.frames, isDiagnostic: burst.isDiagnostic)
    }
}

extension Notification.Name {
    /// Posted (once per install) when a photo could not be added because Photos access is off.
    static let photosAccessDenied = Notification.Name("nb.photosAccessDenied")
}

#if os(iOS)
enum PhotosExport {
    /// Asks for add-only access the first time the camera is shown, so the prompt does not appear mid-processing.
    @MainActor
    static func requestAuthorizationIfNeeded() {
        guard CameraPreferences.saveToPhotos(),
              PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
    }

    /// Adds the finished image when "Save to Photos" is on. Never throws: a failure must not fail processing.
    /// Returns true when an asset was created.
    @discardableResult
    static func saveIfEnabled(url: URL?) async -> Bool {
        guard CameraPreferences.saveToPhotos(), let url else { return false }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            // Do not raise a permission prompt from a background run.
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            guard active else { return false }
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else {
            await noticeDeniedOnce()
            return false
        }
        do {
            try await PhotoLibrarySaver.save(url: url)
            return true
        } catch {
            NSLog("Save to Photos failed: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private static func noticeDeniedOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: CameraPreferences.photosDeniedNoticeKey) else { return }
        defaults.set(true, forKey: CameraPreferences.photosDeniedNoticeKey)
        NotificationCenter.default.post(name: .photosAccessDenied, object: nil)
    }
}
#endif
