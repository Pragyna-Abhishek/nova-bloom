//
//  ProcessingSettingsView.swift
//  Nova Bloom
//

import SwiftUI

struct ProcessingSettingsView: View {
    @Binding var settings: ProcessingSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("General")) {
                    Stepper(value: $settings.maxFrameCount, in: 3...32) {
                        Text("Frames: \(settings.maxFrameCount)")
                    }
                    Picker("Output", selection: $settings.outputFormat) {
                        ForEach(ProcessingSettings.OutputFormat.allCases) { format in
                            Text(format.rawValue.uppercased()).tag(format)
                        }
                    }
                }

                Section(header: Text("Alignment")) {
                    Toggle("Use IMU seed", isOn: $settings.enableIMUSeed)
                    Toggle("Local optical refinement", isOn: $settings.enableLocalAlignment)
                    VStack(alignment: .leading, spacing: 6) {
                        Slider(value: $settings.motionRejectionThreshold, in: 0.02...0.5, step: 0.01) {
                            Text("Motion cutoff")
                        }
                        Text(String(format: "Reject frames when residual > %.2f", settings.motionRejectionThreshold))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section(header: Text("Denoising")) {
                    Toggle("Enable VST", isOn: $settings.enableVST)
                    Slider(value: $settings.denoiseStrength, in: 0.1...1.0) {
                        Text("Strength")
                    }
                    Text(String(format: "Strength: %.2f", settings.denoiseStrength))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("Tone Mapping")) {
                    Slider(value: $settings.toneMapExposure, in: -2...2, step: 0.1) {
                        Text("Exposure")
                    }
                    Slider(value: $settings.toneMapHighlights, in: 0...0.8, step: 0.05) {
                        Text("Highlights")
                    }
                    Slider(value: $settings.toneMapShadows, in: 0...0.8, step: 0.05) {
                        Text("Shadows")
                    }
                    Picker("Curve", selection: $settings.toneCurve) {
                        ForEach(ProcessingSettings.ToneCurve.allCases) { curve in
                            Text(curve.rawValue.capitalized).tag(curve)
                        }
                    }
                }
            }
            .navigationTitle("Processing Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }
}


