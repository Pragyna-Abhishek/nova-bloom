//
//  ProcessingQueue.swift
//  Nova Bloom
//
//  App-level FIFO of bursts to process (Phase 7, background processing). One job runs at a
//  time through BurstProcessingController/BurstProcessor; the queue is owned by Nova_BloomApp
//  and injected with `.environmentObject`, so it survives navigation and keeps running while
//  the user shoots or leaves the app.
//
//  Background execution:
//  - iOS 26+, when `BGTaskScheduler.supportedResources` contains `.gpu`: when the queue starts
//    draining (app in foreground) it submits a `BGContinuedProcessingTaskRequest`
//    (identifier `com.abhititty.Nova-Bloom.process.<uuid>`, permitted by the wildcard in
//    Info.plist `BGTaskSchedulerPermittedIdentifiers`) with `requiredResources = .gpu` and
//    strategy `.fail`. While that task runs, `AppActivity.backgroundGPUAllowed` is true so Metal
//    work proceeds in the background; the system Live Activity shows the task's `progress`.
//    One task covers the whole drain; its title/subtitle are updated per job.
//  - Otherwise (older iOS, no GPU background support, missing entitlement, submission
//    rejected): each job runs inside `UIApplication.beginBackgroundTask` (CPU work continues for
//    the short grace period), GPU work waits until the app is active again
//    (`AppActivity.waitUntilActive`), and a local notification is posted when a job finishes
//    while the app is not active (permission is requested lazily on the first enqueue).
//
//  Pending jobs are persisted to Application Support/processing-queue.json and restored on
//  launch (as pending) in case iOS terminates the app.
//
//  Hook for "process automatically after capture": call
//      processingQueue.enqueue(burstID: session.id!, settings: <settings>)
//  on the main actor after the BurstSession has been saved.
//

#if os(iOS)
import Foundation
import CoreData
import Combine
import UIKit
import UserNotifications
import BackgroundTasks

@MainActor
final class ProcessingQueue: ObservableObject {
    /// Prefix of the continued-processing task identifiers; Info.plist permits `<prefix>.*`.
    static let taskIdentifierPrefix = "com.abhititty.Nova-Bloom.process"

    struct Job: Identifiable, Equatable {
        enum State: Equatable {
            case pending
            case running
            case completed
            case failed(String)
            case cancelled(String)

            var isFinished: Bool {
                switch self {
                case .pending, .running: return false
                default: return true
                }
            }
        }

        let id: UUID
        let burstID: UUID
        let settings: ProcessingSettings
        let title: String
        let enqueuedAt: Date
        var state: State = .pending
        var progress: BurstProcessingProgress = .message("Waiting", stage: .idle)
        /// 0...1, monotonic while running.
        var fraction: Double = 0
        var previewURL: URL?
        var finishedAt: Date?
    }

    enum BackgroundMode: Equatable {
        /// Nothing is running.
        case idle
        /// BGContinuedProcessingTask with GPU access is running (iOS 26+).
        case continuedProcessingGPU
        /// Fallback: UIApplication background task; GPU work waits for the app to be active.
        case foregroundOnlyGPU
    }

    @Published private(set) var jobs: [Job] = []
    @Published private(set) var backgroundMode: BackgroundMode = .idle

    var activeJob: Job? { jobs.first { $0.state == .running } }
    var pendingCount: Int { jobs.filter { $0.state == .pending }.count }
    var isBusy: Bool { jobs.contains { !$0.state.isFinished } }

    /// Progress over the jobs of the current drain (finished ones count as 1).
    var overallFraction: Double {
        let run = jobs.filter { runJobIDs.contains($0.id) }
        guard !run.isEmpty else { return 0 }
        let sum = run.reduce(0.0) { acc, job in
            acc + (job.state.isFinished ? 1 : (job.state == .running ? job.fraction : 0))
        }
        return sum / Double(run.count)
    }

    private let context: NSManagedObjectContext
    private let controller: BurstProcessingController
    private var runner: Task<Void, Never>?
    private var currentJobTask: Task<BurstProcessingResult, Error>?
    /// Jobs that belong to the current drain (for overall progress / "n of m").
    private var runJobIDs: [UUID] = []
    /// Set when the system expired the continued-processing task; cleared when the app is active.
    private var pausedUntilActive = false
    private var leaseBox: AnyObject?   // ContinuedProcessingLease on iOS 26+
    private var notificationsRequested = false
    private var observers: [NSObjectProtocol] = []

    init(context: NSManagedObjectContext) {
        self.context = context
        self.controller = BurstProcessingController(context: context)
        restorePersistedJobs()
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pausedUntilActive = false
                    self.startIfNeeded()
                }
            })
        if !jobs.isEmpty {
            // Restored jobs: start once the UI is up (the app is active at launch).
            Task { @MainActor [weak self] in self?.startIfNeeded() }
        }
    }

    // MARK: - Public API

    /// Adds a burst to the end of the queue and starts processing if idle. Returns the job id.
    /// If the burst is already pending or running, returns the existing job's id instead.
    /// This is the hook for "process automatically after capture".
    @discardableResult
    func enqueue(burstID: UUID, settings: ProcessingSettings) -> UUID {
        if let existing = jobs.first(where: { $0.burstID == burstID && !$0.state.isFinished }) {
            return existing.id
        }
        let job = Job(id: UUID(), burstID: burstID, settings: settings,
                      title: Self.title(for: burstID, in: context), enqueuedAt: Date())
        jobs.append(job)
        if runner != nil { runJobIDs.append(job.id) }
        persist()
        requestNotificationPermissionIfNeeded()
        startIfNeeded()
        return job.id
    }

    @discardableResult
    func enqueue(burst: BurstSession, settings: ProcessingSettings) -> UUID? {
        guard let id = burst.id else { return nil }
        return enqueue(burstID: id, settings: settings)
    }

    /// Cancels a pending or running job.
    func cancel(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        switch jobs[index].state {
        case .pending:
            finish(index, .cancelled("Cancelled"))
        case .running:
            currentJobTask?.cancel()   // the drain loop marks it cancelled
        default:
            break
        }
    }

    func cancelAll() {
        for job in jobs where job.state == .pending { cancel(jobID: job.id) }
        if let active = activeJob { cancel(jobID: active.id) }
    }

    /// Re-enqueues a failed or cancelled job (same burst and settings).
    func retry(jobID: UUID) {
        guard let job = jobs.first(where: { $0.id == jobID }), job.state.isFinished,
              job.state != .completed else { return }
        jobs.removeAll { $0.id == jobID }
        enqueue(burstID: job.burstID, settings: job.settings)
    }

    func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
        runJobIDs.removeAll { id in !jobs.contains { $0.id == id } }
    }

    /// Latest job for a burst (any state), e.g. to show progress in the burst detail view.
    func job(forBurst burstID: UUID) -> Job? {
        jobs.last { $0.burstID == burstID }
    }

    // MARK: - Drain loop

    private func startIfNeeded() {
        guard runner == nil, !pausedUntilActive, jobs.contains(where: { $0.state == .pending }) else { return }
        runJobIDs = jobs.filter { $0.state == .pending }.map(\.id)
        runner = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        AppActivity.setKeepAwake(true)
        await beginBackgroundSession()

        while !pausedUntilActive, let index = jobs.firstIndex(where: { $0.state == .pending }) {
            // Processing heats the phone and competes with the camera for CPU/GPU: a queued job does not
            // start while a burst is being captured or saved (a running one is not interrupted).
            // Bounded, so a burst that never reports its end cannot block processing forever.
            let waitDeadline = Date().addingTimeInterval(15 * 60)
            while FrameStore.isAnyBurstCapturing, !pausedUntilActive, Date() < waitDeadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !pausedUntilActive, jobs.indices.contains(index), jobs[index].state == .pending else { continue }
            await runJob(at: index)
        }

        endBackgroundSession(success: !pausedUntilActive)
        AppActivity.setKeepAwake(false)
        runner = nil
        backgroundMode = .idle
        persist()
        // Jobs enqueued after the loop ended (or after a pause was lifted) start a new drain.
        startIfNeeded()
    }

    private func runJob(at startIndex: Int) async {
        let jobID = jobs[startIndex].id
        jobs[startIndex].state = .running
        jobs[startIndex].progress = .message("Starting", stage: .loading)
        jobs[startIndex].fraction = 0
        persist()
        updateBackgroundTaskInfo()

        let job = jobs[startIndex]
        guard let burst = fetchBurst(id: job.burstID) else {
            if let i = index(of: jobID) { finish(i, .failed("Burst not found")) }
            return
        }

        // Fallback background time for CPU work when no continued-processing task is running.
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        if backgroundMode != .continuedProcessingGPU {
            bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "Nova Bloom processing") {
                // Expired: give the time back. Processing resumes when the app is active again.
                if bgTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTaskID)
                    bgTaskID = .invalid
                }
            }
        }

        let controller = self.controller
        let task = Task { @MainActor [weak self] in
            try await controller.run(burst: burst, settings: job.settings, maxGPURetries: 3) { prog in
                self?.update(jobID: jobID, with: prog)
            }
        }
        currentJobTask = task

        let outcome: Job.State
        var previewURL: URL?
        do {
            let result = try await task.value
            previewURL = result.previewURL
            outcome = .completed
        } catch is CancellationError {
            outcome = .cancelled(pausedUntilActive ? "Stopped by iOS" : "Cancelled")
        } catch {
            outcome = .failed(error.localizedDescription)
        }
        currentJobTask = nil

        if let i = index(of: jobID) {
            jobs[i].previewURL = previewURL
            finish(i, outcome)
        }
        notifyIfBackgrounded(title: job.title, outcome: outcome)
        updateBackgroundTaskInfo()

        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    private func update(jobID: UUID, with progress: BurstProcessingProgress) {
        guard let i = index(of: jobID), jobs[i].state == .running else { return }
        jobs[i].progress = progress
        jobs[i].fraction = max(jobs[i].fraction, Self.fraction(for: progress.stage))
        updateBackgroundTaskInfo()
    }

    private func finish(_ index: Int, _ state: Job.State) {
        jobs[index].state = state
        jobs[index].finishedAt = Date()
        switch state {
        case .completed:
            jobs[index].fraction = 1
            jobs[index].progress = .message("Completed", stage: .completed)
        case .failed(let message):
            jobs[index].progress = .message("Failed: \(message)", stage: .idle)
        case .cancelled(let message):
            jobs[index].progress = .message(message, stage: .idle)
        default:
            break
        }
        persist()
    }

    private func index(of jobID: UUID) -> Int? { jobs.firstIndex { $0.id == jobID } }

    private func fetchBurst(id: UUID) -> BurstSession? {
        let request = NSFetchRequest<BurstSession>(entityName: "BurstSession")
        request.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        request.fetchLimit = 1
        return try? context.fetch(request).first
    }

    /// Maps pipeline stages onto a rough 0...1 bar (most time is spent stacking/rendering).
    static func fraction(for stage: BurstProcessingProgress.Stage) -> Double {
        switch stage {
        case .idle: return 0
        case .loading: return 0.02
        case .normalizing(let x): return 0.03 + 0.04 * x
        case .aligning(let x), .fusing(let x): return 0.07 + 0.63 * min(max(x, 0), 1)
        case .denoising(let x): return 0.70 + 0.10 * x
        case .finishing: return 0.80
        case .saving: return 0.95
        case .completed: return 1
        }
    }

    private static func title(for burstID: UUID, in context: NSManagedObjectContext) -> String {
        let request = NSFetchRequest<BurstSession>(entityName: "BurstSession")
        request.predicate = NSPredicate(format: "id == %@", burstID as CVarArg)
        request.fetchLimit = 1
        if let burst = try? context.fetch(request).first, let date = burst.timestamp {
            let f = DateFormatter()
            f.dateStyle = .short
            f.timeStyle = .medium
            return "Burst \(f.string(from: date))"
        }
        return "Burst \(burstID.uuidString.prefix(8))"
    }

    // MARK: - Background session

    private func beginBackgroundSession() async {
        backgroundMode = .foregroundOnlyGPU
        if #available(iOS 26.0, *) {
            guard UIApplication.shared.applicationState == .active,
                  BGTaskScheduler.supportedResources.contains(.gpu) else { return }
            let lease = ContinuedProcessingLease(identifierPrefix: Self.taskIdentifierPrefix)
            lease.onExpiration = { [weak self] in self?.handleLeaseExpiration() }
            let (title, subtitle) = backgroundTaskText()
            if await lease.submit(title: title, subtitle: subtitle) {
                leaseBox = lease
                backgroundMode = .continuedProcessingGPU
            }
        }
    }

    private func endBackgroundSession(success: Bool) {
        if #available(iOS 26.0, *), let lease = leaseBox as? ContinuedProcessingLease {
            lease.complete(success: success)
        }
        leaseBox = nil
    }

    /// The system expired the continued-processing task (time/resource limits or the user
    /// stopped it from the system UI). Stop the running job and hold the rest until the app
    /// is opened again.
    private func handleLeaseExpiration() {
        leaseBox = nil
        backgroundMode = .foregroundOnlyGPU
        if UIApplication.shared.applicationState != .active {
            pausedUntilActive = true
            currentJobTask?.cancel()
        }
    }

    private func backgroundTaskText() -> (String, String) {
        let run = jobs.filter { runJobIDs.contains($0.id) }
        let position = (run.firstIndex { $0.state == .running } ?? run.firstIndex { $0.state == .pending } ?? 0) + 1
        let current = activeJob ?? jobs.first { $0.state == .pending }
        let title = run.count > 1 ? "Processing burst \(min(position, run.count)) of \(run.count)" : "Processing burst"
        return (title, current?.progress.message ?? "Starting")
    }

    private func updateBackgroundTaskInfo() {
        guard #available(iOS 26.0, *), let lease = leaseBox as? ContinuedProcessingLease else { return }
        let (title, subtitle) = backgroundTaskText()
        lease.update(fraction: overallFraction, title: title, subtitle: subtitle)
    }

    // MARK: - Notifications (fallback path)

    private func requestNotificationPermissionIfNeeded() {
        guard !notificationsRequested, UIApplication.shared.applicationState == .active else { return }
        notificationsRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyIfBackgrounded(title: String, outcome: Job.State) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        switch outcome {
        case .completed:
            content.title = "Burst processed"
            content.body = "\(title) is ready."
        case .failed(let message):
            content.title = "Processing failed"
            content.body = "\(title): \(message)"
        case .cancelled(let message):
            guard pausedUntilActive else { return }   // user cancellations need no notification
            content.title = "Processing paused"
            content.body = "\(title): \(message). Open Nova Bloom to continue."
        default:
            return
        }
        content.sound = .default
        let request = UNNotificationRequest(identifier: "processing-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Persistence

    private struct PersistedJob: Codable {
        let id: UUID
        let burstID: UUID
        let settings: ProcessingSettings
        let title: String
        let enqueuedAt: Date
    }

    private static var persistenceURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("processing-queue.json")
    }

    private func persist() {
        guard let url = Self.persistenceURL else { return }
        let open = jobs.filter { !$0.state.isFinished }.map {
            PersistedJob(id: $0.id, burstID: $0.burstID, settings: $0.settings, title: $0.title, enqueuedAt: $0.enqueuedAt)
        }
        if open.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else if let data = try? JSONEncoder().encode(open) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func restorePersistedJobs() {
        guard let url = Self.persistenceURL,
              let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([PersistedJob].self, from: data) else { return }
        jobs = saved.map {
            Job(id: $0.id, burstID: $0.burstID, settings: $0.settings, title: $0.title, enqueuedAt: $0.enqueuedAt)
        }
    }
}

// MARK: - BGContinuedProcessingTask wrapper (iOS 26+)

/// One continued-processing task covering a queue drain. Registers a per-drain identifier
/// (`<prefix>.<uuid>`; continued-processing registrations are allowed after launch), submits the
/// request with GPU, and forwards progress/title updates to the running task.
@available(iOS 26.0, *)
@MainActor
private final class ContinuedProcessingLease {
    private let identifier: String
    private var task: BGContinuedProcessingTask?
    private var completed = false
    private var pending: (fraction: Double, title: String, subtitle: String)?
    var onExpiration: (() -> Void)?

    private static let unitCount: Int64 = 1000

    init(identifierPrefix: String) {
        identifier = "\(identifierPrefix).\(UUID().uuidString)"
    }

    /// Registers and submits the request. Returns false when the system refused it (no GPU
    /// entitlement, background GPU unsupported, immediate run ineligible, ...).
    func submit(title: String, subtitle: String) async -> Bool {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                guard let self, !self.completed else {
                    task.setTaskCompleted(success: true)
                    return
                }
                self.attach(task)
            }
        }
        guard registered else {
            print("ProcessingQueue: could not register \(identifier) (check BGTaskSchedulerPermittedIdentifiers)")
            return false
        }

        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        request.strategy = .fail
        request.requiredResources = .gpu
        do {
            if #available(iOS 27.0, *) {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
            } else {
                try BGTaskScheduler.shared.submit(request)
            }
            return true
        } catch {
            print("ProcessingQueue: continued-processing submission failed: \(error)")
            return false
        }
    }

    private func attach(_ task: BGContinuedProcessingTask) {
        self.task = task
        // The request required `.gpu`, so the running task may submit GPU work in the background.
        AppActivity.backgroundGPUAllowed = true
        task.progress.totalUnitCount = Self.unitCount
        task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.expire() }
        }
        if let p = pending {
            update(fraction: p.fraction, title: p.title, subtitle: p.subtitle)
        }
    }

    func update(fraction: Double, title: String, subtitle: String) {
        guard let task, !completed else {
            pending = (fraction, title, subtitle)
            return
        }
        task.progress.completedUnitCount = Int64((min(max(fraction, 0), 1) * Double(Self.unitCount)).rounded())
        if task.title != title || task.subtitle != subtitle {
            task.updateTitle(title, subtitle: subtitle)
        }
    }

    func complete(success: Bool) {
        guard !completed else { return }
        completed = true
        AppActivity.backgroundGPUAllowed = false
        if let task {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: success)
        } else {
            // Not launched yet: withdraw the request.
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }

    private func expire() {
        guard !completed else { return }
        completed = true
        AppActivity.backgroundGPUAllowed = false
        task?.setTaskCompleted(success: false)
        onExpiration?()
    }
}
#endif
