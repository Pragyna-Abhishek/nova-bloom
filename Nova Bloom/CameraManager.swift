//
//  CameraManager.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import Foundation
import AVFoundation
import UIKit
import CoreData
import CoreMotion
import ImageIO

enum CameraManagerError: LocalizedError { 
    case authorizationDenied
    case noCameraAvailable
    case sessionNotRunning
    case captureStalled
    case saveStalled(frames: Int)
    case insufficientStorage(needed: Int64, available: Int64)
    case busy(String)

    var errorDescription: String? {
        switch self {
        case .busy(let message):
            return message
        case .insufficientStorage(let needed, let available):
            return "Not enough storage for a burst: \(DiskBudget.format(available)) free, about \(DiskBudget.format(needed)) needed. Delete raw frames or old bursts in the gallery."
        case .captureStalled:
            return "The camera stopped delivering frames at these exposure settings. Try a lower Max ISO."
        case .saveStalled(let frames):
            return "Saving the last burst stalled; \(frames) frame(s) could not be written and were skipped. The rest was kept."
        case .authorizationDenied:
            return "Camera access is required to capture photos."
        case .noCameraAvailable:
            return "No compatible back camera is available on this device."
        case .sessionNotRunning:
            return "The capture session is not running."
        }
    }
}

private struct MotionSample: Codable {
    let timestamp: TimeInterval
    let attitude: [Double]
    let rotationRate: [Double]
    let userAcceleration: [Double]
}

enum CaptureRole: String, Codable, CaseIterable, Identifiable {
    case highlight
    case anchor
    case long
    case highISO
    /// Short "protect highlights" frame appended at the end of a night burst (-3 EV via shutter).
    case short

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .highlight: return "Highlight"
        case .anchor: return "Anchor"
        case .long: return "Long"
        case .highISO: return "High ISO"
        case .short: return "Short (highlights)"
        }
    }
}

private struct FrameCapturePlan {
    var evBias: Double
    var iso: Double
    var shutter: Double
    var role: CaptureRole

    func snapshot(index: Int) -> FramePlanSnapshot {
        FramePlanSnapshot(index: index, evBias: evBias, iso: iso, shutter: shutter, role: role)
    }
}

private struct FramePlanSnapshot: Codable {
    let index: Int
    let evBias: Double
    let iso: Double
    let shutter: Double
    let role: CaptureRole
}

struct CustomExposureEntry: Identifiable, Codable {
    var id: UUID = UUID()
    var role: CaptureRole = .long
    var frameCount: Int = 1
    var evBias: Double = 0
    var iso: Double = 800
    var shutter: Double = 0.05
}

final class CameraManager: NSObject, ObservableObject {
    @Published var isSessionRunning = false
    @Published var lastError: Error?
    /// Shown as an alert when a burst is refused for lack of disk space.
    @Published var storageAlert: String?
    /// Why a start request (shutter, countdown end, calibration) was refused; shown as an alert. Main thread.
    @Published var startNotice: String?
    @Published var latestPreviewImage: UIImage?
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    /// Frame count; with the auto night plan this is the maximum number of long frames.
    @Published var burstCount = 16
    @Published var highlightFrameCount = 1
    @Published var highlightExposureBias: Double = 0
    @Published var tryRaw = true
    @Published var baseExposureBias: Double = -2.0
    @Published var exposureStepPerFrame: Double = -0.1
    @Published var chunkDelay: TimeInterval = 0.0
    @Published var manualISOEnabled = false
    @Published var manualISOValue: Double = 400
    @Published var manualShutterEnabled = false
    @Published var manualShutterSeconds: Double = 0.05
    @Published var anchorFrameRatio: Double = 0.85
    @Published var anchorShutterSeconds: Double = 1.0 / 30.0
    @Published var anchorISOValue: Double = 800
    @Published var longExposureShutterSeconds: Double = 0.4
    @Published var longExposureISOValue: Double = 1200
    @Published var highISOFrameCount: Int = 0
    @Published var highISOValue: Double = 2400
    @Published var useCustomPlan = false
    @Published var customPlanEntries: [CustomExposureEntry] = []
    @Published private(set) var darkFrameCapturedAt: Date?
    @Published private(set) var darkFrameFileName: String?
    @Published var exposureWarning: String?
    /// Auto = tripod-style plan when the gyro says the phone is still; Tripod / Handheld force the choice.
    @Published var stabilityMode: StabilityMode = StabilityMode(rawValue: UserDefaults.standard.string(forKey: "nb.stabilityMode") ?? "") ?? .auto {
        didSet { UserDefaults.standard.set(stabilityMode.rawValue, forKey: "nb.stabilityMode") }
    }
    /// Total exposure budget for tripod night bursts (24/48/60 s of 1 s frames). Default Long.
    @Published var tripodLength: TripodLength = TripodLength(rawValue: UserDefaults.standard.integer(forKey: "nb.tripodLength")) ?? .long {
        didSet { UserDefaults.standard.set(tripodLength.rawValue, forKey: "nb.tripodLength") }
    }
    /// Frame cap of the current night plan (30 handheld; 30/60/75 tripod), for Settings.
    @Published private(set) var nightPlanFrameCap: Int = NightExposurePlanner.nightMaxFrames
    /// Night-plan ISO ceiling when photon-starved: 3200, 6400 or 0 (device max). Normal ceiling stays 3200.
    @Published var maxISOSetting: Int = {
        let v = UserDefaults.standard.integer(forKey: "nb.maxISOSetting")
        return UserDefaults.standard.object(forKey: "nb.maxISOSetting") != nil && [3200, 6400, 0].contains(v) ? v : 3200
    }() {
        didSet { UserDefaults.standard.set(maxISOSetting, forKey: "nb.maxISOSetting") }
    }
    /// Chooses shutter/ISO from the camera's own metering (long shutter on a tripod) instead of the fixed anchor values.
    @Published var autoNightPlan = true
    @Published private(set) var autoPlanDescription: String?
    /// Night HDR: append short -3 EV frames at the end of the burst so clipped highlights can be filled.
    @Published var protectHighlights = false
    /// Experimental: capture the fixed-exposure sequence as Apple ProRAW DNGs (no .cfa sidecars;
    /// processing falls back to the single-frame path). Only offered when `proRAWSupported`.
    @Published var captureProRAW = false {
        didSet {
            guard captureProRAW != oldValue else { return }
            let enable = captureProRAW
            sessionQueue.async { self.setAppleProRAWEnabled(enable) }
        }
    }
    @Published private(set) var proRAWSupported = false
    /// Armed from Settings (not persisted): the next shutter press takes a diagnostics burst, then it disarms.
    /// ContentView shows a badge while armed; `completionNotice` confirms the saved burst.
    @Published var diagnosticsMode = false
    @Published var completionNotice: String?
    @Published var startDelay: StartDelay = StartDelay.stored() {
        didSet { startDelay.save() }
    }
    /// Seconds left of the self-timer before a burst starts, nil when no countdown runs. Main thread.
    @Published private(set) var countdown: Int?
    private var countdownToken = 0
    /// Called on the main queue once a burst is fully saved (files, manifest, Core Data): the hook for
    /// processing automatically after capture (ContentView wires it to ProcessingQueue).
    var onBurstFinished: ((FinishedBurst) -> Void)?
    @Published var sceneName = ""
    @Published private(set) var isBursting = false
    /// True from the moment capture ends until the burst's frame saves are done (or given up on): the shutter
    /// is not red any more but a new burst has to wait (the burst state is single-instance). Bounded by
    /// `SaveWatchdog.stallLimit`.
    @Published private(set) var isSavingBurst = false
    @Published private(set) var calibrationSummary: String?
    @Published private(set) var burstProgress = ""
    @Published private(set) var lastManifestSummary: String?
    var photoOutputAvailableRawTypesDescription: String {
        let types = photoOutput.availableRawPhotoPixelFormatTypes
        if types.isEmpty { return "None" }
        return types.map { String($0) }.joined(separator: ", ")
    }

    // Public read-only context
    let context: NSManagedObjectContext
    var currentContext: NSManagedObjectContext { context }

    private let sessionQueue = DispatchQueue(label: "camera.session.queue")
    private let session = AVCaptureSession()
    private var photoOutput = AVCapturePhotoOutput()
    private var videoDeviceInput: AVCaptureDeviceInput?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isSessionConfigured = false
    private var isCapturingBurst = false
    /// Which burst async callbacks belong to (see BurstOwnership). sessionQueue.
    private var ownership = BurstOwnership()
    /// Last lens position seen while autofocus was settled, and when (systemUptime). meterLock.
    private var lastSettledLens: Float?
    private var lastSettledLensAt = 0.0
    private var plannedFrames: [FrameCapturePlan] = []
    private var pendingCaptureIDs: [Int64: PendingCapture] = [:]
    private var nextSequenceIndex = 0
    private var activeBurstObjectID: NSManagedObjectID?
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "motion.logger.queue"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var motionSamples: [MotionSample] = []
    private var isCapturingDarkFrame = false
    private var currentDarkFrameURL: URL?
    private var manifest: BurstManifest?
    private var burstDirectory: URL?
    private var burstStartTime: Date?
    private var lastPhotoTimestamp: Double?
    /// Saves of the burst in progress; replaced at the start of every burst. sessionQueue.
    private var saves = SaveTracker()
    /// Incremented per burst: a save finishing after its burst was finalized must not touch the next one.
    private var burstGeneration = 0
    private var recordsByIndex: [Int: CaptureFrameRecord] = [:]
    /// Watchdog state (sessionQueue): consecutive frames that never completed, frames delivered.
    private var stalledFrames = 0
    private var framesReceived = 0
    private var lockedFocus = false
    private var calibrationPlan: [FrameCapturePlan]?
    private var manifestNote: String?
    private var manifestNightPlan: NightPlanRecord?
    private var burstIsProRAW = false
    /// Why the running burst is ending early (BurstEndReason), nil for a full run. sessionQueue.
    private var stopReason: String?
    /// Set once finishBurstIfNeeded has committed to finishing, so it runs once. sessionQueue.
    private var isFinishing = false
    /// Frames whose capture was started / resolved (delivered or skipped by the watchdog). sessionQueue.
    private var framesResolved = 0
    private var saveFailures = 0
    private var motionStrikes = 0
    private var motionCheckedIndex = -1
    /// ThermalPolicy bookkeeping of the running burst, and the thermal state read when it stopped. sessionQueue.
    private var thermalPolicyState = ThermalPolicy.State()
    private var thermalPausedSeconds = 0.0
    private var thermalAtStop: String?
    private var burstPlannedTripod = false
    private var shortenedFromFrames: Int?
    private var freeBytesAtStart: Int64?
    /// Each queued save holds the Bayer plane, the DNG and the decoded mosaic (~70 MB): two at a time, at
    /// most four waiting, then the capture pauses instead of letting the backlog grow until the app is killed.
    private static let maxPendingSaves = 4
    private var saveQueue = CameraManager.makeSaveQueue()
    private static func makeSaveQueue() -> OperationQueue {
        let queue = OperationQueue()
        queue.name = "camera.save.queue"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        return queue
    }

    // Preview metering (video data output, ~2 fps) and gyro shake, shared across queues under `meterLock`.
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "camera.video.meter.queue", qos: .utility)
    private let meterLock = NSLock()
    private var latestPreviewStats: PreviewLumaStats?
    private var lastPreviewMeasureTime: TimeInterval = 0
    private var lastPlanRefreshTime: TimeInterval = 0
    private var meteringPaused = false
    private var gyroSamples: [(t: TimeInterval, w2: Double)] = []
    private var gyroStartedAt: TimeInterval?
    // Exposure settling / wrong-exposure recapture (sessionQueue), reset per burst.
    private var settleByIndex: [Int: ExposureSettleInfo] = [:]
    private var recapturesByIndex: [Int: Int] = [:]
    private var burstRecaptures = 0
    private var recapturingIDs: Set<Int64> = []
    private var discardedFrames: [DiscardedFrameRecord] = []
    /// How long the last burst start waited for gyro samples (night plan record).
    private var gyroWaitSeconds: Double?
    private static let previewMeasureInterval = 0.5
    private static let planRefreshInterval = 2.0

    var maxSupportedExposureSeconds: Double {
        videoDeviceInput?.device.activeFormat.maxExposureDuration.seconds ?? 1.0
    }

    init(context: NSManagedObjectContext) {
        self.context = context
        super.init()
        requestAuthorizationIfNeeded()
    }

    private func requestAuthorizationIfNeeded() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async {
                self.authorizationStatus = .authorized
            }
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.authorizationStatus = granted ? .authorized : .denied
                    if granted {
                        self.configureSession()
                    } else {
                        self.lastError = CameraManagerError.authorizationDenied
                    }
                }
            }
        default:
            DispatchQueue.main.async {
                self.authorizationStatus = .denied
                self.lastError = CameraManagerError.authorizationDenied
            }
        }
    }

    // MARK: - Session configuration
    private func configureSession() {
        sessionQueue.async {
            guard !self.isSessionConfigured else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            var configurationSucceeded = true

            defer {
                self.session.commitConfiguration()
                if configurationSucceeded {
                    self.isSessionConfigured = true
                    self.startSession()
                }
            }

            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
                configurationSucceeded = false
                DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable }
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.videoDeviceInput = input
                } else {
                    configurationSucceeded = false
                    DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable }
                    return
                }
            } catch {
                configurationSucceeded = false
                DispatchQueue.main.async { self.lastError = error }
                return
            }

            let photoOutput = AVCapturePhotoOutput()
            photoOutput.isHighResolutionCaptureEnabled = true
            photoOutput.isDepthDataDeliveryEnabled = false
            photoOutput.isLivePhotoCaptureEnabled = false

            guard self.session.canAddOutput(photoOutput) else {
                configurationSucceeded = false
                DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable }
                return
            }

            self.session.addOutput(photoOutput)
            self.photoOutput = photoOutput
            let proRAW = DeviceCapabilities.supportsAppleProRAW(output: photoOutput)
            DispatchQueue.main.async {
                self.proRAWSupported = proRAW
                if !proRAW { self.captureProRAW = false }
            }

            // Cheap preview metering stream: 8-bit luma is all we read, late frames are dropped,
            // and the delegate only measures every `previewMeasureInterval` seconds.
            self.videoOutput.alwaysDiscardsLateVideoFrames = true
            let formats = self.videoOutput.availableVideoPixelFormatTypes
            let preferred = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            if let format = preferred.first(where: { formats.contains($0) }) {
                self.videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
            }
            if self.session.canAddOutput(self.videoOutput) {
                self.session.addOutput(self.videoOutput)
                self.videoOutput.setSampleBufferDelegate(self, queue: self.videoQueue)
            }
        }
    }

    /// Enabling ProRAW reconfigures the output; only done when the user turns the mode on.
    private func setAppleProRAWEnabled(_ enabled: Bool) {
        guard isSessionConfigured, photoOutput.isAppleProRAWSupported,
              photoOutput.isAppleProRAWEnabled != enabled, !isCapturingBurst else { return }
        session.beginConfiguration()
        photoOutput.isAppleProRAWEnabled = enabled
        session.commitConfiguration()
    }

    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        sessionQueue.async {
            if self.previewLayer == nil {
                self.previewLayer = layer
                layer.session = self.session
                layer.videoGravity = .resizeAspectFill
            }
        }
    }

    func startSession() {
        sessionQueue.async {
            guard self.isSessionConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
            self.startGyroMonitoring()
            DispatchQueue.main.async { self.isSessionRunning = true }
        }
    }

    func stopSession() {
        sessionQueue.async {
            guard self.session.isRunning else { return }
            self.session.stopRunning()
            self.stopGyroMonitoring()
            DispatchQueue.main.async { self.cancelCountdown() }
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    // MARK: - Shutter / self-timer
    /// The shutter button. Main thread. Tapping during a countdown cancels it (nothing is created); a burst
    /// in progress is stopped by the UI via `stopBurst()`. The night plan and still detection run when the
    /// countdown ends (inside `captureBurst`), so the tap itself cannot read as hand shake.
    func shutterPressed() {
        if countdown != nil { cancelCountdown(); return }
        guard !isBursting else { return }
        guard !isSavingBurst else {
            startNotice = BurstStartDecision.busySaving
            return
        }
        sessionQueue.async { self.ensureGyroRunning() }   // the countdown collects the samples the plan needs
        let seconds = startDelay.seconds(diagnostics: diagnosticsMode)
        guard seconds > 0 else { captureBurst(); return }
        countdownToken += 1
        let token = countdownToken
        countdown = seconds
        tickCountdown(token: token)
    }

    func cancelCountdown() {
        countdownToken += 1
        countdown = nil
    }

    /// Every tick re-arms itself unconditionally, so the countdown always reaches the start (or is cancelled):
    /// it cannot leave the shutter stuck.
    private func tickCountdown(token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, token == self.countdownToken, let left = self.countdown else { return }
            if left <= 1 {
                self.countdown = nil
                self.captureBurst()
            } else {
                self.countdown = left - 1
                self.tickCountdown(token: token)
            }
        }
    }

    // MARK: - Capture burst
    func captureBurst() {
        sessionQueue.async {
            self.startBurstWhenGyroReady {
                // A refused start must not leave a calibration plan behind for the next, ordinary burst
                // (but must not clear the plan of a calibration that is running).
                if !self.startBurst(), !self.isCapturingBurst { self.calibrationPlan = nil }
            }
        }
    }

    /// Starts a burst; false when it was refused or could not be prepared (the user is told why where the
    /// reason is not already shown). sessionQueue.
    private func startBurst() -> Bool {
        DispatchQueue.main.async { self.exposureWarning = nil }
        let decision = BurstStartDecision.decide(isCapturing: isCapturingBurst, isFinishing: isFinishing,
                                                 stopRequested: stopReason != nil)
        if case .refuse(let message) = decision {
            DispatchQueue.main.async { self.startNotice = message }
            return false
        }
        guard isSessionRunning else {
            DispatchQueue.main.async { self.lastError = CameraManagerError.sessionNotRunning; self.startNotice = CameraManagerError.sessionNotRunning.errorDescription }
            return false
        }
        guard photoOutput.connection(with: .video) != nil else {
            DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable; self.startNotice = CameraManagerError.noCameraAvailable.errorDescription }
            return false
        }

        let frameCount = calibrationPlan?.count ?? max(1, min(burstCount, 100))
        guard prepareBurstSession(totalFrames: frameCount) else { return false }

        isCapturingBurst = true
        let token = ownership.begin()
        setMeteringPaused(true)
        DispatchQueue.main.async { self.isBursting = true; self.burstProgress = "Preparing" }
        pendingCaptureIDs.removeAll()
        nextSequenceIndex = 0
        lockFocusAndWhiteBalance(token: token) { [weak self] in
            self?.sessionQueue.async { self?.captureNextPhoto(token: token) }
        }
        return true
    }

    /// Stops a running burst cleanly: the frame in flight finishes and is saved, captured frames are kept,
    /// the manifest is marked cancelled and auto modes come back. A burst with no frame yet is discarded.
    func stopBurst() {
        sessionQueue.async {
            let decision = BurstStopDecision.decide(isCapturing: self.isCapturingBurst, isFinishing: self.isFinishing,
                                                    stopRequested: self.stopReason != nil,
                                                    isCalibration: self.calibrationPlan != nil)
            switch decision {
            case .ignore:
                return
            case .discard:
                // A partial calibration grid is useless: drop it.
                self.cancelCurrentBurst()
                DispatchQueue.main.async { self.calibrationSummary = "Calibration cancelled" }
            case .endEarly:
                self.endBurstEarly(reason: BurstEndReason.user, message: "Stopping…")
            case .force:
                // Second tap while the frame in flight has not arrived: stop waiting for it. A burst without
                // any delivered frame is discarded, otherwise what was captured is finished and kept.
                if self.framesReceived == 0 {
                    self.cancelCurrentBurst()
                } else {
                    self.framesResolved += self.pendingCaptureIDs.count
                    self.pendingCaptureIDs.removeAll()
                    self.nextSequenceIndex = self.plannedFrames.count
                    self.finishBurstIfNeeded()
                }
            }
        }
    }

    /// Truncates the plan to the frames already started and finishes once the in-flight frame (if any) is
    /// delivered. Call on sessionQueue.
    private func endBurstEarly(reason: String, message: String) {
        guard isCapturingBurst, stopReason == nil else { return }
        stopReason = reason
        plannedFrames = Array(plannedFrames.prefix(nextSequenceIndex))
        DispatchQueue.main.async { self.burstProgress = message }
        if framesResolved >= nextSequenceIndex { finishBurstIfNeeded() }
    }

    /// Lens-covered calibration: a grid of ISO x shutter dark frames, analysed into NoiseCalibration.
    func captureCalibration() {
        sessionQueue.async {
            if self.isCapturingBurst {
                DispatchQueue.main.async { self.startNotice = BurstStartDecision.busyCapturing }
                return
            }
            guard let device = self.videoDeviceInput?.device else { return }
            let minISO = Double(device.activeFormat.minISO)
            let maxISO = Double(device.activeFormat.maxISO)
            let isos = [minISO, 100, 200, 400, 800, 1600, 3200, maxISO]
                .map { max(minISO, min(maxISO, $0)) }
            var unique: [Double] = []
            for iso in isos where !unique.contains(where: { abs($0 - iso) < 1 }) { unique.append(iso) }
            // 1 s matches the still/tripod night plan: the black pedestal shifts by ~2 counts between
            // 1/4 s and 1 s at ISO 3200, which is as large as the signal in a very dark scene.
            let shutters = [1.0 / 30.0, 0.25, 1.0]
            var plan: [FrameCapturePlan] = []
            for iso in unique {
                for shutter in shutters {
                    let plan1 = FrameCapturePlan(evBias: 0, iso: iso, shutter: self.clampShutter(shutter), role: .anchor)
                    plan.append(plan1)
                    plan.append(plan1)
                }
            }
            self.calibrationPlan = plan
            DispatchQueue.main.async { self.calibrationSummary = "Calibrating… keep the lens covered" }
            if !self.startBurst() {
                self.calibrationPlan = nil
                DispatchQueue.main.async { self.calibrationSummary = nil }
            }
        }
    }

    func captureDarkFrame() {
        sessionQueue.async {
            guard self.isSessionRunning,
                  !self.isCapturingBurst,
                  !self.isCapturingDarkFrame else { return }
            self.isCapturingDarkFrame = true
            let settings = self.makePhotoSettings()
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    private func prepareBurstSession(totalFrames requestedFrames: Int) -> Bool {
        plannedFrames = makeExposurePlan(frameCount: requestedFrames)
        guard !plannedFrames.isEmpty else { return false }
        // Disk space: shorten the plan to what fits (keeping DiskBudget.reserveBytes free) or refuse.
        shortenedFromFrames = nil
        freeBytesAtStart = DiskBudget.availableBytes()
        if let available = DiskBudget.availableBytes() {
            switch DiskBudget.decide(planned: plannedFrames.count, available: available,
                                     allowShortening: calibrationPlan == nil) {
            case .proceed:
                break
            case .shortened(let frames, let planned):
                shortenedFromFrames = planned
                plannedFrames = Array(plannedFrames.prefix(frames))
                let note = "Low storage (\(DiskBudget.format(available)) free): capturing \(frames) of \(planned) frames."
                DispatchQueue.main.async { self.exposureWarning = note }
            case .insufficient(let needed, let have):
                DispatchQueue.main.async {
                    self.storageAlert = CameraManagerError.insufficientStorage(needed: needed, available: have).errorDescription
                }
                return false
            }
        }
        // The auto night plan chooses its own frame count (requestedFrames is then a maximum).
        let totalFrames = plannedFrames.count
        burstIsProRAW = calibrationPlan == nil && captureProRAW && tryRaw && photoOutput.isAppleProRAWEnabled
            && photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let proRAW = burstIsProRAW
        let shortCount = plannedFrames.filter { $0.role == .short }.count

        let caps = DeviceCapabilities.current
        let burstID = UUID()
        let dir = FrameStore.burstDirectory(id: burstID)
        guard FrameStore.ensureDirectory(dir) else {
            DispatchQueue.main.async { self.lastError = CocoaError(.fileWriteUnknown) }
            return false
        }

        var didCreate = false
        let tripod = manifestNightPlan?.tripod ?? (stabilityMode == .tripod)
        let diagnostics = diagnosticsMode
        context.performAndWait {
            let burst = BurstSession(context: context)
            burst.id = burstID
            burst.timestamp = Date()
            burst.deviceModel = caps.hardwareIdentifier
            let family = proRAW ? "proraw-fixed" : "bayer-fixed"
            burst.captureMode = calibrationPlan != nil ? "calibration" : diagnostics ? "diagnostics" : (tripod ? "\(family)-tripod" : "\(family)-handheld")
            burst.totalFrames = Int32(totalFrames)
            burst.highlightFrames = 0
            burst.highlightExposureBias = 0
            burst.manualISO = plannedFrames.first?.iso ?? 0
            burst.manualShutter = plannedFrames.first?.shutter ?? 0
            burst.darkFrameURL = currentDarkFrameURL.map { FrameStore.relativePath(for: $0) }
            let planSnapshots = plannedFrames.enumerated().map { index, plan in
                plan.snapshot(index: index)
            }
            if let data = try? JSONEncoder().encode(planSnapshots) {
                burst.exposurePlan = String(data: data, encoding: .utf8)
            }
            do {
                try context.save()
                self.activeBurstObjectID = burst.objectID
                didCreate = true
            } catch {
                DispatchQueue.main.async { self.lastError = error }
            }
        }
        guard didCreate else { return false }
        FrameStore.beginCapturing(burstID: burstID)

        var m = BurstManifest(burstID: burstID,
                              startedAt: Date(),
                              tripod: tripod,
                              deviceIdentifier: caps.hardwareIdentifier,
                              osVersion: caps.osVersion,
                              appVersion: caps.appVersion,
                              mode: calibrationPlan != nil ? "calibration" : diagnostics ? "diagnostics" : (proRAW ? "proraw-fixed" : "bayer-fixed"),
                              plannedFrames: totalFrames)
        m.diagnostics = diagnostics
        if diagnostics || calibrationPlan != nil { m.formatSurvey = DeviceCapabilities.formatSurvey() }
        m.exposureNote = manifestNote
        m.nightPlan = manifestNightPlan
        m.proRAW = proRAW ? true : nil
        m.shortFrames = shortCount > 0 ? shortCount : nil
        manifestNote = nil
        manifestNightPlan = nil
        if let device = videoDeviceInput?.device {
            m.activeFormat = DeviceCapabilities.activeFormatInfo(device: device, output: photoOutput)
        }
        m.status = BurstStatus.capturing.rawValue
        m.shortenedFromFrames = shortenedFromFrames
        m.freeBytesAtStart = freeBytesAtStart
        manifest = m
        burstDirectory = dir
        burstStartTime = Date()
        lastPhotoTimestamp = nil
        recordsByIndex.removeAll()
        settleByIndex.removeAll()
        recapturesByIndex.removeAll()
        burstRecaptures = 0
        recapturingIDs.removeAll()
        discardedFrames.removeAll()
        stalledFrames = 0
        framesReceived = 0
        framesResolved = 0
        saves = SaveTracker()
        burstGeneration += 1
        saveFailures = 0
        motionStrikes = 0
        motionCheckedIndex = -1
        thermalPolicyState = ThermalPolicy.State()
        thermalPausedSeconds = 0
        thermalAtStop = nil
        stopReason = nil
        isFinishing = false
        burstPlannedTripod = tripod
        // The manifest exists from the first moment, so a burst the app dies in is still described.
        CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json"))
        startMotionLogging()
        return true
    }

    /// Fixed-exposure Bayer burst: every frame uses the same shutter/ISO. The EV-bias
    /// ladder is gone (exposureTargetBias has no effect in custom exposure mode).
    /// The custom plan editor remains as an expert mode.
    private func makeExposurePlan(frameCount: Int) -> [FrameCapturePlan] {
        if let calibrationPlan { return calibrationPlan }
        guard frameCount > 0 else { return [] }

        if useCustomPlan, !customPlanEntries.isEmpty {
            var frames: [FrameCapturePlan] = []
            for entry in customPlanEntries {
                let count = max(1, entry.frameCount)
                let plan = FrameCapturePlan(evBias: entry.evBias,
                                            iso: entry.iso,
                                            shutter: entry.shutter,
                                            role: entry.role)
                for _ in 0..<count {
                    frames.append(plan)
                    if frames.count == frameCount { break }
                }
                if frames.count == frameCount { break }
            }
            while frames.count < frameCount {
                frames.append(frames.last ?? FrameCapturePlan(evBias: 0, iso: anchorISOValue,
                                                              shutter: anchorShutterSeconds, role: .anchor))
            }
            return frames
        }

        if autoNightPlan, !manualISOEnabled, !manualShutterEnabled, let night = computeNightPlan(maxFrames: frameCount) {
            let text = NightExposurePlanner.summary(night)
            DispatchQueue.main.async { self.autoPlanDescription = text }
            manifestNote = text
            manifestNightPlan = night.record
            manifestNightPlan?.gyroWaitSeconds = gyroWaitSeconds
            manifestNightPlan?.gyroAvailable = night.record.gyroRMS != nil
            DispatchQueue.main.async { self.exposureWarning = nil }
            let long = FrameCapturePlan(evBias: 0, iso: night.iso, shutter: night.shutter, role: .long)
            var frames = Array(repeating: long, count: night.longFrames)
            // Short frames go last so reference selection (sharpest of the first 3) picks a long frame.
            if night.shortFrames > 0 {
                let ev = log2((night.shortISO * night.shortShutter) / (night.iso * night.shutter))
                let short = FrameCapturePlan(evBias: ev, iso: night.shortISO, shutter: night.shortShutter, role: .short)
                frames += Array(repeating: short, count: night.shortFrames)
            }
            return Array(frames.prefix(100))
        }
        let iso = clampISO(manualISOEnabled ? manualISOValue : anchorISOValue)
        let shutter = clampShutter(manualShutterEnabled ? manualShutterSeconds : anchorShutterSeconds)
        updateExposureWarning(requested: manualShutterEnabled ? manualShutterSeconds : anchorShutterSeconds,
                              clamped: shutter)
        let plan = FrameCapturePlan(evBias: 0, iso: iso, shutter: shutter, role: .anchor)
        return Array(repeating: plan, count: frameCount)
    }

    /// Night plan from the device's metering (see NightExposurePlanner): the converged AE, or the
    /// preview-luma measurement when the AE is pinned at max ISO; tripod spends the frame exposure on
    /// the longest shutter, handheld caps the shutter from gyro shake. Call on the session queue.
    private func computeNightPlan(maxFrames: Int) -> NightExposurePlanner.Plan? {
        guard let device = videoDeviceInput?.device else { return nil }
        let format = device.activeFormat
        let limits = NightExposurePlanner.Limits(minISO: Double(format.minISO),
                                                 maxISO: Double(format.maxISO),
                                                 minShutter: format.minExposureDuration.seconds,
                                                 maxShutter: format.maxExposureDuration.seconds,
                                                 aeMaxShutter: device.activeMaxExposureDuration.seconds)
        meterLock.lock()
        let preview = latestPreviewStats
        meterLock.unlock()
        // The frame cap depends on whether the plan will be tripod-style, which needs the same still check
        // the planner makes.
        let gyro = currentGyroRMS()
        var probe = NightExposurePlanner.Input(meteredISO: 1, meteredShutter: 1, limits: limits, preview: nil,
                                               now: 0, stability: stabilityMode, gyroRMS: gyro,
                                               maxFrames: 1, protectHighlights: false)
        probe.tripodLength = tripodLength
        let nightFrameCap = NightExposurePlanner.frameCap(tripod: NightExposurePlanner.isStill(probe).still,
                                                          tripodLength: tripodLength)
        let input = NightExposurePlanner.Input(meteredISO: Double(device.iso),
                                               meteredShutter: device.exposureDuration.seconds,
                                               limits: limits,
                                               preview: preview,
                                               now: ProcessInfo.processInfo.systemUptime,
                                               stability: stabilityMode,
                                               gyroRMS: gyro,
                                               maxFrames: max(1, min(max(maxFrames, nightFrameCap), 100)),
                                               protectHighlights: protectHighlights,
                                               tripodLength: tripodLength,
                                               // No escalation past 3200: on the 16 Pro the analog gain tops
                                               // out near ISO 430 (DNG BaselineExposure carries the rest), so
                                               // higher ISO gives identical raw data, and ISO 12096 at 1 s
                                               // stalled the capture. `maxISOSetting` is kept but unused.
                                               isoCeilingSetting: NightExposurePlanner.isoCeilingNormal)
        return NightExposurePlanner.plan(input)
    }

    /// Recomputes the night plan summary for display without capturing (Settings / camera overlay).
    func refreshNightPlan() {
        sessionQueue.async {
            self.ensureGyroRunning()
            guard !self.isCapturingBurst, self.autoNightPlan,
                  !self.manualISOEnabled, !self.manualShutterEnabled, !self.useCustomPlan else { return }
            guard let plan = self.computeNightPlan(maxFrames: self.burstCount) else { return }
            let text = NightExposurePlanner.summary(plan)
            let cap = max(self.burstCount, NightExposurePlanner.frameCap(
                tripod: plan.record.tripod, tripodLength: self.tripodLength))
            DispatchQueue.main.async {
                if self.nightPlanFrameCap != cap { self.nightPlanFrameCap = cap }
                if self.autoPlanDescription != text { self.autoPlanDescription = text }
            }
        }
    }

    // MARK: Gyro shake (for the handheld shutter cap)
    private func startGyroMonitoring() {
        guard motionManager.isGyroAvailable, !motionManager.isGyroActive else { return }
        gyroStartedAt = ProcessInfo.processInfo.systemUptime
        motionManager.gyroUpdateInterval = 1.0 / 30.0
        motionManager.startGyroUpdates(to: motionQueue) { [weak self] data, _ in
            guard let self, let r = data?.rotationRate else { return }
            let t = data?.timestamp ?? ProcessInfo.processInfo.systemUptime
            self.meterLock.lock()
            self.gyroSamples.append((t, r.x * r.x + r.y * r.y + r.z * r.z))
            if let first = self.gyroSamples.first, t - first.t > 2.0 {
                self.gyroSamples.removeAll { t - $0.t > 1.5 }
            }
            self.meterLock.unlock()
        }
    }

    private func stopGyroMonitoring() {
        if motionManager.isGyroActive { motionManager.stopGyroUpdates() }
        meterLock.lock()
        gyroSamples.removeAll()
        meterLock.unlock()
    }

    /// RMS angular rate (rad/s) over the second before the last 0.3 s, nil when there is no recent
    /// gyro data (`GyroWindow.rms`). The newest 0.3 s is skipped so the jolt of tapping the shutter doesn't
    /// make a phone resting on a surface look handheld.
    private func currentGyroRMS() -> Double? {
        meterLock.lock()
        defer { meterLock.unlock() }
        return GyroWindow.rms(samples: gyroSamples, now: ProcessInfo.processInfo.systemUptime)
    }

    /// Restarts the gyro stream when it is not running or has delivered nothing for 1.5 s. The shake estimate
    /// must exist at plan time: 765DACD2 was planned handheld (no samples) on a phone lying still. Called
    /// when the shutter is pressed (so the countdown collects samples), before planning, after a burst and
    /// from the periodic plan refresh. Any queue.
    private func ensureGyroRunning() {
        guard motionManager.isGyroAvailable else { return }
        let now = ProcessInfo.processInfo.systemUptime
        meterLock.lock()
        let age = gyroSamples.last.map { now - $0.t }
        let since = gyroStartedAt.map { now - $0 }
        meterLock.unlock()
        if GyroWindow.needsRestart(isActive: motionManager.isGyroActive, sampleAge: age, secondsSinceStart: since) {
            NSLog("CameraManager: gyro restarted (active %d, newest sample %@ s old)",
                  motionManager.isGyroActive ? 1 : 0, age.map { String(format: "%.1f", $0) } ?? "none")
            if motionManager.isGyroActive { motionManager.stopGyroUpdates() }
            startGyroMonitoring()
        }
    }

    /// Waits (up to `GyroWindow.maxWait`) for a shake estimate before an Auto-stability night plan, instead of
    /// planning handheld for lack of samples. Runs on sessionQueue; `begin` then starts the burst.
    private func startBurstWhenGyroReady(began: Date? = nil, begin: @escaping () -> Void) {
        let usesGyro = !isCapturingBurst && calibrationPlan == nil && autoNightPlan && stabilityMode == .auto
            && !manualISOEnabled && !manualShutterEnabled && !useCustomPlan
        guard usesGyro else { gyroWaitSeconds = nil; begin(); return }
        ensureGyroRunning()
        let start = began ?? Date()
        let waited = Date().timeIntervalSince(start)
        switch GyroWindow.readiness(haveEstimate: currentGyroRMS() != nil, waited: waited) {
        case .ready, .giveUp:
            gyroWaitSeconds = waited
            begin()
        case .wait:
            sessionQueue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.startBurstWhenGyroReady(began: start, begin: begin)
            }
        }
    }

    // MARK: Focus / white balance locks
    /// `completion` runs at most once, on whatever queue the device calls back on, and may run for a burst that
    /// has been stopped meanwhile: callers must re-check ownership (captureNextPhoto(token:) does).
    private func lockFocusAndWhiteBalance(token: Int, completion: @escaping () -> Void) {
        guard let device = videoDeviceInput?.device else { completion(); return }
        do {
            try device.lockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
            completion()
            return
        }

        // White balance: lock at the currently converged gains and record them.
        if device.isWhiteBalanceModeSupported(.locked) {
            let gains = device.deviceWhiteBalanceGains
            let maxGain = device.maxWhiteBalanceGain
            let clamped = AVCaptureDevice.WhiteBalanceGains(
                redGain: max(1, min(maxGain, gains.redGain)),
                greenGain: max(1, min(maxGain, gains.greenGain)),
                blueGain: max(1, min(maxGain, gains.blueGain)))
            device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
            manifest?.whiteBalanceGains = [Double(clamped.redGain), Double(clamped.greenGain), Double(clamped.blueGain)]
        }

        // Focus: lock where autofocus settled. If the lens is still hunting (dark scene, or continuous AF just
        // restarted after a stopped burst) the position read now is arbitrary: prefer the last position seen
        // while settled in this session. The old fallback of 1.0 (the far end) was wrong for the indoor scenes
        // seen so far, which settle around 0.54-0.62.
        meterLock.lock()
        let settled = lastSettledLens
        let settledAge = settled == nil ? nil : ProcessInfo.processInfo.systemUptime - lastSettledLensAt
        meterLock.unlock()
        let choice = FocusLockChoice.decide(isAdjusting: device.isAdjustingFocus, lastSettled: settled, settledAge: settledAge)
        let position: Float = choice == .lastSettled ? (settled ?? device.lensPosition) : device.lensPosition
        if device.isLockingFocusWithCustomLensPositionSupported {
            lockedFocus = true
            manifest?.focusLensPosition = Double(position)
            manifest?.focusConverged = choice == .current
            manifest?.focusSource = choice.source
            let done = Self.once(after: 2, on: sessionQueue, completion)
            device.setFocusModeLocked(lensPosition: position) { _ in done() }
            device.unlockForConfiguration()
        } else {
            device.unlockForConfiguration()
            completion()
        }
    }

    private func restoreAutoModes() {
        guard let device = videoDeviceInput?.device else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
        }
        lockedFocus = false
    }

    // MARK: Sequencing (sessionQueue)
    /// Sequential fixed-exposure capture: set exposure, wait for the completion handler,
    /// capture, verify, then immediately capture the next frame.
    private func captureNextPhoto(token: Int) {
        guard ownership.owns(token) else { return }
        guard nextSequenceIndex < plannedFrames.count else {
            finishBurstIfNeeded()
            return
        }

        let sequenceIndex = nextSequenceIndex
        let plan = plannedFrames[sequenceIndex]
        nextSequenceIndex += 1
        let remaining = plannedFrames[sequenceIndex...].reduce(0.0) { $0 + $1.shutter }
        let text = Self.progressText(frame: sequenceIndex + 1, of: plannedFrames.count, remainingSeconds: remaining)
        DispatchQueue.main.async { self.burstProgress = text }

        settleExposure(plan: plan, token: token, index: sequenceIndex, attempt: 0, began: Date())
    }

    /// The device-side exposure a plan entry will actually get (clamped to the active format).
    private func expectedExposure(for plan: FrameCapturePlan) -> (iso: Double, shutter: Double) {
        (clampISO(plan.iso), clampShutter(plan.shutter))
    }

    /// Applies the frame's exposure and takes the photo only once the device reports it (ExposureSettle).
    /// The completion handler is not guaranteed to fire (seen at max ISO + 1 s) and can be late when the
    /// preview AE sits at a long exposure, so it carries a deadline scaled by the exposure in force; at the
    /// deadline (or on completion) the device's iso/duration are read back and the exposure is set again
    /// when they do not match. The first frame of 765DACD2 was captured at the preview's 1 s / ISO 12500
    /// because the old fixed 2.4 s deadline expired and the photo was taken regardless.
    private func settleExposure(plan: FrameCapturePlan, token: Int, index: Int, attempt: Int, began: Date) {
        guard ownership.owns(token) else { return }
        let expected = expectedExposure(for: plan)
        let current = videoDeviceInput?.device.exposureDuration.seconds ?? 0
        let deadline = ExposureSettle.deadline(requestedShutter: expected.shutter, currentShutter: current)
        applyExposure(plan: plan, completion: Self.once(after: deadline, on: sessionQueue) { [weak self] in
            guard let self else { return }
            self.sessionQueue.async {
                // The exposure of a burst stopped meanwhile may complete late: it must not take a photo
                // for (or start a second chain in) the burst that runs now.
                guard self.ownership.owns(token) else { return }
                let device = self.videoDeviceInput?.device
                let ok = ExposureSettle.matches(requestedISO: expected.iso, requestedShutter: expected.shutter,
                                                actualISO: device.map { Double($0.iso) },
                                                actualShutter: device?.exposureDuration.seconds)
                let outcome = ExposureSettle.afterApply(deviceMatches: ok, attempt: attempt)
                if outcome == .reapply {
                    NSLog("CameraManager: frame %d exposure not in effect (device %.0f / %.4f s, wanted %.0f / %.4f s): applying again",
                          index, Double(device?.iso ?? 0), device?.exposureDuration.seconds ?? 0, expected.iso, expected.shutter)
                    self.settleExposure(plan: plan, token: token, index: index, attempt: attempt + 1, began: began)
                    return
                }
                self.settleByIndex[index] = ExposureSettleInfo(seconds: Date().timeIntervalSince(began),
                                                               attempts: attempt + 1, verified: ok)
                let settings = self.makePhotoSettings(allowProRAW: self.burstIsProRAW)
                let id = settings.uniqueID
                self.pendingCaptureIDs[id] = PendingCapture(token: token, index: index)
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                self.armCaptureWatchdog(id: id, token: token, seconds: plan.shutter + Self.captureWatchdogSlack)
            }
        })
    }

    /// "Frame 12/48 · 36 s left" (remaining = shutters of this and the following frames).
    static func progressText(frame: Int, of total: Int, remainingSeconds: Double) -> String {
        "Frame \(frame)/\(total) · \(Int(remainingSeconds.rounded(.up))) s left"
    }

    /// Seconds beyond the shutter to wait for a frame's delegate callbacks before skipping it.
    private static let captureWatchdogSlack = 15.0
    /// Consecutive stalled frames after which the burst is ended with what it has.
    private static let maxStalledFrames = 2

    /// Skips a frame whose capture never completes; after `maxStalledFrames` in a row the burst ends
    /// (keeping captured frames) instead of hanging with the shutter button stuck.
    private func armCaptureWatchdog(id: Int64, token: Int, seconds: Double) {
        sessionQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.ownership.owns(token),
                  self.pendingCaptureIDs.removeValue(forKey: id) != nil else { return }
            self.stalledFrames += 1
            self.framesResolved += 1
            DispatchQueue.main.async { self.burstProgress = "Frame timed out" }
            if self.stalledFrames >= Self.maxStalledFrames {
                self.nextSequenceIndex = self.plannedFrames.count
                if self.stopReason == nil { self.stopReason = BurstEndReason.stalled }
                if self.framesReceived == 0 {
                    self.cancelCurrentBurst()
                    DispatchQueue.main.async { self.lastError = CameraManagerError.captureStalled }
                    return
                }
            }
            if self.pendingCaptureIDs.isEmpty {
                if self.nextSequenceIndex >= self.plannedFrames.count {
                    self.finishBurstIfNeeded()
                } else {
                    self.scheduleNextCapture(token: token)
                }
            }
        }
    }

    /// Wraps `body` so it runs exactly once: on the first call, or after `seconds` if never called.
    private static func once(after seconds: Double, on queue: DispatchQueue,
                             _ body: @escaping () -> Void) -> () -> Void {
        let lock = NSLock()
        var fired = false
        let fire = {
            lock.lock()
            let first = !fired
            fired = true
            lock.unlock()
            if first { body() }
        }
        queue.asyncAfter(deadline: .now() + seconds) { fire() }
        return fire
    }

    private func scheduleNextCapture(token: Int) {
        guard ownership.owns(token), !isFinishing else { return }
        // Saves are slower than the capture cadence on a 1 s burst: wait for the backlog to drain rather
        // than hold dozens of 70 MB buffers in memory.
        if saves.pending >= Self.maxPendingSaves, nextSequenceIndex < plannedFrames.count {
            if SaveWatchdog.isStalled(pending: saves.pending, secondsSinceProgress: saves.secondsSinceProgress()) {
                // A save hung: waiting longer would hold the burst (and the shutter) forever. Keep what is saved.
                NSLog("CameraManager: saves stalled while waiting to capture frame %d; ending burst", nextSequenceIndex)
                endBurstEarly(reason: BurstEndReason.saveStalled, message: "Saving stalled: ending burst")
                return
            }
            sessionQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.scheduleNextCapture(token: token) }
            return
        }
        if nextSequenceIndex < plannedFrames.count, pendingCaptureIDs.isEmpty {
            let level = ThermalPolicy.Level(ProcessInfo.processInfo.thermalState)
            let decision = ThermalPolicy.decide(level: level, framesCaptured: framesReceived,
                                                plannedFrames: plannedFrames.count, state: thermalPolicyState)
            thermalPolicyState = decision.state
            thermalPausedSeconds = decision.state.cooldownSeconds
            switch decision.action {
            case .proceed:
                break
            case .cooldown(let seconds):
                NSLog("CameraManager: thermal state %@ after %d frames: cooling down %.0f s", String(describing: level), framesReceived, seconds)
                DispatchQueue.main.async { self.burstProgress = "Device warm: cooling down…" }
                sessionQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.scheduleNextCapture(token: token) }
                return
            case .stop:
                thermalAtStop = CaptureDiagnostics.thermalDescription(ProcessInfo.processInfo.thermalState)
                endBurstEarly(reason: BurstEndReason.thermal, message: "Device hot: ending burst early")
                if isFinishing || !isCapturingBurst { return }
            }
        }
        if nextSequenceIndex < plannedFrames.count, pendingCaptureIDs.isEmpty,
           motionCheckedIndex != nextSequenceIndex {
            motionCheckedIndex = nextSequenceIndex
            if let reason = earlyEndReason() {
                endBurstEarly(reason: reason.0, message: reason.1)
                if isFinishing || !isCapturingBurst { return }
            }
        }
        if chunkDelay > 0 {
            sessionQueue.asyncAfter(deadline: .now() + chunkDelay) { [weak self] in
                self?.captureNextPhoto(token: token)
            }
        } else {
            captureNextPhoto(token: token)
        }
    }

    /// Per-frame-boundary reasons to stop keeping what was captured: the phone being picked up during a tripod plan in Auto stability, or the disk filling up.
    private func earlyEndReason() -> (String, String)? {
        if framesReceived >= 1, DiskBudget.shouldStopBurst(available: DiskBudget.availableBytes()) {
            return (BurstEndReason.storage, "Storage almost full: ending burst early")
        }
        if framesReceived >= 1, calibrationPlan == nil {
            let moving = NightExposurePlanner.isMovingDuringTripodBurst(stability: stabilityMode,
                                                                        plannedTripod: burstPlannedTripod,
                                                                        gyroRMS: currentGyroRMS())
            let decision = NightExposurePlanner.motionStopDecision(strikes: motionStrikes, moving: moving)
            motionStrikes = decision.strikes
            if decision.stop { return (BurstEndReason.motion, "Phone moved: ending burst early") }
        }
        return nil
    }

    private func finishBurstIfNeeded() {
        guard isCapturingBurst, !isFinishing,
              nextSequenceIndex >= plannedFrames.count,
              pendingCaptureIDs.isEmpty else { return }
        // Stopped before a single frame arrived: nothing to keep.
        if framesReceived == 0, stopReason != nil {
            cancelCurrentBurst()
            return
        }
        isFinishing = true

        let burstID = activeBurstObjectID
        let motionPayload = stopMotionLogging()
        ensureGyroRunning()   // the next burst's plan needs shake samples right away
        // Capture is over: give the camera back at once (live auto exposure, shutter released). Only the
        // frame writes still run; the burst stays registered in FrameStore until they are done.
        restoreAutoModes()
        setMeteringPaused(false)
        DispatchQueue.main.async {
            self.isBursting = false
            self.isSavingBurst = true
            self.burstProgress = "Saving…"
        }
        // Wait for all background file writes before finalizing, but never forever.
        whenSavesSettled(saves) { [weak self] drained in
            guard let self else { return }
            let wasCalibration = self.calibrationPlan != nil
            let dir = self.burstDirectory
            let framesCaptured = max(self.recordsByIndex.count, 0)
            let uuid = self.manifest?.burstID
            let isDiagnostic = wasCalibration || (self.manifest?.diagnostics ?? false)
            let usableFrames = self.recordsByIndex.values.filter { $0.errorDescription == nil && $0.pixelBuffer.available }.count
            let status: BurstStatus = self.stopReason == BurstEndReason.user ? .cancelled : .complete
            if !drained {
                if self.stopReason == nil || self.stopReason == BurstEndReason.stalled { self.stopReason = BurstEndReason.saveStalled }
                DispatchQueue.main.async { self.lastError = CameraManagerError.saveStalled(frames: max(self.nextSequenceIndex - framesCaptured, 1)) }
            }
            self.writeManifest(status: status, motion: motionPayload)
            if wasCalibration {
                self.calibrationPlan = nil
                var text = "Calibration failed: no Bayer planes captured"
                if let dir, let calibration = NoiseCalibration.build(fromBurstAt: dir) {
                    calibration.save()
                    text = "Calibrated \(calibration.entries.count) ISOs, \(calibration.hotPixels.count) hot pixels"
                }
                DispatchQueue.main.async { self.calibrationSummary = text }
            }
            self.context.performAndWait {
                do {
                    if let burstID,
                       let burst = try? self.context.existingObject(with: burstID) as? BurstSession {
                        burst.totalFrames = Int32(framesCaptured)
                        if let motionPayload { burst.motionLog = motionPayload }
                    }
                    try self.context.save()
                } catch {
                    DispatchQueue.main.async { self.lastError = error }
                }
            }
            self.isCapturingBurst = false
            self.ownership.end()
            self.isFinishing = false
            self.stopReason = nil
            self.plannedFrames.removeAll()
            self.nextSequenceIndex = 0
            self.activeBurstObjectID = nil
            self.manifest = nil
            // All frame files, sidecars, the manifest and the Core Data rows are written: processing may start.
            if let uuid { FrameStore.endCapturing(burstID: uuid) }
            DispatchQueue.main.async {
                self.isBursting = false
                self.isSavingBurst = false
                self.burstProgress = ""
                if isDiagnostic, !wasCalibration, usableFrames > 0 {
                    // One-shot: confirm it was saved and disarm, so the next ordinary photo is not
                    // silently another (unprocessed) diagnostics burst.
                    self.completionNotice = DiagnosticsArming.savedMessage(frames: usableFrames, status: status)
                    self.diagnosticsMode = false
                }
                if let uuid {
                    self.onBurstFinished?(FinishedBurst(id: uuid, status: status, frames: usableFrames,
                                                        isDiagnostic: isDiagnostic))
                }
            }
        }
    }

    /// Runs `body` exactly once on sessionQueue: with `true` when every save of `tracker` has finished, or
    /// with `false` when none has made progress for `SaveWatchdog.stallLimit` (a save hung). In the stalled
    /// case the save queue is replaced so the hung operations cannot block the next burst's saves.
    private func whenSavesSettled(_ tracker: SaveTracker, _ body: @escaping (_ drained: Bool) -> Void) {
        final class Flag { var done = false }
        let flag = Flag()
        tracker.group.notify(queue: sessionQueue) {
            guard !flag.done else { return }
            flag.done = true
            body(true)
        }
        func poll() {
            sessionQueue.asyncAfter(deadline: .now() + SaveWatchdog.checkInterval) { [weak self] in
                guard let self, !flag.done else { return }
                if SaveWatchdog.isStalled(pending: tracker.pending, secondsSinceProgress: tracker.secondsSinceProgress()) {
                    flag.done = true
                    NSLog("CameraManager: %d frame save(s) made no progress for %.0f s; finalizing the burst without them",
                          tracker.pending, tracker.secondsSinceProgress())
                    if tracker === self.saves {   // no newer burst owns the queue yet
                        self.saveFailures += tracker.pending
                        self.saveQueue.cancelAllOperations()
                        self.saveQueue = Self.makeSaveQueue()
                        self.burstGeneration += 1   // a late save must not write into the next burst's state
                    }
                    body(false)
                } else {
                    poll()
                }
            }
        }
        poll()
    }

    /// Rewrites manifest.json (atomically) from the burst state: called at the start, after every saved
    /// frame (`final` false: status capturing) and when the burst finishes. sessionQueue.
    private func writeManifest(status: BurstStatus, motion: String? = nil) {
        guard var m = manifest, let dir = burstDirectory else { return }
        let final = status != .capturing
        m.frames = recordsByIndex.values.sorted { $0.index < $1.index }
        m.status = status.rawValue
        m.endReason = stopReason
        m.updatedAt = Date()
        m.saveFailures = saveFailures > 0 ? saveFailures : nil
        m.thermalPausedSeconds = thermalPausedSeconds > 0 ? thermalPausedSeconds : nil
        m.endThermalState = thermalAtStop
        m.discardedFrames = discardedFrames.isEmpty ? nil : discardedFrames
        let started = min(nextSequenceIndex, m.plannedFrames)
        m.failedFrames = final ? max(0, started - m.frames.count) + m.frames.filter { $0.errorDescription != nil }.count : 0
        m.mismatchedFrames = m.frames.filter { !$0.exposureMatchesRequest }.count
        m.captureDurationSeconds = Date().timeIntervalSince(burstStartTime ?? m.startedAt)
        let intervals = m.frames.compactMap { $0.intervalFromPrevious }
        m.meanFrameInterval = intervals.isEmpty ? nil : intervals.reduce(0, +) / Double(intervals.count)
        CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json"))
        guard final else { return }
        if let motion, let data = motion.data(using: .utf8) {
            try? data.write(to: dir.appendingPathComponent("motion.json"), options: .atomic)
        }

        let pixelOK = m.frames.filter { $0.pixelBuffer.available }.count
        var summary = String(format: "%d/%d frames, %.1fs total", m.frames.count, m.plannedFrames, m.captureDurationSeconds)
        if let mean = m.meanFrameInterval { summary += String(format: ", %.2fs/frame", mean) }
        summary += ", Bayer buffer \(pixelOK)/\(m.frames.count)"
        if m.mismatchedFrames > 0 { summary += ", \(m.mismatchedFrames) exposure mismatches" }
        if let reason = m.endReason { summary += ", ended early (\(reason))" }
        let text = summary
        DispatchQueue.main.async { self.lastManifestSummary = text }
    }

    private func cancelCurrentBurst() {
        _ = stopMotionLogging()
        let burstID = activeBurstObjectID
        let dir = burstDirectory
        let uuid = manifest?.burstID
        isCapturingBurst = false
        ownership.end()
        isFinishing = false
        stopReason = nil
        setMeteringPaused(false)
        plannedFrames.removeAll()
        pendingCaptureIDs.removeAll()
        nextSequenceIndex = 0
        activeBurstObjectID = nil
        manifest = nil
        burstDirectory = nil
        calibrationPlan = nil
        restoreAutoModes()
        DispatchQueue.main.async { self.exposureWarning = nil; self.isBursting = false; self.isSavingBurst = false; self.burstProgress = "" }
        // The burst state is already released (a new burst may start); the folder is removed once its saves
        // have drained or been given up on.
        whenSavesSettled(saves) { [weak self] _ in
            guard let self else { return }
            if let dir { try? FileManager.default.removeItem(at: dir) }
            if let uuid { FrameStore.endCapturing(burstID: uuid) }
            if let burstID {
                self.context.performAndWait {
                    if let burst = try? self.context.existingObject(with: burstID) as? BurstSession {
                        self.context.delete(burst)
                        try? self.context.save()
                    }
                }
            }
        }
    }

    private func makePhotoSettings(allowProRAW: Bool = false) -> AVCapturePhotoSettings {
        // Prefer a plain Bayer RAW format. ProRAW is already demosaiced and partly processed,
        // so it is only used by the experimental ProRAW burst mode.
        let rawTypes = photoOutput.availableRawPhotoPixelFormatTypes
        let bayerType = rawTypes.first { !AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let proRAWType = rawTypes.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let settings: AVCapturePhotoSettings
        if tryRaw, allowProRAW, let rawType = proRAWType {
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: nil)
            // Ask for the least multi-frame processing so each DNG is one fixed exposure.
            settings.photoQualityPrioritization = .speed
        } else if tryRaw, let rawType = bayerType {
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawType, processedFormat: nil)
        } else {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        }
        configureCommonSettings(settings)
        return settings
    }

    private func configureCommonSettings(_ settings: AVCapturePhotoSettings) {
        settings.isHighResolutionPhotoEnabled = true
        settings.flashMode = .off
        if settings.isAutoStillImageStabilizationEnabled {
            settings.isAutoStillImageStabilizationEnabled = false
        }
        if settings.isAutoDualCameraFusionEnabled {
            settings.isAutoDualCameraFusionEnabled = false
        }
    }

    /// Sets custom exposure and calls `completion` once the device reports it has been applied.
    private func applyExposure(plan: FrameCapturePlan, completion: @escaping () -> Void) {
        guard let device = videoDeviceInput?.device else { completion(); return }
        let iso = Float(clampISO(plan.iso))
        let duration = CMTimeMakeWithSeconds(clampShutter(plan.shutter), preferredTimescale: 1_000_000_000)

        // Skip the round-trip when the device already sits at the requested exposure. The device
        // quantizes ISO (3200 reads back as 3198.46), so compare relatively; re-applying the same
        // exposure costs a few frame times (~1 s per frame at 1/4 s).
        if device.exposureMode == .custom,
           abs(device.iso - iso) < max(0.5, iso * 0.01),
           abs(device.exposureDuration.seconds - duration.seconds) < duration.seconds * 0.005 {
            completion()
            return
        }
        do {
            try device.lockForConfiguration()
            device.setExposureModeCustom(duration: duration, iso: iso) { _ in completion() }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
            completion()
        }
    }

    private func updateExposureWarning(requested: Double, clamped: Double) {
        guard abs(clamped - requested) > 0.0005 else {
            DispatchQueue.main.async { self.exposureWarning = nil }
            return
        }
        let warning = String(format: "Requested %.2fs shutter, but device max is %.2fs.", requested, clamped)
        DispatchQueue.main.async { self.exposureWarning = warning }
    }

    private func clampISO(_ value: Double) -> Double {
        guard let device = videoDeviceInput?.device else { return value }
        let minISO = Double(device.activeFormat.minISO)
        let maxISO = Double(device.activeFormat.maxISO)
        return max(minISO, min(maxISO, value))
    }

    private func clampShutter(_ value: Double) -> Double {
        guard let device = videoDeviceInput?.device else { return value }
        let minSeconds = device.activeFormat.minExposureDuration.seconds
        let maxSeconds = device.activeFormat.maxExposureDuration.seconds
        return max(minSeconds, min(maxSeconds, value))
    }

    private func startMotionLogging() {
        guard motionManager.isDeviceMotionAvailable else {
            motionSamples.removeAll()
            return
        }
        motionSamples.removeAll()
        motionManager.deviceMotionUpdateInterval = 1.0 / 100.0
        motionManager.startDeviceMotionUpdates(to: motionQueue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let attitude = motion.attitude.quaternion
            let sample = MotionSample(
                timestamp: motion.timestamp,
                attitude: [attitude.x, attitude.y, attitude.z, attitude.w],
                rotationRate: [motion.rotationRate.x, motion.rotationRate.y, motion.rotationRate.z],
                userAcceleration: [motion.userAcceleration.x, motion.userAcceleration.y, motion.userAcceleration.z]
            )
            self.sessionQueue.async {
                self.motionSamples.append(sample)
            }
        }
    }

    private func stopMotionLogging() -> String? {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        guard !motionSamples.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(motionSamples) else {
            motionSamples.removeAll()
            return nil
        }
        motionSamples.removeAll()
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Save photo data
    private func saveFrame(dngData: Data,
                           cfa: Data?,
                           record: CaptureFrameRecord,
                           evBias: Double,
                           burstID: NSManagedObjectID,
                           burstDir: URL,
                           burstUUID: UUID,
                           generation: Int) {
        let base = FrameStore.frameBaseName(index: record.index)
        let ext = record.isProRAW || record.dngFile != nil ? "dng" : "jpg"
        let fileURL = burstDir.appendingPathComponent("\(base).\(ext)")
        let saveStart = ProcessInfo.processInfo.systemUptime
        do {
            try dngData.write(to: fileURL, options: .atomic)
            var rec = record
            if let cfa, !cfa.isEmpty {
                // The DNG is the buffer >> 2, so DNG + the 2 dropped bits rebuild the plane exactly
                // (~12.8 MB per frame instead of 35). Only when the DNG proves this frame (every tile in
                // an optimised build, a rotating sample in Debug); else the plain plane is stored.
                let verification = RawFrameCodec.capturePolicy(frameIndex: rec.index)
                if ext == "dng", let w = rec.pixelBuffer.width, let h = rec.pixelBuffer.height,
                   let residual = RawFrameCodec.makeResidual(plane: cfa, width: w, height: h,
                                                             bitDepth: rec.pixelBuffer.bitDepth, dng: dngData,
                                                             verification: verification) {
                    let lsbURL = burstDir.appendingPathComponent("\(base).\(RawFrameCodec.residualExtension)")
                    try residual.write(to: lsbURL, options: .atomic)
                    rec.pixelBuffer.cfaFile = lsbURL.lastPathComponent
                    if case .sampled(let tiles, _) = verification { rec.rawCheck = "sampled\(tiles)" } else { rec.rawCheck = "full" }
                } else {
                    let cfaURL = burstDir.appendingPathComponent("\(base).\(RawFrameCodec.legacyExtension)")
                    try cfa.write(to: cfaURL, options: .atomic)
                    rec.pixelBuffer.cfaFile = cfaURL.lastPathComponent
                    rec.rawCheck = "cfa-fallback"
                }
            }
            rec.dngFile = fileURL.lastPathComponent
            rec.saveSeconds = ProcessInfo.processInfo.systemUptime - saveStart
            // The sidecar is the commit marker: written last (atomically), so a frame exists for the
            // loaders only when its DNG and .lsb/.cfa are already on disk.
            guard CaptureDiagnostics.writeJSON(rec, to: burstDir.appendingPathComponent("\(base).json")) else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            let isRaw = ext == "dng"
            context.performAndWait {
                guard let burst = try? context.existingObject(with: burstID) as? BurstSession else { return }
                let ent = CapturedPhoto(context: context)
                ent.id = UUID()
                ent.timestamp = Date()
                ent.fileURL = FrameStore.relativePath(for: fileURL)
                ent.iso = rec.actualISO ?? rec.requestedISO
                ent.exposure = rec.actualExposure ?? rec.requestedShutter
                ent.isRaw = isRaw
                ent.sequenceIndex = Int32(rec.index)
                ent.evBias = evBias
                ent.focusDistance = rec.lensPosition ?? 0
                ent.previewURL = isRaw ? nil : FrameStore.relativePath(for: fileURL)
                ent.burst = burst
                ent.captureRole = rec.role
                do { try context.save() } catch { DispatchQueue.main.async { self.lastError = error } }
            }
            sessionQueue.async {
                guard self.manifest != nil, generation == self.burstGeneration else { return }
                self.recordsByIndex[rec.index] = rec
                self.writeManifest(status: .capturing)
            }
            if !isRaw, let ui = UIImage(data: dngData) {
                DispatchQueue.main.async { self.latestPreviewImage = ui }
            }
        } catch {
            // Half-written frame (disk full, I/O error): remove its files so no orphan DNG is left, and
            // stop the burst when the disk is full instead of failing every following frame too.
            for ext in ["dng", "jpg", RawFrameCodec.residualExtension, RawFrameCodec.legacyExtension, "json"] {
                try? FileManager.default.removeItem(at: burstDir.appendingPathComponent("\(base).\(ext)"))
            }
            let nsError = error as NSError
            let diskFull = nsError.code == NSFileWriteOutOfSpaceError
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC))
                || (nsError.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(ENOSPC)
            DispatchQueue.main.async { self.lastError = error }
            sessionQueue.async {
                guard generation == self.burstGeneration else { return }
                self.saveFailures += 1
                if diskFull || DiskBudget.shouldStopBurst(available: DiskBudget.availableBytes()) {
                    self.endBurstEarly(reason: BurstEndReason.storage, message: "Storage full: ending burst early")
                }
            }
        }
    }

    private func saveDarkFrame(_ data: Data, isRaw: Bool) {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let darkDir = docs.appendingPathComponent("darkframes", isDirectory: true)
        if !fm.fileExists(atPath: darkDir.path) {
            try? fm.createDirectory(at: darkDir, withIntermediateDirectories: true)
        }
        let filename = "darkframe-\(Int(Date().timeIntervalSince1970))." + (isRaw ? "dng" : "jpg")
        let fileURL = darkDir.appendingPathComponent(filename)
        do {
            try data.write(to: fileURL, options: .atomic)
            currentDarkFrameURL = fileURL
            DispatchQueue.main.async {
                self.darkFrameCapturedAt = Date()
                self.darkFrameFileName = filename
            }
        } catch {
            DispatchQueue.main.async { self.lastError = error }
        }
    }
}

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let e = error {
            DispatchQueue.main.async { self.lastError = e }
            let captureID = photo.resolvedSettings.uniqueID
            sessionQueue.async {
                self.isCapturingDarkFrame = false
                self.cancelBurstIfOwned(captureID: captureID)
            }
            return
        }

        guard let data = photo.fileDataRepresentation() else { return }

        if isCapturingDarkFrame {
            isCapturingDarkFrame = false
            DispatchQueue.global(qos: .utility).async {
                self.saveDarkFrame(data, isRaw: photo.isRawPhoto)
            }
            return
        }

        // Copy the Bayer plane now: the pixel buffer is recycled after this callback returns.
        var cfa: Data?
        var bufferInfo = PixelBufferInfo.unavailable
        let rawFormat: OSType? = photo.pixelBuffer.map { CVPixelBufferGetPixelFormatType($0) }
        let proRAW = rawFormat.map { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) } ?? false
        if photo.isRawPhoto, let buffer = photo.pixelBuffer {
            if proRAW {
                // Demosaiced RGB: no CFA sidecar, just describe the buffer.
                bufferInfo = PixelBufferInfo(available: true,
                                             fourCC: CaptureDiagnostics.fourCCString(CVPixelBufferGetPixelFormatType(buffer)),
                                             width: CVPixelBufferGetWidth(buffer),
                                             height: CVPixelBufferGetHeight(buffer),
                                             bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
            } else if let copied = CaptureDiagnostics.copyPixelBuffer(buffer) {
                cfa = copied.data
                bufferInfo = copied.info
            }
        }
        let meta = CaptureDiagnostics.dngMetadata(from: data)
        let captureID = photo.resolvedSettings.uniqueID
        let timestamp = photo.timestamp.seconds
        let isRaw = photo.isRawPhoto
        let thermal = CaptureDiagnostics.thermalDescription(ProcessInfo.processInfo.thermalState)
        var exifISO: Double?
        var exifExposure: Double?
        if let exif = photo.metadata["{Exif}"] as? [String: Any] {
            if let isoVal = exif["ISOSpeedRatings"] as? [NSNumber], let first = isoVal.first {
                exifISO = first.doubleValue
            }
            if let exp = exif["ExposureTime"] as? NSNumber { exifExposure = exp.doubleValue }
        }
        let device = videoDeviceInput?.device
        let deviceISO = device.map { Double($0.iso) }
        let deviceExposure = device?.exposureDuration.seconds
        let lens = device.map { Double($0.lensPosition) }

        sessionQueue.async {
            // Photo of a burst that was stopped (its pending map was cleared) or of a frame the watchdog gave up
            // on: discarded. Only a capture the running burst is waiting for is saved, into that burst.
            guard let pending = self.pendingCaptureIDs[captureID], self.ownership.owns(pending.token),
                  let burstID = self.activeBurstObjectID,
                  let dir = self.burstDirectory,
                  let burstUUID = self.manifest?.burstID else { return }
            let sequenceIndex = pending.index
            let plan = sequenceIndex < self.plannedFrames.count
                ? self.plannedFrames[sequenceIndex]
                : FrameCapturePlan(evBias: 0, iso: self.anchorISOValue, shutter: self.anchorShutterSeconds, role: .anchor)
            // A frame whose EXIF exposure is > 10% off the request is discarded and taken again (bounded):
            // a wrong-exposure frame would poison the merge's weights.
            let expected = self.expectedExposure(for: plan)
            // (A photo without EXIF exposure keys cannot be judged: it is kept, the sidecar flags it.)
            let exposureOK = exifISO == nil || exifExposure == nil
                || ExposureSettle.matches(requestedISO: expected.iso, requestedShutter: expected.shutter,
                                          actualISO: exifISO, actualShutter: exifExposure)
            let attempts = self.recapturesByIndex[sequenceIndex] ?? 0
            let verdict = ExposureSettle.verdict(matches: exposureOK, frameRecaptures: attempts,
                                                 burstRecaptures: self.burstRecaptures,
                                                 stopping: self.stopReason != nil || self.isFinishing)
            if verdict == .recapture {
                NSLog("CameraManager: frame %d delivered at ISO %.0f / %.4f s, wanted %.0f / %.4f s: discarded, capturing again",
                      sequenceIndex, exifISO ?? 0, exifExposure ?? 0, expected.iso, expected.shutter)
                self.discardedFrames.append(DiscardedFrameRecord(index: sequenceIndex, requestedISO: plan.iso,
                                                                 requestedShutter: plan.shutter,
                                                                 actualISO: exifISO, actualExposure: exifExposure))
                self.recapturesByIndex[sequenceIndex] = attempts + 1
                self.burstRecaptures += 1
                self.recapturingIDs.insert(captureID)   // the capture-complete callback must not count it as resolved
                self.nextSequenceIndex = sequenceIndex  // the next capture takes this index again
                self.writeManifest(status: .capturing)
                return
            }
            self.framesReceived += 1
            self.stalledFrames = 0
            let interval = self.lastPhotoTimestamp.map { timestamp - $0 }
            self.lastPhotoTimestamp = timestamp
            var record = CaptureFrameRecord(
                index: sequenceIndex,
                role: plan.role.rawValue,
                requestedISO: plan.iso,
                requestedShutter: plan.shutter,
                actualISO: exifISO,
                actualExposure: exifExposure,
                deviceISO: deviceISO,
                deviceExposure: deviceExposure,
                exposureMatchesRequest: CaptureDiagnostics.matches(requestedISO: plan.iso,
                                                                   requestedShutter: plan.shutter,
                                                                   actualISO: exifISO,
                                                                   actualExposure: exifExposure),
                lensPosition: lens,
                rawPixelFormat: isRaw ? rawFormat : nil,
                isProRAW: proRAW,
                photoTimestamp: timestamp,
                intervalFromPrevious: interval,
                thermalState: thermal,
                dngFile: isRaw ? "pending" : nil,
                pixelBuffer: bufferInfo,
                dng: meta.dng,
                exif: meta.exif,
                errorDescription: nil)
            if let settle = self.settleByIndex[sequenceIndex] {
                record.settleSeconds = settle.seconds
                record.settleAttempts = settle.attempts
                record.settleVerified = settle.verified
            }
            if attempts > 0 { record.recapture = true }
            let tracker = self.saves
            let generation = self.burstGeneration
            tracker.begin()
            self.saveQueue.addOperation {
                defer { tracker.end() }   // balanced on every path of the save
                self.saveFrame(dngData: data, cfa: cfa, record: record, evBias: plan.evBias,
                               burstID: burstID, burstDir: dir, burstUUID: burstUUID, generation: generation)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let e = error {
            DispatchQueue.main.async { self.lastError = e }
            let captureID = resolvedSettings.uniqueID
            sessionQueue.async { self.cancelBurstIfOwned(captureID: captureID) }
            return
        }
        sessionQueue.async {
            // A frame the watchdog already skipped, or one of a stopped burst, must not schedule a next capture.
            guard let pending = self.pendingCaptureIDs[resolvedSettings.uniqueID], self.ownership.owns(pending.token) else { return }
            self.pendingCaptureIDs.removeValue(forKey: resolvedSettings.uniqueID)
            let token = pending.token
            if self.recapturingIDs.remove(resolvedSettings.uniqueID) == nil { self.framesResolved += 1 }
            if self.pendingCaptureIDs.isEmpty {
                if self.nextSequenceIndex >= self.plannedFrames.count {
                    self.finishBurstIfNeeded()
                } else {
                    self.scheduleNextCapture(token: token)
                }
            }
        }
    }

    /// An error of a capture cancels only the burst that is waiting for that capture. sessionQueue.
    private func cancelBurstIfOwned(captureID: Int64) {
        guard CaptureErrorAttribution.shouldCancelBurst(pending: pendingCaptureIDs[captureID], ownership: ownership) else {
            NSLog("CameraManager: error for capture %lld ignored (not part of the running burst)", captureID)
            return
        }
        cancelCurrentBurst()
    }
}

// MARK: - Preview metering
extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    private func setMeteringPaused(_ paused: Bool) {
        meterLock.lock()
        meteringPaused = paused
        if paused { latestPreviewStats = nil }
        meterLock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        meterLock.lock()
        let skip = meteringPaused || now - lastPreviewMeasureTime < Self.previewMeasureInterval
        if !skip { lastPreviewMeasureTime = now }
        meterLock.unlock()
        guard !skip, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Exposure the preview frame was captured at: its EXIF attachment, else the device state.
        var iso: Double?
        var shutter: Double?
        if let exif = CMGetAttachment(sampleBuffer, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? [String: Any] {
            iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.doubleValue
            shutter = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        }
        if iso == nil || shutter == nil, let device = videoDeviceInput?.device {
            iso = iso ?? Double(device.iso)
            shutter = shutter ?? device.exposureDuration.seconds
        }
        guard let iso, let shutter, iso > 0, shutter > 0 else { return }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let videoRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || videoRange else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let step = max(4, max(width, height) / 240)
        guard let stats = PreviewLumaStats.compute(luma: base.assumingMemoryBound(to: UInt8.self),
                                                   width: width, height: height,
                                                   bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(buffer, 0),
                                                   step: step,
                                                   blackCode: videoRange ? 16 : 0,
                                                   whiteCode: videoRange ? 235 : 255,
                                                   iso: iso, shutter: shutter, timestamp: now) else { return }
        meterLock.lock()
        if let device = videoDeviceInput?.device, !device.isAdjustingFocus, device.focusMode != .locked {
            lastSettledLens = device.lensPosition
            lastSettledLensAt = now
        }
        let refresh = !meteringPaused && now - lastPlanRefreshTime >= Self.planRefreshInterval
        if !meteringPaused { latestPreviewStats = stats }
        if refresh { lastPlanRefreshTime = now }
        meterLock.unlock()
        if refresh { refreshNightPlan() }
    }
}
