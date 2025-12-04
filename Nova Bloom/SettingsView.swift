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

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Burst")) {
                    Stepper(value: $manager.burstCount, in: 1...100) {
                        Text("Frames: \(manager.burstCount)")
                    }
                    Stepper(value: $manager.highlightFrameCount, in: 1...3) {
                        Text("Highlight frames: \(manager.highlightFrameCount)")
                    }
                    Stepper(value: $manager.highlightExposureBias, in: -2...2, step: 0.5) {
                        Text("Highlight EV bias: \(manager.highlightExposureBias, specifier: "%.1f")")
                    }
                    VStack(alignment: .leading) {
                        Text("Anchor share: \(Int(manager.anchorFrameRatio * 100))%")
                        Slider(value: $manager.anchorFrameRatio, in: 0.7...0.95, step: 0.01)
                    }
                }

                Section(header: Text("Underexposed Sweep")) {
                    Stepper(value: $manager.baseExposureBias, in: -4...0, step: 0.25) {
                        Text("Base EV bias: \(manager.baseExposureBias, specifier: "%.2f")")
                    }
                    Stepper(value: $manager.exposureStepPerFrame, in: -1...0.5, step: 0.1) {
                        Text("EV step per frame: \(manager.exposureStepPerFrame, specifier: "%.1f")")
                    }
                    Toggle("Add 50 ms pause between frames", isOn: Binding(
                        get: { manager.chunkDelay > 0 },
                        set: { manager.chunkDelay = $0 ? 0.05 : 0.0 }
                    ))
                }
                .disabled(manager.useCustomPlan)

                Section(header: Text("Anchor Frames (fast shutter)")) {
                    Stepper(value: $manager.anchorShutterSeconds, in: 1.0/60.0...60.0, step: 0.01) {
                        Text(String(format: "Stepper: %.2fs", manager.anchorShutterSeconds))
                    }
                    HStack {
                        Text("Shutter (s)")
                        Spacer()
                        TextField("Seconds",
                                  text: doubleStringBinding(for: $manager.anchorShutterSeconds, minimum: 1.0/120.0, maximum: 60.0))
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Stepper(value: $manager.anchorISOValue, in: 400...1600, step: 100) {
                        Text("ISO: \(Int(manager.anchorISOValue))")
                    }
                }
                .disabled(manager.useCustomPlan)

                Section(header: Text("Long Exposure Frames")) {
                    Stepper(value: $manager.longExposureShutterSeconds, in: 0.1...60.0, step: 0.1) {
                        Text(String(format: "Stepper: %.2fs", manager.longExposureShutterSeconds))
                    }
                    HStack {
                        Text("Shutter (s)")
                        Spacer()
                        TextField("Seconds",
                                  text: doubleStringBinding(for: $manager.longExposureShutterSeconds, minimum: 0.1, maximum: 60.0))
                            .keyboardType(.decimalPad)
                            .textInputAutocapitalization(.never)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    Stepper(value: $manager.longExposureISOValue, in: 400...2000, step: 100) {
                        Text("ISO: \(Int(manager.longExposureISOValue))")
                    }
                    Text(String(format: "Device max supported shutter ≈ %.2fs", manager.maxSupportedExposureSeconds))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .disabled(manager.useCustomPlan)

                Section(header: Text("High ISO Reserve")) {
                    Stepper(value: $manager.highISOFrameCount, in: 0...4) {
                        Text("High ISO frames: \(manager.highISOFrameCount)")
                    }
                    Stepper(value: $manager.highISOValue, in: 1600...6400, step: 200) {
                        Text("High ISO value: \(Int(manager.highISOValue))")
                    }
                    .disabled(manager.highISOFrameCount == 0)
                }
                .disabled(manager.useCustomPlan)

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

                Section(header: Text("RAW")) {
                    Toggle("Attempt RAW capture (if device supports)", isOn: $manager.tryRaw)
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
