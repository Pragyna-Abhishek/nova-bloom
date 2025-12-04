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

enum CameraManagerError: LocalizedError { 
    case authorizationDenied
    case noCameraAvailable
    case sessionNotRunning

    var errorDescription: String? {
        switch self {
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

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .highlight: return "Highlight"
        case .anchor: return "Anchor"
        case .long: return "Long"
        case .highISO: return "High ISO"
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
    @Published var latestPreviewImage: UIImage?
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @Published var burstCount = 3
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
        }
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
            DispatchQueue.main.async { self.isSessionRunning = true }
        }
    }

    func stopSession() {
        sessionQueue.async {
            guard self.session.isRunning else { return }
            self.session.stopRunning()
            DispatchQueue.main.async { self.isSessionRunning = false }
        }
    }

    // MARK: - Capture burst
    func captureBurst() {
        sessionQueue.async {
            self.exposureWarning = nil
            guard self.isSessionRunning else {
                DispatchQueue.main.async { self.lastError = CameraManagerError.sessionNotRunning }
                return
            }

            guard self.photoOutput.connection(with: .video) != nil else {
                DispatchQueue.main.async { self.lastError = CameraManagerError.noCameraAvailable }
                return
            }

            guard !self.isCapturingBurst else { return }

            let frameCount = max(1, min(self.burstCount, 100))
            guard self.prepareBurstSession(totalFrames: frameCount) else { return }

            self.isCapturingBurst = true
            self.pendingCaptureIDs.removeAll()
            self.nextSequenceIndex = 0
            self.captureNextPhoto()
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

    private func prepareBurstSession(totalFrames: Int) -> Bool {
        plannedFrames = makeExposurePlan(frameCount: totalFrames)
        guard !plannedFrames.isEmpty else { return false }

        var didCreate = false
        context.performAndWait {
            let burst = BurstSession(context: context)
            burst.id = UUID()
            burst.timestamp = Date()
            burst.deviceModel = UIDevice.current.localizedModel
            burst.captureMode = chunkDelay > 0 ? "sequential-delayed" : "sequential"
            burst.totalFrames = Int32(totalFrames)
            burst.highlightFrames = Int32(min(max(highlightFrameCount, 0), totalFrames))
            burst.highlightExposureBias = highlightExposureBias
            burst.manualISO = manualISOEnabled ? manualISOValue : 0
            burst.manualShutter = manualShutterEnabled ? manualShutterSeconds : 0
            burst.darkFrameURL = currentDarkFrameURL?.path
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
        if didCreate {
            startMotionLogging()
        }
        return didCreate
    }

    private func makeExposurePlan(frameCount: Int) -> [FrameCapturePlan] {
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
                frames.append(FrameCapturePlan(evBias: baseExposureBias,
                                               iso: anchorISOValue,
                                               shutter: anchorShutterSeconds,
                                               role: .anchor))
            }
            return frames
        }

        let anchorCount = max(1, min(frameCount, Int(round(Double(frameCount) * anchorFrameRatio))))
        let highlight = max(1, min(highlightFrameCount, anchorCount))
        let underCount = max(0, anchorCount - highlight)
        let longCount = max(0, frameCount - anchorCount)

        var frames: [FrameCapturePlan] = []

        for _ in 0..<highlight {
            frames.append(FrameCapturePlan(evBias: highlightExposureBias,
                                           iso: anchorISOValue,
                                           shutter: anchorShutterSeconds,
                                           role: .highlight))
        }

        for i in 0..<underCount {
            let ev = baseExposureBias + (Double(i) * exposureStepPerFrame)
            frames.append(FrameCapturePlan(evBias: ev,
                                           iso: anchorISOValue,
                                           shutter: anchorShutterSeconds,
                                           role: .anchor))
        }

        for _ in 0..<longCount {
            frames.append(FrameCapturePlan(evBias: baseExposureBias,
                                           iso: longExposureISOValue,
                                           shutter: longExposureShutterSeconds,
                                           role: .long))
        }

        if highISOFrameCount > 0 && frames.count > 0 {
            for offset in 0..<min(highISOFrameCount, frames.count) {
                var plan = frames[frames.count - 1 - offset]
                plan.iso = highISOValue
                plan.role = .highISO
                frames[frames.count - 1 - offset] = plan
            }
        }

        while frames.count < frameCount {
            frames.append(FrameCapturePlan(evBias: baseExposureBias,
                                           iso: anchorISOValue,
                                           shutter: anchorShutterSeconds,
                                           role: .anchor))
        }

        return frames
    }

    private func captureNextPhoto() {
        guard isCapturingBurst else { return }
        guard nextSequenceIndex < plannedFrames.count else {
            finishBurstIfNeeded()
            return
        }

        let plan = plannedFrames[nextSequenceIndex]
        applyExposure(for: nextSequenceIndex, plan: plan)

        let settings = makePhotoSettings()
        let sequenceIndex = nextSequenceIndex
        nextSequenceIndex += 1
        pendingCaptureIDs[settings.uniqueID] = sequenceIndex
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func scheduleNextCapture() {
        guard isCapturingBurst else { return }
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
        isCapturingBurst = false
        plannedFrames.removeAll()
        nextSequenceIndex = 0
        exposureWarning = nil

        context.performAndWait {
            do {
                if let burstID,
                   let burst = try? context.existingObject(with: burstID) as? BurstSession {
                    burst.totalFrames = Int32(framesCaptured)
                    if let motionPayload {
                        burst.motionLog = motionPayload
                    }
                }
                try context.save()
            } catch {
                DispatchQueue.main.async { self.lastError = error }
            }
        }
        activeBurstObjectID = nil
    }

    private func cancelCurrentBurst() {
        _ = stopMotionLogging()
        let burstID = activeBurstObjectID
        isCapturingBurst = false
        plannedFrames.removeAll()
        pendingCaptureIDs.removeAll()
        nextSequenceIndex = 0
        exposureWarning = nil
        activeBurstObjectID = nil
        if let burstID {
            context.performAndWait {
                if let burst = try? context.existingObject(with: burstID) as? BurstSession {
                    context.delete(burst)
                    try? context.save()
                }
            }
        }
    }

    private func makePhotoSettings() -> AVCapturePhotoSettings {
        let rawTypes = photoOutput.availableRawPhotoPixelFormatTypes
        let rawEnabled = tryRaw && !rawTypes.isEmpty
        let settings: AVCapturePhotoSettings
        if rawEnabled, let rawType = rawTypes.first {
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

    private func applyExposure(for sequenceIndex: Int, plan: FrameCapturePlan) {
        applyExposureBias(plan.evBias)
        if manualISOEnabled || manualShutterEnabled {
            setManualExposure()
        } else {
            setProgrammaticExposure(iso: plan.iso, shutter: plan.shutter)
        }
    }

    private func setManualExposure() {
        guard let device = videoDeviceInput?.device else { return }
        do {
            try device.lockForConfiguration()
            let requestedISO = manualISOEnabled ? manualISOValue : Double(device.iso)
            let requestedShutter = manualShutterEnabled ? manualShutterSeconds : device.exposureDuration.seconds
            let clampedISO = clampISO(requestedISO)
            let clampedShutter = clampShutter(requestedShutter)
            updateExposureWarning(requested: requestedShutter, clamped: clampedShutter)
            let duration = CMTimeMakeWithSeconds(clampedShutter, preferredTimescale: 1_000_000_000)
            device.setExposureModeCustom(duration: duration, iso: Float(clampedISO), completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
        }
    }

    private func setProgrammaticExposure(iso: Double, shutter: Double) {
        guard let device = videoDeviceInput?.device else { return }
        do {
            try device.lockForConfiguration()
            let clampedISO = clampISO(iso)
            let clampedShutter = clampShutter(shutter)
            updateExposureWarning(requested: shutter, clamped: clampedShutter)
            let duration = CMTimeMakeWithSeconds(clampedShutter, preferredTimescale: 1_000_000_000)
            device.setExposureModeCustom(duration: duration, iso: Float(clampedISO), completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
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

    private func applyExposureBias(_ bias: Double) {
        guard let device = videoDeviceInput?.device else { return }
        do {
            try device.lockForConfiguration()
            let clamped = max(Double(device.minExposureTargetBias), min(Double(device.maxExposureTargetBias), bias))
            device.setExposureTargetBias(Float(clamped), completionHandler: nil)
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async { self.lastError = error }
        }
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
    private func savePhotoData(_ data: Data,
                               isRaw: Bool,
                               iso: Double?,
                               exposure: Double?,
                               evBias: Double,
                               sequenceIndex: Int,
                               focusDistance: Double,
                               burstID: NSManagedObjectID,
                               role: CaptureRole) {
        let uuid = UUID().uuidString
        let ext = isRaw ? "dng" : "jpg"
        let filename = "\(uuid).\(ext)"
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first!
        let photosDir = docs.appendingPathComponent("captures", isDirectory: true)
        if !fm.fileExists(atPath: photosDir.path) {
            try? fm.createDirectory(at: photosDir, withIntermediateDirectories: true)
        }
        let fileURL = photosDir.appendingPathComponent(filename)
        do {
            try data.write(to: fileURL, options: .atomic)
            let previewPath: String? = isRaw ? nil : fileURL.path
            // Create Core Data object
            try context.performAndWait {
                guard let burst = try? context.existingObject(with: burstID) as? BurstSession else { return }
                let ent = CapturedPhoto(context: context)
                ent.id = UUID()
                ent.timestamp = Date()
                ent.fileURL = fileURL.path
                ent.iso = iso ?? 0
                ent.exposure = exposure ?? 0
                ent.isRaw = isRaw
                ent.sequenceIndex = Int32(sequenceIndex)
                ent.evBias = evBias
                ent.focusDistance = focusDistance
                ent.previewURL = previewPath
                ent.burst = burst
                ent.captureRole = role.rawValue
                try context.save()
            }
            DispatchQueue.main.async {
                // Optionally keep a small JPG preview in memory
                if !isRaw, let ui = UIImage(data: data) {
                    self.latestPreviewImage = ui
                } else {
                    // later: try generating quick preview from RAW (too expensive atm)
                }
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

        guard let burstID = activeBurstObjectID else { return }

        let captureID = photo.resolvedSettings.uniqueID
        guard let sequenceIndex = pendingCaptureIDs[captureID] else { return }

        let fallbackPlan = FrameCapturePlan(evBias: baseExposureBias,
                                            iso: anchorISOValue,
                                            shutter: anchorShutterSeconds,
                                            role: .anchor)
        let plan = sequenceIndex < plannedFrames.count ? plannedFrames[sequenceIndex] : fallbackPlan

        var iso: Double? = nil
        var exposure: Double? = nil
        if let exif = photo.metadata["{Exif}"] as? [String: Any] {
            if let isoVal = exif["ISOSpeedRatings"] as? [NSNumber], let first = isoVal.first {
                iso = first.doubleValue
            }
            if let exp = exif["ExposureTime"] as? NSNumber {
                exposure = exp.doubleValue
            }
        }

        let isRaw = photo.isRawPhoto
        let focusDistance = Double(videoDeviceInput?.device.lensPosition ?? 0)

        DispatchQueue.global(qos: .utility).async {
            self.savePhotoData(data,
                               isRaw: isRaw,
                               iso: iso,
                               exposure: exposure,
                               evBias: plan.evBias,
                               sequenceIndex: sequenceIndex,
                               focusDistance: focusDistance,
                               burstID: burstID,
                               role: plan.role)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let e = error {
            DispatchQueue.main.async { self.lastError = e }
            sessionQueue.async { self.cancelCurrentBurst() }
            return
        }
        guard isCapturingBurst else { return }
        sessionQueue.async {
            self.pendingCaptureIDs.removeValue(forKey: resolvedSettings.uniqueID)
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
