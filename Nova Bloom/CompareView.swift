//
//  CompareView.swift
//  Nova Bloom
//
//  A/B viewer (side by side or slider, optional 100% crops with synchronized pan)
//  and per-output noise statistics.
//

import SwiftUI
import CoreImage
import CoreData

struct CompareSource: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL

    /// Loads a displayable image. RAW/DNG goes through Core Image (Apple's default develop).
    static func loadImage(at url: URL) -> UIImage? {
        let ext = url.pathExtension.lowercased()
        if ["dng", "raw", "arw", "cr2", "nef"].contains(ext) {
            guard let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
            let ctx = CIContext()
            guard let cg = ctx.createCGImage(ci, from: ci.extent.integral,
                                             format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
            return UIImage(cgImage: cg)
        }
        return UIImage(contentsOfFile: url.path)
    }

    static func sources(for session: BurstSession) -> [CompareSource] {
        var result: [CompareSource] = []
        let photos = ((session.photos as? Set<CapturedPhoto>) ?? []).sorted { $0.sequenceIndex < $1.sequenceIndex }
        if let ref = photos.first, let path = ref.fileURL, FileManager.default.fileExists(atPath: FrameStore.resolve(path).path) {
            result.append(CompareSource(id: "ref", title: "Apple-developed reference", url: FrameStore.resolve(path)))
        }
        let outputs = ((session.processedOutputs as? Set<ProcessedOutput>) ?? [])
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
        for (i, output) in outputs.enumerated() {
            let url = output.toneMappedFileURL ?? output.previewFileURL
            if let url {
                let date = (output.createdAt ?? Date()).formatted(date: .abbreviated, time: .shortened)
                result.append(CompareSource(id: "out-\(output.objectID.uriRepresentation().absoluteString)",
                                            title: "Output \(outputs.count - i) (\(date))",
                                            url: url))
            }
        }
        if let id = session.id, let scene = SceneCorpus.load(burstID: id) {
            for b in scene.baselineFiles {
                result.append(CompareSource(id: "base-\(b.filename)",
                                            title: "\(b.kind.title): \(b.filename)",
                                            url: SceneCorpus.baselineURL(b, burstID: id)))
            }
        }
        return result
    }
}

struct CompareView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case sideBySide = "Side by side"
        case slider = "Slider"
        var id: String { rawValue }
    }

    let sources: [CompareSource]

    @State private var leftID: String
    @State private var rightID: String
    @State private var mode: Mode = .sideBySide
    @State private var zoom100 = false
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @State private var dragStart: CGPoint?
    @State private var split: Double = 0.5
    @State private var images: [String: UIImage] = [:]

    @Environment(\.displayScale) private var displayScale

    init(sources: [CompareSource]) {
        self.sources = sources
        _leftID = State(initialValue: sources.first?.id ?? "")
        _rightID = State(initialValue: sources.dropFirst().first?.id ?? sources.first?.id ?? "")
    }

    var body: some View {
        VStack(spacing: 8) {
            if sources.count < 2 {
                Text("Need at least two sources (reference, outputs or imported baselines).")
                    .foregroundColor(.secondary)
                    .padding()
            }
            HStack {
                sourcePicker("A", selection: $leftID)
                sourcePicker("B", selection: $rightID)
            }
            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("100% crop (drag to pan, synchronized)", isOn: $zoom100)
                .font(.caption)

            GeometryReader { geo in
                let size = geo.size
                Group {
                    switch mode {
                    case .sideBySide:
                        HStack(spacing: 2) {
                            pane(id: leftID, size: CGSize(width: (size.width - 2) / 2, height: size.height))
                            pane(id: rightID, size: CGSize(width: (size.width - 2) / 2, height: size.height))
                        }
                    case .slider:
                        ZStack(alignment: .leading) {
                            pane(id: rightID, size: size)
                            pane(id: leftID, size: size)
                                .mask(alignment: .leading) {
                                    Rectangle().frame(width: size.width * split)
                                }
                            Rectangle()
                                .fill(Color.white)
                                .frame(width: 2)
                                .offset(x: size.width * split - 1)
                        }
                    }
                }
                .frame(width: size.width, height: size.height)
                .background(Color.black)
                .clipped()
                .contentShape(Rectangle())
                .gesture(panGesture(viewport: size))
            }
            .frame(minHeight: 280)

            if mode == .slider {
                Slider(value: $split, in: 0...1) { Text("Split") }
            }
        }
        .padding(.horizontal)
        .navigationTitle("Compare")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: leftID) { await load(leftID) }
        .task(id: rightID) { await load(rightID) }
    }

    private func sourcePicker(_ label: String, selection: Binding<String>) -> some View {
        HStack {
            Text(label).font(.headline)
            Picker(label, selection: selection) {
                ForEach(sources) { Text($0.title).tag($0.id) }
            }
            .pickerStyle(.menu)
            .lineLimit(1)
        }
    }

    @ViewBuilder
    private func pane(id: String, size: CGSize) -> some View {
        if let image = images[id] {
            if zoom100 {
                let w = image.size.width * image.scale / displayScale
                let h = image.size.height * image.scale / displayScale
                ZStack(alignment: .topLeading) {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: w, height: h)
                        .offset(x: size.width / 2 - center.x * w,
                                y: size.height / 2 - center.y * h)
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
            } else {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size.width, height: size.height)
            }
        } else {
            ZStack { Color.black; ProgressView() }
                .frame(width: size.width, height: size.height)
        }
    }

    private func panGesture(viewport: CGSize) -> some Gesture {
        DragGesture()
            .onChanged { value in
                guard zoom100, let image = images[leftID] else { return }
                if dragStart == nil { dragStart = center }
                let w = image.size.width * image.scale / displayScale
                let h = image.size.height * image.scale / displayScale
                guard let start = dragStart, w > 0, h > 0 else { return }
                center = CGPoint(x: min(1, max(0, start.x - value.translation.width / w)),
                                 y: min(1, max(0, start.y - value.translation.height / h)))
            }
            .onEnded { _ in dragStart = nil }
    }

    private func load(_ id: String) async {
        guard images[id] == nil, let source = sources.first(where: { $0.id == id }) else { return }
        let url = source.url
        let image = await Task.detached(priority: .userInitiated) {
            CompareSource.loadImage(at: url)
        }.value
        if let image { images[id] = image }
    }
}

// MARK: - Stats

struct OutputStatsView: View {
    @ObservedObject var session: BurstSession
    @ObservedObject var output: ProcessedOutput

    @State private var image: UIImage?
    @State private var patchCenter = CGPoint(x: 0.5, y: 0.5)
    @State private var patchSize: Double = 48
    @State private var sigma: Double?

    private var manifest: CaptureManifestSummary? {
        session.id.flatMap { SceneCorpus.loadManifestSummary(burstID: $0) }
    }

    private var reference: CapturedPhoto? {
        ((session.photos as? Set<CapturedPhoto>) ?? []).min { $0.sequenceIndex < $1.sequenceIndex }
    }

    var body: some View {
        List {
            Section(header: Text("Noise patch"),
                    footer: Text("Tap a flat, evenly lit area. Sigma is the luminance standard deviation (0-1 scale) of the patch in the displayed output.")) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .overlay(GeometryReader { geo in
                            let scale = geo.size.width / max(1, CGFloat(image.cgImage?.width ?? 1))
                            let side = CGFloat(patchSize) * scale
                            Rectangle()
                                .stroke(Color.yellow, lineWidth: 2)
                                .frame(width: side, height: side)
                                .position(x: patchCenter.x * geo.size.width,
                                          y: patchCenter.y * geo.size.height)
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onEnded { v in
                                    patchCenter = CGPoint(x: min(1, max(0, v.location.x / geo.size.width)),
                                                          y: min(1, max(0, v.location.y / geo.size.height)))
                                    recompute()
                                })
                        })
                    Slider(value: $patchSize, in: 8...160, step: 8) { Text("Patch") }
                        .onChange(of: patchSize) { _ in recompute() }
                    Text("Patch \(Int(patchSize)) px")
                        .font(.caption)
                    if let sigma {
                        Text(String(format: "Noise sigma: %.5f  (%.2f / 255)", sigma, sigma * 255))
                            .font(.headline)
                    } else {
                        Text("Noise sigma: pick a patch").foregroundColor(.secondary)
                    }
                } else {
                    Text("Output image not available").foregroundColor(.secondary)
                }
            }

            Section(header: Text("Capture")) {
                let frameCount = manifest?.frames?.count ?? Int(session.totalFrames)
                Text("Frames: \(frameCount)")
                if let t = manifest?.captureDurationSeconds {
                    Text(String(format: "Capture time: %.2f s", t))
                } else {
                    Text("Capture time: n/a").foregroundColor(.secondary)
                }
                if let ref = reference {
                    Text(String(format: "Reference: ISO %.0f, %.4f s (1/%.0f)",
                                ref.iso, ref.exposure, ref.exposure > 0 ? 1 / ref.exposure : 0))
                }
                if let thermal = manifest?.frames?.compactMap({ $0.thermalState }).last {
                    Text("Thermal state: \(thermal)")
                } else {
                    Text("Thermal state: n/a").foregroundColor(.secondary)
                }
                if let settings = output.decodedSettings {
                    Text("Processed with \(min(settings.maxFrameCount, frameCount)) frame limit, \(settings.toneCurve.rawValue) curve")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("Output Stats")
        .task {
            guard let url = output.toneMappedFileURL ?? output.previewFileURL else { return }
            let img = await Task.detached { CompareSource.loadImage(at: url) }.value
            image = img
            recompute()
        }
    }

    private func recompute() {
        guard let cg = image?.cgImage else { return }
        let side = CGFloat(patchSize)
        let rect = CGRect(x: patchCenter.x * CGFloat(cg.width) - side / 2,
                          y: patchCenter.y * CGFloat(cg.height) - side / 2,
                          width: side, height: side)
        Task.detached {
            let value = NoiseStats.sigma(of: cg, in: rect)
            await MainActor.run { sigma = value }
        }
    }
}
