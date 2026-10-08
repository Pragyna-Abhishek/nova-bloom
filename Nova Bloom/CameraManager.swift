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
    case insufficientStorage(needed: Int64, available: Int64)

    var errorDescription: String? {
        switch self {
        case .insufficientStorage(let needed, let available):
            return "Not enough storage for a burst: \(DiskBudget.format(available)) free, about \(DiskBudget.format(needed)) needed. Delete raw frames or old bursts in the gallery."
        case .captureStalled:
            return "The camera stopped delivering frames at these exposure settings. Try a lower Max ISO."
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
    @Published var diagnosticsMode = false
    @Published var sceneName = ""
    @Published private(set) var isBursting = false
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
    private var plannedFrames: [FrameCapturePlan] = []
    private var pendingCaptureIDs: [Int64: Int] = [:]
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
    private let saveGroup = DispatchGroup()
    private var recordsByIndex: [Int: CaptureFrameRecord] = [:]
    /// Watchdog state (sessionQueue): consecutive frames that never completed, frames delivered.
    private var stalledFrames = 0
    private var framesReceived = 0
    private var lockedFocus = false
    private var calibrationPlan: [FrameCapturePlan]?
    private var manifestNote: String?
    private var manifestNightPlan: NightPlanRecord?
    private var burstIsProRAW = false

    // Preview metering (video data output, ~2 fps) and gyro shake, shared across queues under `meterLock`.
    private let videoOutput = AVCaptureVideoDataOutput()
    private let videoQueue = DispatchQueue(label: "camera.video.meter.queue", qos: .utility)
    private let meterLock = NSLock()
    private var latestPreviewStats: PreviewLumaStats?
    private var lastPreviewMeasureTime: TimeInterval = 0
    private var lastPlanRefreshTime: TimeInterval = 0
    private var meteringPaused = false
    private var gyroSamples: [(t: TimeInterval, w2: Double)] = []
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
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    // MARK: - Capture burst
    func captureBurst() {
        sessionQueue.async {
            DispatchQueue.main.async { self.exposureWarning = nil }
            guard self.isSessionRunning else {
                DispatchQueue.main.async { self.lastError = CameraManagerError.sessionNotRunning }
                return
            }

            guard self.photoOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable }
                return
            }

            guard !self.isCapturingBurst else { return }

            let frameCount = self.calibrationPlan?.count ?? max(1, min(self.burstCount, 100))
            guard self.prepareBurstSession(totalFrames: frameCount) else { return }

            self.isCapturingBurst = true
            self.setMeteringPaused(true)
            DispatchQueue.main.async { self.isBursting = true; self.burstProgress = "Preparing" }
            self.pendingCaptureIDs.removeAll()
            self.nextSequenceIndex = 0
            self.lockFocusAndWhiteBalance { [weak self] in
                self?.sessionQueue.async { self?.captureNextPhoto() }
            }
        }
    }

    /// Lens-covered calibration: a grid of ISO x shutter dark frames, analysed into NoiseCalibration.
    func captureCalibration() {
        sessionQueue.async {
            guard !self.isCapturingBurst, let device = self.videoDeviceInput?.device else { return }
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
            self.captureBurst()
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
        if let available = DiskBudget.availableBytes() {
            switch DiskBudget.decide(planned: plannedFrames.count, available: available,
                                     allowShortening: calibrationPlan == nil) {
            case .proceed:
                break
            case .shortened(let frames, let planned):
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

        var m = BurstManifest(burstID: burstID,
                              startedAt: Date(),
                              tripod: tripod,
                              deviceIdentifier: caps.hardwareIdentifier,
                              osVersion: caps.osVersion,
                              appVersion: caps.appVersion,
                              mode: calibrationPlan != nil ? "calibration" : diagnostics ? "diagnostics" : (proRAW ? "proraw-fixed" : "bayer-fixed"),
                              plannedFrames: totalFrames)
        m.diagnostics = diagnostics
        m.exposureNote = manifestNote
        m.nightPlan = manifestNightPlan
        m.proRAW = proRAW ? true : nil
        m.shortFrames = shortCount > 0 ? shortCount : nil
        manifestNote = nil
        manifestNightPlan = nil
        if let device = videoDeviceInput?.device {
            m.activeFormat = DeviceCapabilities.activeFormatInfo(device: device, output: photoOutput)
        }
        manifest = m
        burstDirectory = dir
        burstStartTime = Date()
        lastPhotoTimestamp = nil
        recordsByIndex.removeAll()
        stalledFrames = 0
        framesReceived = 0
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
    /// gyro data. The newest 0.3 s is skipped so the jolt of tapping the shutter doesn't make a phone
    /// resting on a surface look handheld.
    private func currentGyroRMS() -> Double? {
        meterLock.lock()
        defer { meterLock.unlock() }
        guard let last = gyroSamples.last,
              ProcessInfo.processInfo.systemUptime - last.t < 1.0 else { return nil }
        let recent = gyroSamples.filter { last.t - $0.t >= 0.3 && last.t - $0.t <= 1.3 }
        guard recent.count >= 10 else { return nil }
        return (recent.reduce(0) { $0 + $1.w2 } / Double(recent.count)).squareRoot()
    }

    // MARK: Focus / white balance locks
    private func lockFocusAndWhiteBalance(completion: @escaping () -> Void) {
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

        // Focus: lock at the current lens position. In the dark autofocus can hunt, so if the
        // lens position is unsettled or the scene is very dark we fall back to ~infinity.
        let position: Float = device.isAdjustingFocus ? 1.0 : device.lensPosition
        if device.isLockingFocusWithCustomLensPositionSupported {
            lockedFocus = true
            manifest?.focusLensPosition = Double(position)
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
    private func captureNextPhoto() {
        guard isCapturingBurst else { return }
        guard nextSequenceIndex < plannedFrames.count else {
            finishBurstIfNeeded()
            return
        }

        let sequenceIndex = nextSequenceIndex
        let plan = plannedFrames[sequenceIndex]
        nextSequenceIndex += 1
        DispatchQueue.main.async { self.burstProgress = "Frame \(sequenceIndex + 1)/\(self.plannedFrames.count)" }

        // The exposure completion handler is not guaranteed to fire (seen at max ISO + 1 s), so it
        // carries a deadline; the frame's EXIF still records what was actually used.
        let exposureDeadline = plan.shutter * 4 + 2
        applyExposure(plan: plan, completion: Self.once(after: exposureDeadline, on: sessionQueue) { [weak self] in
            guard let self else { return }
            self.sessionQueue.async {
                guard self.isCapturingBurst else { return }
                let settings = self.makePhotoSettings(allowProRAW: self.burstIsProRAW)
                let id = settings.uniqueID
                self.pendingCaptureIDs[id] = sequenceIndex
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                self.armCaptureWatchdog(id: id, seconds: plan.shutter + Self.captureWatchdogSlack)
            }
        })
    }

    /// Seconds beyond the shutter to wait for a frame's delegate callbacks before skipping it.
    private static let captureWatchdogSlack = 15.0
    /// Consecutive stalled frames after which the burst is ended with what it has.
    private static let maxStalledFrames = 2

    /// Skips a frame whose capture never completes; after `maxStalledFrames` in a row the burst ends
    /// (keeping captured frames) instead of hanging with the shutter button stuck.
    private func armCaptureWatchdog(id: Int64, seconds: Double) {
        sessionQueue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.isCapturingBurst,
                  self.pendingCaptureIDs.removeValue(forKey: id) != nil else { return }
            self.stalledFrames += 1
            DispatchQueue.main.async { self.burstProgress = "Frame timed out" }
            if self.stalledFrames >= Self.maxStalledFrames {
                self.nextSequenceIndex = self.plannedFrames.count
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
                    self.scheduleNextCapture()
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

    private func scheduleNextCapture() {
        guard isCapturingBurst else { return }
        // Long (tripod) bursts run the sensor for a minute or more: stop early, keeping the captured
        // frames, when the device reaches serious/critical thermal state.
        if plannedFrames.count > NightExposurePlanner.nightMaxFrames, framesReceived >= NightExposurePlanner.minFrames,
           nextSequenceIndex < plannedFrames.count, pendingCaptureIDs.isEmpty,
           ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            plannedFrames = Array(plannedFrames.prefix(nextSequenceIndex))
            DispatchQueue.main.async { self.burstProgress = "Device hot: ending burst early" }
            finishBurstIfNeeded()
            return
        }
        if chunkDelay > 0 {
            sessionQueue.asyncAfter(deadline: .now() + chunkDelay) { [weak self] in
                self?.captureNextPhoto()
            }
        } else {
            captureNextPhoto()
        }
    }

    private func finishBurstIfNeeded() {
        guard isCapturingBurst,
              nextSequenceIndex >= plannedFrames.count,
              pendingCaptureIDs.isEmpty else { return }

        let burstID = activeBurstObjectID
        let framesCaptured = nextSequenceIndex
        let motionPayload = stopMotionLogging()
        // Wait for all background file writes before finalizing.
        saveGroup.notify(queue: sessionQueue) { [weak self] in
            guard let self else { return }
            let wasCalibration = self.calibrationPlan != nil
            let dir = self.burstDirectory
            self.writeManifest(motion: motionPayload)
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
            self.restoreAutoModes()
            self.isCapturingBurst = false
            self.setMeteringPaused(false)
            self.plannedFrames.removeAll()
            self.nextSequenceIndex = 0
            self.activeBurstObjectID = nil
            self.manifest = nil
            DispatchQueue.main.async {
                self.isBursting = false
                self.burstProgress = ""
            }
        }
    }

    private func writeManifest(motion: String?) {
        guard var m = manifest, let dir = burstDirectory else { return }
        m.frames = recordsByIndex.values.sorted { $0.index < $1.index }
        m.failedFrames = max(0, m.plannedFrames - m.frames.count) + m.frames.filter { $0.errorDescription != nil }.count
        m.mismatchedFrames = m.frames.filter { !$0.exposureMatchesRequest }.count
        m.captureDurationSeconds = Date().timeIntervalSince(burstStartTime ?? m.startedAt)
        let intervals = m.frames.compactMap { $0.intervalFromPrevious }
        m.meanFrameInterval = intervals.isEmpty ? nil : intervals.reduce(0, +) / Double(intervals.count)
        CaptureDiagnostics.writeJSON(m, to: dir.appendingPathComponent("manifest.json"))
        if let motion, let data = motion.data(using: .utf8) {
            try? data.write(to: dir.appendingPathComponent("motion.json"), options: .atomic)
        }

        let pixelOK = m.frames.filter { $0.pixelBuffer.available }.count
        var summary = String(format: "%d/%d frames, %.1fs total", m.frames.count, m.plannedFrames, m.captureDurationSeconds)
        if let mean = m.meanFrameInterval { summary += String(format: ", %.2fs/frame", mean) }
        summary += ", Bayer buffer \(pixelOK)/\(m.frames.count)"
        if m.mismatchedFrames > 0 { summary += ", \(m.mismatchedFrames) exposure mismatches" }
        let text = summary
        DispatchQueue.main.async { self.lastManifestSummary = text }
    }

    private func cancelCurrentBurst() {
        _ = stopMotionLogging()
        let burstID = activeBurstObjectID
        let dir = burstDirectory
        isCapturingBurst = false
        setMeteringPaused(false)
        plannedFrames.removeAll()
        pendingCaptureIDs.removeAll()
        nextSequenceIndex = 0
        activeBurstObjectID = nil
        manifest = nil
        burstDirectory = nil
        calibrationPlan = nil
        restoreAutoModes()
        DispatchQueue.main.async { self.exposureWarning = nil; self.isBursting = false; self.burstProgress = "" }
        saveGroup.notify(queue: sessionQueue) { [weak self] in
            guard let self else { return }
            if let dir { try? FileManager.default.removeItem(at: dir) }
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
                           burstUUID: UUID) {
        let base = FrameStore.frameBaseName(index: record.index)
        let ext = record.isProRAW || record.dngFile != nil ? "dng" : "jpg"
        let fileURL = burstDir.appendingPathComponent("\(base).\(ext)")
        do {
            try dngData.write(to: fileURL, options: .atomic)
            var rec = record
            if let cfa, !cfa.isEmpty {
                // The DNG is the buffer >> 2, so DNG + the 2 dropped bits rebuild the plane exactly
                // (~12.8 MB per frame instead of 35). Only when that is proven for this frame; else
                // the plain plane is stored.
                if ext == "dng", let w = rec.pixelBuffer.width, let h = rec.pixelBuffer.height,
                   let residual = RawFrameCodec.makeResidual(plane: cfa, width: w, height: h,
                                                             bitDepth: rec.pixelBuffer.bitDepth, dng: dngData) {
                    let lsbURL = burstDir.appendingPathComponent("\(base).\(RawFrameCodec.residualExtension)")
                    try residual.write(to: lsbURL, options: .atomic)
                    rec.pixelBuffer.cfaFile = lsbURL.lastPathComponent
                } else {
                    let cfaURL = burstDir.appendingPathComponent("\(base).\(RawFrameCodec.legacyExtension)")
                    try cfa.write(to: cfaURL, options: .atomic)
                    rec.pixelBuffer.cfaFile = cfaURL.lastPathComponent
                }
            }
            rec.dngFile = fileURL.lastPathComponent
            CaptureDiagnostics.writeJSON(rec, to: burstDir.appendingPathComponent("\(base).json"))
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
            sessionQueue.async { self.recordsByIndex[rec.index] = rec }
            if !isRaw, let ui = UIImage(data: dngData) {
                DispatchQueue.main.async { self.latestPreviewImage = ui }
            }
        } catch {
            DispatchQueue.main.async { self.lastError = error }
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
            sessionQueue.async { self.cancelCurrentBurst() }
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
            guard let burstID = self.activeBurstObjectID,
                  let dir = self.burstDirectory,
                  let burstUUID = self.manifest?.burstID,
                  let sequenceIndex = self.pendingCaptureIDs[captureID] else { return }
            self.framesReceived += 1
            self.stalledFrames = 0
            let plan = sequenceIndex < self.plannedFrames.count
                ? self.plannedFrames[sequenceIndex]
                : FrameCapturePlan(evBias: 0, iso: self.anchorISOValue, shutter: self.anchorShutterSeconds, role: .anchor)
            let interval = self.lastPhotoTimestamp.map { timestamp - $0 }
            self.lastPhotoTimestamp = timestamp
            let record = CaptureFrameRecord(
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
            self.saveGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { self.saveGroup.leave() }
                self.saveFrame(dngData: data, cfa: cfa, record: record, evBias: plan.evBias,
                               burstID: burstID, burstDir: dir, burstUUID: burstUUID)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let e = error {
            DispatchQueue.main.async { self.lastError = e }
            sessionQueue.async { self.cancelCurrentBurst() }
            return
        }
        sessionQueue.async {
            // A frame the watchdog already skipped must not schedule a second next capture.
            guard self.isCapturingBurst,
                  self.pendingCaptureIDs.removeValue(forKey: resolvedSettings.uniqueID) != nil else { return }
            if self.pendingCaptureIDs.isEmpty {
                if self.nextSequenceIndex >= self.plannedFrames.count {
                    self.finishBurstIfNeeded()
                } else {
                    self.scheduleNextCapture()
                }
            }
        }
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
        let refresh = !meteringPaused && now - lastPlanRefreshTime >= Self.planRefreshInterval
        if !meteringPaused { latestPreviewStats = stats }
        if refresh { lastPlanRefreshTime = now }
        meterLock.unlock()
        if refresh { refreshNightPlan() }
    }
}
