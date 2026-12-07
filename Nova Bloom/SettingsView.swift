//
//  SettingsView.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import SwiftUI

struct SettingsView: View {
    @ObservedObject var manager: CameraManager
    @Environment(\.presentationMode) var presentationMode
    @AppStorage(BurstStorage.deleteRawAfterProcessingKey) private var deleteRawAfterProcessing = true
    @AppStorage(CameraPreferences.autoProcessKey) private var autoProcess = true
    @AppStorage(CameraPreferences.saveToPhotosKey) private var saveToPhotos = true
    @State private var storageSummary: String?

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Photos"),
                        footer: Text("Like a camera: after the burst is saved it is stacked in the background and the finished photo is added to your Photos library. Turn off Process automatically to stack bursts yourself from the Photos list. Diagnostics and calibration bursts are never processed automatically.")) {
                    Toggle("Process automatically", isOn: $autoProcess)
                    Toggle("Save to Photos", isOn: $saveToPhotos)
                        .onChange(of: saveToPhotos) { _, on in if on { PhotosExport.requestAuthorizationIfNeeded() } }
                }

                Section(header: Text("Burst"),
                        footer: Text("Default capture is a fixed-exposure Bayer RAW burst. With auto night exposure the shutter, ISO and frame count come from metering (still or tripod: up to the device's longest shutter and 8 s up to the Tripod length (24, 48 or 60 s) in total; handheld: shutter capped by hand shake; Auto uses the gyro to tell) and Frames is the minimum cap, the night plan may use up to 30 frames handheld, 30/60/75 on a tripod (Standard/Long/Extra long, about 50 MB per frame); otherwise every frame uses the Anchor shutter/ISO (or the Manual Exposure values if locked). Focus and white balance are locked for the burst.")) {
                    Stepper(value: $manager.burstCount, in: 1...100) {
                        Text(nightPlanActive ? "Frames: \(manager.burstCount) (night plan up to \(max(manager.burstCount, manager.nightPlanFrameCap)))" : "Frames: \(manager.burstCount)")
                    }
                    Picker("Start delay", selection: $manager.startDelay) {
                        ForEach(StartDelay.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Stability", selection: $manager.stabilityMode) {
                        ForEach(StabilityMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if manager.stabilityMode != .handheld {
                        Picker("Tripod length", selection: $manager.tripodLength) {
                            ForEach(TripodLength.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    Toggle("Auto night exposure", isOn: $manager.autoNightPlan)
                    if nightPlanActive {
                        Toggle("Protect highlights", isOn: $manager.protectHighlights)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Night plan").font(.caption.weight(.semibold))
                            Text(manager.autoPlanDescription ?? "Metering…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Toggle("Diagnostics burst (next shutter press)", isOn: $manager.diagnosticsMode)
                    if let summary = manager.lastManifestSummary {
                        Text("Last burst: \(summary)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    Toggle("Add 50 ms pause between frames", isOn: Binding(
                        get: { manager.chunkDelay > 0 },
                        set: { manager.chunkDelay = $0 ? 0.05 : 0.0 }
                    ))
                }

                Section(header: Text("Exposure (all frames)")) {
                    Stepper(value: $manager.anchorShutterSeconds, in: 1.0/120.0...2.0, step: 0.01) {
                        Text(String(format: "Stepper: %.2fs", manager.anchorShutterSeconds))
                    }
                    HStack {
                        Text("Shutter (s)")
                        Spacer()
                        TextField("Seconds",
                                  text: doubleStringBinding(for: $manager.anchorShutterSeconds, minimum: 1.0/1000.0, maximum: 60.0))
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Stepper(value: $manager.anchorISOValue, in: 50...6400, step: 50) {
                        Text("ISO: \(Int(manager.anchorISOValue))")
                    }
                }
                .disabled(manager.useCustomPlan)

                Section {
                    Text(String(format: "Device max supported shutter ≈ %.2fs", manager.maxSupportedExposureSeconds))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Manual Exposure")) {
                    Toggle("Lock ISO", isOn: $manager.manualISOEnabled.animation())
                    Stepper(value: $manager.manualISOValue, in: 50...6400, step: 50) {
                        Text("ISO: \(Int(manager.manualISOValue))")
                    }
                    .disabled(!manager.manualISOEnabled)

                    Toggle("Lock shutter", isOn: $manager.manualShutterEnabled.animation())
                    Stepper(value: $manager.manualShutterSeconds, in: 0.001...1.0, step: 0.005) {
                        Text(String(format: "Shutter: %.3fs", manager.manualShutterSeconds))
                    }
                    .disabled(!manager.manualShutterEnabled)
                }

                Section(header: Text("RAW"),
                        footer: manager.proRAWSupported
                            ? Text("Experimental ProRAW burst: the same fixed-exposure sequence saved as Apple ProRAW DNGs. They are already demosaiced, so no Bayer merge runs; processing uses the single-frame path.")
                            : nil) {
                    Toggle("Attempt RAW capture (if device supports)", isOn: $manager.tryRaw)
                    if manager.proRAWSupported {
                        Toggle("ProRAW burst (experimental)", isOn: $manager.captureProRAW)
                            .disabled(!manager.tryRaw || manager.isBursting)
                    }
                    Text("Available RAW types: \(manager.photoOutputAvailableRawTypesDescription)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Custom Exposure Plan")) {
                    Toggle("Use custom exposure plan", isOn: $manager.useCustomPlan)
                    Text("When enabled, the custom plan overrides the automatic anchor/long configuration.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if manager.useCustomPlan {
                        ForEach($manager.customPlanEntries) { $entry in
                            VStack(alignment: .leading, spacing: 8) {
                                Picker("Role", selection: $entry.role) {
                                    ForEach(CaptureRole.allCases) { role in
                                        Text(role.displayName).tag(role)
                                    }
                                }
                                .pickerStyle(.menu)
                                Stepper(value: $entry.frameCount, in: 1...50) {
                                    Text("Frames: \(entry.frameCount)")
                                }
                                HStack {
                                    Text("EV Bias")
                                    Spacer()
                                    TextField("EV", text: doubleStringBinding(for: $entry.evBias))
                                        .keyboardType(.numbersAndPunctuation)
                                        .multilineTextAlignment(.trailing)
                                        .frame(width: 80)
                                }
                                HStack {
                                    Text("ISO")
                                    Spacer()
                                    TextField("ISO", text: doubleStringBinding(for: $entry.iso, minimum: 50, maximum: 25600))
                                        .keyboardType(.numberPad)
                                        .multilineTextAlignment(.trailing)
                                        .frame(width: 80)
                                }
                                HStack {
                                    Text("Shutter (s)")
                                    Spacer()
                                    TextField("Seconds", text: doubleStringBinding(for: $entry.shutter, minimum: 0.001, maximum: 60))
                                        .keyboardType(.decimalPad)
                                        .multilineTextAlignment(.trailing)
                                        .frame(width: 80)
                                }
                                HStack {
                                    Spacer()
                                    Button(role: .destructive) {
                                        if let idx = manager.customPlanEntries.firstIndex(where: { $0.id == entry.id }) {
                                            manager.customPlanEntries.remove(at: idx)
                                        }
                                    } label: {
                                        Label("Remove", systemImage: "trash")
                                            .font(.caption)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.red)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        Button("Add Plan Row") {
                            manager.customPlanEntries.append(CustomExposureEntry())
                        }
                    }
                }

                Section(header: Text("Calibration")) {
                    Button("Calibrate noise (cover the lens)") {
                        manager.captureCalibration()
                    }
                    .disabled(manager.isBursting)
                    if let text = manager.calibrationSummary {
                        Text(text).font(.caption).foregroundColor(.secondary)
                    }
                    Button("Capture Dark Frame") {
                        manager.captureDarkFrame()
                    }
                    if let name = manager.darkFrameFileName,
                       let date = manager.darkFrameCapturedAt {
                        Text("Latest: \(name) – \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text("No dark frame captured yet")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("Storage"),
                        footer: Text("A frame takes about \(DiskBudget.format(DiskBudget.bytesPerFrameEstimate)) (DNG plus its dropped low bits). With this on, a successfully processed burst loses its raw frames and keeps the merged DNG, the photo and the capture notes; it can't be reprocessed. A burst that would leave under \(DiskBudget.format(DiskBudget.reserveBytes)) free is shortened or refused.")) {
                    Toggle("Free space after processing: delete raw frames, keep the merged DNG and photo",
                           isOn: $deleteRawAfterProcessing)
                    if let storageSummary {
                        Text(storageSummary).font(.caption).foregroundColor(.secondary)
                    }
                }

                Section {
                    Button("Close") { presentationMode.wrappedValue.dismiss() }
                }

                if let warning = manager.exposureWarning {
                    Section {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                        Text("Try reducing the requested shutter duration or EV so it stays within the camera's limits.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("Capture Settings")
            .onAppear {
                manager.refreshNightPlan()
                refreshStorageSummary()
            }
            .onChange(of: manager.stabilityMode) { _, _ in manager.refreshNightPlan() }
            .onChange(of: manager.tripodLength) { _, _ in manager.refreshNightPlan() }
            .onChange(of: manager.maxISOSetting) { _, _ in manager.refreshNightPlan() }
            .onChange(of: manager.protectHighlights) { _, _ in manager.refreshNightPlan() }
            .onChange(of: manager.burstCount) { _, _ in manager.refreshNightPlan() }
            .onChange(of: manager.autoNightPlan) { _, _ in manager.refreshNightPlan() }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        hideKeyboard()
                    }
                }
            }
        }
    }
}

private extension SettingsView {
    func refreshStorageSummary() {
        DispatchQueue.global(qos: .utility).async {
            let captures = BurstStorage.recursiveSize(of: FrameStore.capturesRoot)
            let processed = BurstStorage.recursiveSize(of: FrameStore.documents.appendingPathComponent("processed"))
            let free = DiskBudget.availableBytes().map { DiskBudget.format($0) } ?? "unknown"
            let text = "Bursts \(DiskBudget.format(captures)), processed images \(DiskBudget.format(processed)), \(free) free"
            DispatchQueue.main.async { storageSummary = text }
        }
    }

    var nightPlanActive: Bool {
        manager.autoNightPlan && !manager.useCustomPlan && !manager.manualISOEnabled && !manager.manualShutterEnabled
    }

    func doubleStringBinding(for value: Binding<Double>, minimum: Double? = nil, maximum: Double? = nil) -> Binding<String> {
        Binding<String>(
            get: {
                formattedString(for: value.wrappedValue)
            },
            set: { newValue in
                let sanitized = newValue.replacingOccurrences(of: ",", with: ".")
                guard !sanitized.isEmpty else { return }
                if let doubleValue = Double(sanitized) {
                    var clamped = doubleValue
                    if let min = minimum { clamped = max(min, clamped) }
                    if let max = maximum { clamped = min(max, clamped) }
                    value.wrappedValue = clamped
                }
            }
        )
    }

    func formattedString(for value: Double) -> String {
        if abs(value.rounded() - value) < 0.0001 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.3f", value)
    }
}

#if canImport(UIKit)
private extension View {
    func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
#endif
