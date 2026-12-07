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
import UniformTypeIdentifiers
import PhotosUI

struct GalleryView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @FetchRequest(
        entity: BurstSession.entity(),
        sortDescriptors: [
            NSSortDescriptor(keyPath: \BurstSession.timestamp, ascending: false)
        ]
    )
    private var sessions: FetchedResults<BurstSession>

    @State private var showingImporter = false
    @State private var importMessage: String?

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
            .navigationTitle("Photos")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { showingImporter = true } label: {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) { EditButton() }
                ToolbarItem(placement: .principal) { ProcessingQueueStatusView() }
            }
            .fileImporter(isPresented: $showingImporter,
                          allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url):
                    do {
                        _ = try BurstImporter.importBurst(from: url, in: viewContext)
                        importMessage = "Burst imported."
                    } catch {
                        importMessage = "Import failed: \(error.localizedDescription)"
                    }
                case .failure(let error):
                    importMessage = "Import failed: \(error.localizedDescription)"
                }
            }
            .alert("Import", isPresented: Binding(get: { importMessage != nil },
                                                  set: { if !$0 { importMessage = nil } }),
                   actions: { Button("OK", role: .cancel) {} },
                   message: { Text(importMessage ?? "") })
        }
    }

    private func deleteSessions(at offsets: IndexSet) {
        for idx in offsets {
            let session = sessions[idx]
            FrameStore.deleteFiles(for: session)
            viewContext.delete(session)
        }
        try? viewContext.save()
    }
}

struct BurstStorageInfo {
    var bytes: Int64
    var rawFramesPresent: Bool
}

struct BurstRow: View {
    @ObservedObject var session: BurstSession

    private var scene: SceneInfo? {
        session.id.flatMap { SceneCorpus.load(burstID: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let scene, !scene.name.isEmpty {
                Text(scene.name).font(.headline)
            }
            HStack(spacing: 6) {
                if let lux = scene?.approxLux {
                    badge(String(format: "%g lux", lux))
                }
                if session.captureMode == "diagnostics" { badge("Diagnostics") }
                if session.captureMode == "calibration" { badge("Calibration") }
                if let scene {
                    badge(scene.tripod ? "Tripod" : "Handheld")
                    if scene.hasMotion { badge("Motion") }
                }
            }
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

private func badge(_ text: String) -> some View {
    Text(text)
        .font(.caption2)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Color.accentColor.opacity(0.15))
        .cornerRadius(6)
}

struct BurstDetailView: View {
    @ObservedObject var session: BurstSession
    @Environment(\.managedObjectContext) private var viewContext

    @State private var isPreparingExport = false
    @State private var exportFolderURL: URL?
    @State private var exportErrorMessage: String?
    @State private var showingProcessingSettings = false
    @State private var savedMessage: String?
    @State private var storage = BurstStorageInfo(bytes: 0, rawFramesPresent: true)
    @State private var confirmingRawDelete = false
    @StateObject private var processingController: BurstProcessingController
    @EnvironmentObject private var queue: ProcessingQueue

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

    private func refreshStorage() {
        guard let id = session.id else { return }
        let paths = photos.compactMap { $0.fileURL }
        let dir = FrameStore.burstDirectory(id: id)
        storage = BurstStorageInfo(bytes: BurstStorage.recursiveSize(of: dir),
                                   rawFramesPresent: paths.contains { FileManager.default.fileExists(atPath: FrameStore.resolve($0).path) })
    }

    private func deleteRawFrames() {
        guard let id = session.id else { return }
        BurstStorage.deleteRawFrames(in: FrameStore.burstDirectory(id: id))
        refreshStorage()
    }

    private var processedOutputs: [ProcessedOutput] {
        let set = (session.processedOutputs as? Set<ProcessedOutput>) ?? []
        return set.sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
    }

    var body: some View {
        List {
            Section(header: Text("Processing")) {
                let job = session.id.flatMap { queue.job(forBurst: $0) }
                let previewURL = job?.previewURL ?? processingController.lastResult?.previewURL ?? processedOutputs.first?.previewFileURL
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

                // Processing runs in the app-wide queue, so it continues when you leave this screen.
                if let job {
                    Text(job.progress.message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let job, !job.state.isFinished {
                    ProgressView(value: job.fraction)
                    Button(role: .destructive) {
                        queue.cancel(jobID: job.id)
                    } label: {
                        Label("Cancel Processing", systemImage: "xmark.circle")
                    }
                } else if !storage.rawFramesPresent {
                    Label("Raw frames were deleted to free space, so this burst can't be processed again.",
                          systemImage: "externaldrive.badge.minus")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Button {
                        queue.enqueue(burst: session, settings: processingController.settings)
                    } label: {
                        Label("Process Burst", systemImage: "sparkles")
                    }
                }

                Button("Processing Settings") {
                    showingProcessingSettings = true
                }
            }

            Section(header: Text("Storage"),
                    footer: Text("Deleting the raw frames frees most of the space. Processed images, the merged DNG, the manifest and the per-frame notes stay; the burst can't be reprocessed afterwards.")
                        .font(.caption)) {
                let activeJob = session.id.flatMap { queue.job(forBurst: $0) }
                Text("Size on disk: \(DiskBudget.format(storage.bytes))")
                if storage.rawFramesPresent {
                    Button(role: .destructive) {
                        confirmingRawDelete = true
                    } label: {
                        Label("Delete raw frames", systemImage: "trash")
                    }
                    .disabled(activeJob.map { !$0.state.isFinished } ?? false)
                } else {
                    Text("Raw frames deleted").foregroundColor(.secondary)
                }
            }

            if let burstID = session.id {
                SceneEditorSection(burstID: burstID)
            }

            Section(header: Text("Compare")) {
                NavigationLink("A/B Viewer") {
                    CompareView(sources: CompareSource.sources(for: session))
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
                            if let note = output.notes, !note.isEmpty {
                                Text(note).font(.caption).foregroundColor(.secondary)
                            }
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
                                Button {
                                    Task {
                                        do {
                                            try await PhotoLibrarySaver.save(url: toneURL)
                                            savedMessage = "Saved to Photos"
                                        } catch {
                                            savedMessage = "Save failed: \(error.localizedDescription)"
                                        }
                                    }
                                } label: {
                                    Label("Save to Photos", systemImage: "square.and.arrow.down")
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }

                            if let linearURL = output.linearFileURL {
                                Text("Linear: \(linearURL.lastPathComponent)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }

                            NavigationLink("Stats") {
                                OutputStatsView(session: session, output: output)
                            }
                            .font(.caption)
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
        .navigationTitle("Photo Details")
        .onAppear { refreshStorage() }
        .onChange(of: queue.job(forBurst: session.id ?? UUID())?.state.isFinished) { _, _ in refreshStorage() }
        .confirmationDialog("Delete the raw frames of this burst?", isPresented: $confirmingRawDelete, titleVisibility: .visible) {
            Button("Delete raw frames", role: .destructive) { deleteRawFrames() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This frees \(DiskBudget.format(storage.bytes)) at most and can't be undone. The burst can't be reprocessed afterwards.")
        }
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
        .alert("Photos", isPresented: Binding(
            get: { savedMessage != nil },
            set: { _ in savedMessage = nil }
        ), actions: { Button("OK", role: .cancel) {} }, message: { Text(savedMessage ?? "") })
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

struct SceneEditorSection: View {
    let burstID: UUID

    @State private var scene = SceneInfo()
    @State private var luxText = ""
    @State private var loaded = false
    @State private var pendingKind: BaselineAttachment.Kind = .appleNightOff
    @State private var showingImporter = false
    @State private var errorMessage: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var showingPhotoPicker = false

    var body: some View {
        Section(header: Text("Scene"),
                footer: Text("Saved as scene.json with the burst and included in exports.")) {
            TextField("Scene name", text: $scene.name)
            TextField("Approx. lux (optional)", text: $luxText)
                .keyboardType(.decimalPad)
            Toggle("Tripod", isOn: $scene.tripod)
            Toggle("Subject / scene motion", isOn: $scene.hasMotion)
            TextField("Notes", text: $scene.notes, axis: .vertical)
                .lineLimit(1...4)

            ForEach(scene.baselineFiles) { baseline in
                HStack {
                    VStack(alignment: .leading) {
                        Text(baseline.kind.title).font(.subheadline)
                        Text(baseline.filename).font(.caption).foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        try? SceneCorpus.removeBaseline(baseline, burstID: burstID)
                        scene.baselineFiles.removeAll { $0.id == baseline.id }
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                }
            }
            Menu {
                ForEach(BaselineAttachment.Kind.allCases) { kind in
                    Menu(kind.title) {
                        Button {
                            pendingKind = kind
                            showingPhotoPicker = true
                        } label: { Label("From Photos", systemImage: "photo.on.rectangle") }
                        Button {
                            pendingKind = kind
                            showingImporter = true
                        } label: { Label("From Files", systemImage: "folder") }
                    }
                }
            } label: {
                Label("Import baseline", systemImage: "photo.badge.plus")
            }
        }
        .onAppear {
            guard !loaded else { return }
            scene = SceneCorpus.load(burstID: burstID) ?? SceneInfo()
            luxText = scene.approxLux.map { String($0) } ?? ""
            loaded = true
        }
        .onChange(of: scene) { newValue in
            guard loaded else { return }
            try? SceneCorpus.save(newValue, burstID: burstID)
        }
        .onChange(of: luxText) { text in
            let value = Double(text.replacingOccurrences(of: ",", with: "."))
            if scene.approxLux != value { scene.approxLux = value }
        }
        // .current keeps the original file (HEIC stays HEIC) instead of a transcoded JPEG.
        .photosPicker(isPresented: $showingPhotoPicker, selection: $photoItem,
                      matching: .images, preferredItemEncoding: .current)
        .onChange(of: photoItem) { item in
            guard let item else { return }
            photoItem = nil
            Task { await importFromPhotos(item) }
        }
        .fileImporter(isPresented: $showingImporter,
                      allowedContentTypes: [.image, .rawImage, .data]) { result in
            switch result {
            case .success(let url):
                do {
                    try SceneCorpus.importBaseline(from: url, kind: pendingKind, burstID: burstID)
                    scene = SceneCorpus.load(burstID: burstID) ?? scene
                } catch {
                    errorMessage = error.localizedDescription
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .alert("Baseline", isPresented: Binding(get: { errorMessage != nil },
                                                set: { if !$0 { errorMessage = nil } }),
               actions: { Button("OK", role: .cancel) {} },
               message: { Text(errorMessage ?? "") })
    }
}

extension SceneEditorSection {
    /// Copies the picked photo's original file into the burst's baselines folder.
    fileprivate func importFromPhotos(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                errorMessage = "Could not read the photo."
                return
            }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "heic"
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(pendingKind.rawValue)-\(Int(Date().timeIntervalSince1970)).\(ext)")
            try data.write(to: temp)
            defer { try? FileManager.default.removeItem(at: temp) }
            try SceneCorpus.importBaseline(from: temp, kind: pendingKind, burstID: burstID)
            scene = SceneCorpus.load(burstID: burstID) ?? scene
        } catch {
            errorMessage = error.localizedDescription
        }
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
            let url = FrameStore.resolve(path)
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
