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

    init(context: NSManagedObjectContext) {
        self.processor = BurstProcessor(context: context)
    }

    func process(burst: BurstSession) {
        guard currentTask == nil else { return }
        isProcessing = true
        progress = .message("Starting", stage: .loading)

        currentTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await processor.process(burst: burst, settings: settings) { [weak self] prog in
                    Task { @MainActor in
                        self?.progress = prog
                    }
                }
                await MainActor.run {
                    self.lastResult = result
                    self.progress = .message("Completed", stage: .completed)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.progress = .message("Cancelled", stage: .idle)
                }
            } catch {
                await MainActor.run {
                    self.progress = .message("Failed: \(error.localizedDescription)", stage: .idle)
                }
            }
            await MainActor.run {
                self.currentTask = nil
                self.isProcessing = false
            }
        }
    }

    func cancelProcessing() {
        guard let task = currentTask else { return }
        task.cancel()
        currentTask = nil
        isProcessing = false
        progress = .message("Cancelled", stage: .idle)
    }
}


