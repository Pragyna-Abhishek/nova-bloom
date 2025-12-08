//
//  ProcessingQueueView.swift
//  Nova Bloom
//
//  Queue UI (Phase 7): `ProcessingQueueView` lists jobs with progress / cancel / retry;
//  `ProcessingQueueStatusView` is a compact capsule (hidden when nothing is queued) that opens
//  the list in a sheet. Both read the app-level `ProcessingQueue` from the environment.
//

#if os(iOS)
import SwiftUI

struct ProcessingQueueView: View {
    @EnvironmentObject private var queue: ProcessingQueue

    var body: some View {
        List {
            if queue.jobs.isEmpty {
                Text("No bursts queued")
                    .foregroundColor(.secondary)
            } else {
                Section {
                    ForEach(queue.jobs.reversed()) { job in
                        JobRow(job: job)
                    }
                } footer: {
                    Text(footerText)
                }
            }
        }
        .navigationTitle("Processing")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Clear Finished") { queue.clearFinished() }
                        .disabled(!queue.jobs.contains { $0.state.isFinished })
                    Button("Cancel All", role: .destructive) { queue.cancelAll() }
                        .disabled(!queue.isBusy)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    private var footerText: String {
        switch queue.backgroundMode {
        case .continuedProcessingGPU:
            return "Processing continues in the background."
        case .foregroundOnlyGPU:
            return "You can keep shooting. If you leave the app, processing pauses until you return."
        case .idle:
            return "Bursts are processed one at a time."
        }
    }

    private struct JobRow: View {
        @EnvironmentObject private var queue: ProcessingQueue
        let job: ProcessingQueue.Job

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(job.title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    stateBadge
                }
                if job.state == .running {
                    ProgressView(value: job.fraction)
                }
                Text(job.progress.message)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            .padding(.vertical, 2)
            .swipeActions {
                if !job.state.isFinished {
                    Button(role: .destructive) { queue.cancel(jobID: job.id) } label: {
                        Label("Cancel", systemImage: "xmark")
                    }
                } else if job.state != .completed {
                    Button { queue.retry(jobID: job.id) } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                    }
                    .tint(.blue)
                }
            }
        }

        @ViewBuilder private var stateBadge: some View {
            switch job.state {
            case .pending:
                Image(systemName: "clock").foregroundColor(.secondary)
            case .running:
                Text("\(Int((job.fraction * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            case .completed:
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            case .cancelled:
                Image(systemName: "xmark.circle").foregroundColor(.secondary)
            }
        }
    }
}

/// Compact status capsule for the camera / gallery chrome. Renders nothing when the queue is
/// idle and has no unseen finished jobs; tap opens `ProcessingQueueView` in a sheet.
struct ProcessingQueueStatusView: View {
    @EnvironmentObject private var queue: ProcessingQueue
    @State private var showingQueue = false

    var body: some View {
        Group {
            if queue.isBusy {
                Button { showingQueue = true } label: {
                    HStack(spacing: 6) {
                        ProgressView(value: queue.overallFraction)
                            .progressViewStyle(.circular)
                            .controlSize(.mini)
                        Text(label)
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Processing queue, \(label)")
            }
        }
        .sheet(isPresented: $showingQueue) {
            NavigationStack {
                ProcessingQueueView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingQueue = false }
                        }
                    }
            }
            .environmentObject(queue)
        }
    }

    private var label: String {
        let remaining = queue.pendingCount + (queue.activeJob == nil ? 0 : 1)
        let percent = Int(((queue.activeJob?.fraction ?? 0) * 100).rounded())
        return remaining > 1 ? "\(percent)% · \(remaining) left" : "\(percent)%"
    }
}
#endif
