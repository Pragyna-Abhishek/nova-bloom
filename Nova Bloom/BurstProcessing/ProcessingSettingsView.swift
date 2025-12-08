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

                Section(header: Text("Pipeline")) {
                    Toggle("Bayer merge (own RAW stack)", isOn: $settings.useBayerMerge)
                    Toggle("Align frames (handheld)", isOn: $settings.alignFrames)
                }

                Section(header: Text("Rendering"),
                        footer: Text("Full resolution merges and renders the whole 12 MP mosaic (slower, more memory). Chroma denoise is strong by design; luma denoise is gentle and keeps texture.")) {
                    Toggle("Full resolution", isOn: $settings.fullResolution)
                    RenderSlider(title: "Chroma denoise", value: $settings.chromaDenoise)
                    RenderSlider(title: "Luma denoise", value: $settings.lumaDenoise)
                    RenderSlider(title: "Sharpness", value: $settings.sharpness)
                    RenderSlider(title: "Shadow lift", value: $settings.shadowLift)
                    RenderSlider(title: "Contrast", value: $settings.contrast)
                    RenderSlider(title: "Keep light colour (warmth)", value: $settings.warmth)
                    Toggle("Remove hot pixels", isOn: $settings.removeHotPixels)
                    Picker("Render engine", selection: $settings.renderEngine) {
                        Text("Nova").tag(ProcessingSettings.RenderEngine.nova)
                        Text("Apple RAW (merged DNG)").tag(ProcessingSettings.RenderEngine.apple)
                    }
                    Toggle("Write merged DNG", isOn: $settings.writeMergedDNG)
                    Toggle("Save to Photos", isOn: $settings.saveToPhotos)
                }

                Section(header: Text("Experimental")) {
                    Toggle("Handheld super-resolution", isOn: $settings.superResolution)
                    Toggle("ML denoise", isOn: $settings.mlDenoise)
                    Toggle("Low-light denoise (auto)", isOn: $settings.lowLightDenoise)
                }

                Section(header: Text("Debug")) {
                    Toggle("Write debug dumps", isOn: $settings.debugDumps)
                }

                Section(header: Text("Alignment")) {
                    Toggle("Use IMU seed", isOn: $settings.enableIMUSeed)
                    Toggle("Local optical refinement", isOn: $settings.enableLocalAlignment)
                    VStack(alignment: .leading, spacing: 6) {
                        Slider(value: $settings.motionRobustness, in: 1.5...6, step: 0.1) {
                            Text("Motion robustness")
                        }
                        Text(String(format: "Down-weight pixels differing from the reference by > %.1f sigma (lower = stricter)", settings.motionRobustness))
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

/// 0...1 slider with its current value underneath.
private struct RenderSlider: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Slider(value: $value, in: 0...1, step: 0.05) { Text(title) }
            Text(String(format: "%@: %.2f", title, value))
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}
