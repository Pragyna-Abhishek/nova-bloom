//
//  GalleryView.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import SwiftUI
import CoreData
import UIKit
import ImageIO

struct GalleryView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest(
        entity: BurstSession.entity(),
        sortDescriptors: [
            NSSortDescriptor(keyPath: \BurstSession.timestamp, ascending: false)
        ]
    )
    private var sessions: FetchedResults<BurstSession>

    var body: some View {
        NavigationView {
            List {
                ForEach(sessions) { session in
                    NavigationLink(destination: BurstDetailView(session: session)) {
                        BurstRow(session: session)
                    }
                }
                .onDelete(perform: deleteSessions)
            }
            .navigationTitle("Bursts")
            .toolbar { EditButton() }
        }
    }

    private func deleteSessions(at offsets: IndexSet) {
        for idx in offsets {
            let session = sessions[idx]
            viewContext.delete(session)
        }
        try? viewContext.save()
    }
}

struct BurstRow: View {
    @ObservedObject var session: BurstSession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(session.timestamp ?? Date(), style: .date)
                .font(.headline)
            Text(session.timestamp ?? Date(), style: .time)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Text("\(Int(session.totalFrames)) frames")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

struct BurstDetailView: View {
    @ObservedObject var session: BurstSession
    @Environment(\.managedObjectContext) private var viewContext

    @State private var isPreparingExport = false
    @State private var exportFolderURL: URL?
    @State private var exportErrorMessage: String?
    @State private var showingProcessingSettings = false
    @StateObject private var processingController: BurstProcessingController

    init(session: BurstSession) {
        _session = ObservedObject(initialValue: session)
        let context = session.managedObjectContext ?? PersistenceController.shared.container.viewContext
        _processingController = StateObject(wrappedValue: BurstProcessingController(context: context))
    }

    private var photos: [CapturedPhoto] {
        let set = (session.photos as? Set<CapturedPhoto>) ?? []
        return set.sorted { $0.sequenceIndex < $1.sequenceIndex }
    }

    private struct ExposurePlanEntry: Codable {
        let index: Int
        let evBias: Double
        let iso: Double
        let shutter: Double
        let role: String
    }

    private var planSummaryText: String? {
        guard let entries = decodedPlanEntries, !entries.isEmpty else { return nil }
        let counts = Dictionary(grouping: entries, by: { $0.role }).mapValues { $0.count }
        let parts = ["highlight", "anchor", "long", "highISO"].compactMap { role -> String? in
            guard let count = counts[role], count > 0 else { return nil }
            return "\(role.capitalized): \(count)"
        }
        return parts.isEmpty ? nil : "Plan: " + parts.joined(separator: " • ")
    }

    private var decodedPlanEntries: [ExposurePlanEntry]? {
        guard let json = session.exposurePlan,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([ExposurePlanEntry].self, from: data)
    }

    private var processedOutputs: [ProcessedOutput] {
        let set = (session.processedOutputs as? Set<ProcessedOutput>) ?? []
        return set.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    var body: some View {
        List {
            Section(header: Text("Processing")) {
                let previewURL = processingController.lastResult?.previewURL ?? processedOutputs.first?.previewFileURL
                if let url = previewURL,
                   let uiImage = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 220)
                        .cornerRadius(12)
                } else {
                    Text("No processed output yet")
                        .foregroundColor(.secondary)
                }

                Text(processingController.progress.message)
                    .font(.caption)
                    .foregroundColor(.secondary)

                if processingController.isProcessing {
                    ProgressView()
                    Button(role: .destructive) {
                        processingController.cancelProcessing()
                    } label: {
                        Label("Cancel Processing", systemImage: "xmark.circle")
                    }
                } else {
                    Button {
                        processingController.process(burst: session)
                    } label: {
                        Label("Process Burst", systemImage: "sparkles")
                    }
                }

                Button("Processing Settings") {
                    showingProcessingSettings = true
                }
            }

            Section(header: Text("Processed Outputs"),
                    footer: Text("Swipe to delete or share results. Settings are stored with each run for reproducibility.")
                        .font(.caption)
                        .foregroundColor(.secondary)) {
                if processedOutputs.isEmpty {
                    Text("No outputs yet")
                        .foregroundColor(.secondary)
                } else {
                    ForEach(processedOutputs, id: \.objectID) { output in
                        VStack(alignment: .leading, spacing: 6) {
                            Text((output.createdAt ?? Date()), style: .date)
                                .font(.headline)
                            Text(output.settingsSummary)
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            if let toneURL = output.toneMappedFileURL {
                                Text(toneURL.lastPathComponent)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                ShareLink(item: toneURL) {
                                    Label("Share Tone-Mapped", systemImage: "square.and.arrow.up")
                                }
                                .font(.caption)
                            }

                            if let linearURL = output.linearFileURL {
                                Text("Linear: \(linearURL.lastPathComponent)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteOutput(output)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }

            Section(header: Text("Session Info")) {
                Text("Highlight frames: \(session.highlightFrames)")
                Text(String(format: "Highlight EV: %.1f", session.highlightExposureBias))
                Text(manualISOText)
                Text(manualShutterText)
                if let dark = session.darkFrameURL {
                    Text("Dark frame: \(URL(fileURLWithPath: dark).lastPathComponent)")
                } else {
                    Text("Dark frame: none")
                }
                Text(session.motionLog?.isEmpty ?? true ? "Motion log: none" : "Motion log recorded")
                if let summary = planSummaryText {
                    Text(summary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section {
                ForEach(photos) { photo in
                    HStack {
                        ThumbnailView(path: photo.fileURL ?? "")
                            .frame(width: 80, height: 80)
                            .cornerRadius(6)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Frame \(photo.sequenceIndex)")
                                .font(.headline)
                            Text(String(format: "ISO %.0f  %.4fs  EV %.1f", photo.iso, photo.exposure, photo.evBias))
                                .font(.caption)
                            Text(photo.isRaw ? "RAW" : "JPEG")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let role = photo.captureRole, !role.isEmpty {
                                Text(role.capitalized)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                    }
                }
            } header: {
                Text("Frames")
            }
        }
        .navigationTitle("Burst Details")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if isPreparingExport {
                    ProgressView()
                } else {
                    Button("Export") { exportBurst() }
                }
            }
        }
        .sheet(isPresented: $showingProcessingSettings) {
            ProcessingSettingsView(settings: $processingController.settings)
        }
        .alert("Export Failed", isPresented: Binding(
            get: { exportErrorMessage != nil },
            set: { _ in exportErrorMessage = nil }
        ), actions: {
            Button("OK", role: .cancel) {}
        }, message: {
            Text(exportErrorMessage ?? "")
        })
        .sheet(isPresented: Binding(
            get: { exportFolderURL != nil },
            set: { value in
                if !value { cleanupExportFolder() }
            }
        )) {
            if let exportFolderURL {
                FolderExportPicker(url: exportFolderURL) {
                    cleanupExportFolder()
                }
            }
        }
    }

    private func exportBurst() {
        guard !isPreparingExport else { return }
        isPreparingExport = true
        Task {
            do {
                let folderURL = try await BurstExporter.prepareFolder(for: session, in: viewContext)
                await MainActor.run {
                    exportFolderURL = folderURL
                    isPreparingExport = false
                }
            } catch {
                await MainActor.run {
                    exportErrorMessage = error.localizedDescription
                    isPreparingExport = false
                }
            }
        }
    }

    private func cleanupExportFolder() {
        if let url = exportFolderURL {
            try? FileManager.default.removeItem(at: url)
        }
        exportFolderURL = nil
    }

    private func deleteOutput(_ output: ProcessedOutput) {
        viewContext.delete(output)
        try? viewContext.save()
    }

    private var manualISOText: String {
        if session.manualISO > 0 {
            return "Manual ISO: \(Int(session.manualISO))"
        }
        return "Manual ISO: Auto"
    }

    private var manualShutterText: String {
        if session.manualShutter > 0 {
            return String(format: "Manual shutter: %.3fs", session.manualShutter)
        }
        return "Manual shutter: Auto"
    }
}

struct FolderExportPicker: UIViewControllerRepresentable {
    let url: URL
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: FolderExportPicker

        init(parent: FolderExportPicker) {
            self.parent = parent
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            parent.onDismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onDismiss()
        }
    }
}

struct ThumbnailView: View {
    let path: String
    @State private var uiImage: UIImage?

    var body: some View {
        Group {
            if let img = uiImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(Color.gray.opacity(0.2))
                    .overlay(Text("No preview").font(.caption))
                    .onAppear {
                        loadThumbnail()
                    }
            }
        }
    }

    private func loadThumbnail() {
        DispatchQueue.global(qos: .userInitiated).async {
            guard !path.isEmpty else { return }
            let url = URL(fileURLWithPath: path)
            if let data = try? Data(contentsOf: url),
               let img = UIImage(data: data) {
                DispatchQueue.main.async { self.uiImage = img }
                return
            }
            // For RAW (DNG) files it's harder; try generating a quick preview using CGImageSource
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                let img = UIImage(cgImage: cg)
                DispatchQueue.main.async { self.uiImage = img }
            }
        }
    }
}
