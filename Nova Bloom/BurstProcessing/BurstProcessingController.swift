//
//  BurstProcessingController.swift
//  Nova Bloom
//

import Foundation
import CoreData
import Combine

@MainActor
final class BurstProcessingController: ObservableObject {
    @Published private(set) var progress: BurstProcessingProgress = .message("Idle", stage: .idle)
    @Published private(set) var isProcessing = false
    @Published private(set) var lastResult: BurstProcessingResult?
    @Published var settings: ProcessingSettings = .default

    private let processor: BurstProcessor
    private var currentTask: Task<Void, Never>?
    private var holdsKeepAwake = false

    init(context: NSManagedObjectContext) {
        self.processor = BurstProcessor(context: context)
    }

    /// Fire-and-forget processing of one burst with `settings` (used by the burst detail view).
    func process(burst: BurstSession) {
        guard currentTask == nil else { return }
        let settings = self.settings
        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.run(burst: burst, settings: settings)
            } catch {
                // `run` already published the failure/cancellation message.
            }
            self.currentTask = nil
        }
    }

    /// Runs the pipeline for one burst and returns the result. Shared by `process(burst:)` and
    /// `ProcessingQueue`. Publishes `progress`/`isProcessing`/`lastResult` and forwards every
    /// progress update to `onProgress` (on the main actor).
    ///
    /// If iOS rejects GPU work (`MTLCommandBufferError.notPermitted`, the app was backgrounded
    /// mid-run without a GPU-enabled continued-processing task), waits until GPU work is allowed
    /// again (`AppActivity.waitUntilActive`) and retries, up to `maxGPURetries` times.
    func run(burst: BurstSession,
             settings: ProcessingSettings,
             maxGPURetries: Int = 1,
             onProgress: ((BurstProcessingProgress) -> Void)? = nil) async throws -> BurstProcessingResult {
        isProcessing = true
        publish(.message("Starting", stage: .loading), onProgress)
        if !holdsKeepAwake {
            holdsKeepAwake = true
            AppActivity.setKeepAwake(true)
        }
        defer {
            isProcessing = false
            if holdsKeepAwake {
                holdsKeepAwake = false
                AppActivity.setKeepAwake(false)
            }
        }

        do {
            var attempt = 0
            while true {
                do {
                    let result = try await processor.process(burst: burst, settings: settings, progress: { [weak self] prog in
                        Task { @MainActor in
                            self?.publish(prog, onProgress)
                        }
                    })
                    lastResult = result
                    publish(.message("Completed", stage: .completed), onProgress)
                    return result
                } catch let error where AppActivity.isGPUNotPermitted(error) && attempt < maxGPURetries {
                    attempt += 1
                    publish(.message("Paused until the app is open again…", stage: .loading), onProgress)
                    await AppActivity.waitUntilActive()
                    try Task.checkCancellation()
                }
            }
        } catch is CancellationError {
            publish(.message("Cancelled", stage: .idle), onProgress)
            throw CancellationError()
        } catch {
            publish(.message("Failed: \(error.localizedDescription)", stage: .idle), onProgress)
            throw error
        }
    }

    func cancelProcessing() {
        guard let task = currentTask else { return }
        task.cancel()
        currentTask = nil
        isProcessing = false
        if holdsKeepAwake {
            holdsKeepAwake = false
            AppActivity.setKeepAwake(false)
        }
        progress = .message("Cancelled", stage: .idle)
    }

    private func publish(_ value: BurstProcessingProgress, _ onProgress: ((BurstProcessingProgress) -> Void)?) {
        // Late callbacks from the processor must not overwrite a terminal state of a cancelled run.
        guard isProcessing || value.stage == .completed || value.stage == .idle else { return }
        progress = value
        onProgress?(value)
    }
}
