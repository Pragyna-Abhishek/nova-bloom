//
//  main.swift
//  nbproc
//
//  Runs the app's Bayer pipeline (BayerPipeline.run, same source files as the app) on a burst
//  folder pulled from the phone, on the Mac. Development only: the app itself processes on-device.
//
//  nbproc <burst-dir> [--out DIR] [--settings FILE.json] [--set key=value ...] [--apple]
//
//  Writes stack/single renders, apple_single.jpg (Apple's CIRAWFilter develop of the reference DNG,
//  with --apple) and report.json (settings, timings, merge stats) into the output directory.
//

import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let burstPath = args.first, !burstPath.hasPrefix("-") else {
    fail("usage: nbproc <burst-dir> [--out DIR] [--settings FILE.json] [--set key=value ...] [--apple]")
}
args.removeFirst()
let burstDir = URL(fileURLWithPath: burstPath).standardizedFileURL
var outDir = burstDir.appendingPathComponent("nbproc", isDirectory: true)
var settingsFile: URL?
var overrides: [(String, String)] = []
var appleDevelop = false
while !args.isEmpty {
    let flag = args.removeFirst()
    switch flag {
    case "--out": outDir = URL(fileURLWithPath: args.removeFirst()).standardizedFileURL
    case "--settings": settingsFile = URL(fileURLWithPath: args.removeFirst())
    case "--set":
        let kv = args.removeFirst().split(separator: "=", maxSplits: 1).map(String.init)
        guard kv.count == 2 else { fail("--set expects key=value") }
        overrides.append((kv[0], kv[1]))
    case "--apple": appleDevelop = true
    default: fail("unknown flag \(flag)")
    }
}

// Settings: defaults (or a JSON file), then key=value overrides through the Codable form.
var settings = ProcessingSettings()
if let settingsFile {
    guard let data = try? Data(contentsOf: settingsFile),
          let decoded = try? JSONDecoder().decode(ProcessingSettings.self, from: data) else { fail("bad settings file") }
    settings = decoded
}
if !overrides.isEmpty {
    var dict = (try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))) as! [String: Any]
    for (key, value) in overrides {
        guard dict[key] != nil else { fail("unknown setting \(key); known: \(dict.keys.sorted().joined(separator: ", "))") }
        if let b = Bool(value) { dict[key] = b }
        else if let d = Double(value) { dict[key] = d }
        else { dict[key] = value }
    }
    settings = try JSONDecoder().decode(ProcessingSettings.self, from: JSONSerialization.data(withJSONObject: dict))
}
settings.saveToPhotos = false

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let frames = BayerPipeline.loadFrames(directory: burstDir)
guard !frames.isEmpty else { fail("no Bayer frames (frame_NNN.json + .cfa or .lsb/.dng) in \(burstDir.path)") }
if MetalContext.shared == nil {
    FileHandle.standardError.write("warning: no Metal library (set NOVA_METALLIB); using CPU paths\n".data(using: .utf8)!)
}
let calibrationURL = burstDir.deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("calibration/noise.json")
let calibration: NoiseCalibration? = {
    guard let data = try? Data(contentsOf: calibrationURL) else { return nil }
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    return try? decoder.decode(NoiseCalibration.self, from: data)
}()

let profiler = ProcessingProfiler()
let started = Date()
let output: BayerPipelineOutput
do {
    guard let result = try await BayerPipeline.run(frames: frames, settings: settings, calibration: calibration,
                                                   profiler: profiler, directory: outDir,
                                                   progress: { p in print("  \(p.message)") }) else {
        fail("pipeline returned no output")
    }
    output = result
} catch {
    fail("pipeline failed: \(error)")
}

// Stable names so successive runs overwrite instead of piling up.
func publish(_ url: URL?, as name: String) -> String? {
    guard let url else { return nil }
    let target = outDir.appendingPathComponent(name + "." + url.pathExtension)
    if url.standardizedFileURL != target {
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.moveItem(at: url, to: target)
    }
    return target.lastPathComponent
}
var files: [String: String] = [:]
if let stack = output.stack {
    files["stack"] = publish(stack.toneMappedURL, as: "stack")
    files["stack_preview"] = publish(stack.previewURL, as: "stack_preview")
    files["stack_linear"] = publish(stack.linearURL, as: "stack_linear")
}
if let single = output.single {
    files["single"] = publish(single.toneMappedURL, as: "single")
    files["single_preview"] = publish(single.previewURL, as: "single_preview")
    files["single_linear"] = publish(single.linearURL, as: "single_linear")
}
files["merged_dng"] = publish(output.mergedDNG, as: "merged")
if let half = output.halfRes {
    files["halfres"] = publish(half.toneMappedURL, as: "halfres")
}

// Apple's own raw develop of the same reference DNG: a colour/tone oracle for our renderer.
if appleDevelop, let filter = CIRAWFilter(imageURL: output.reference.dngURL) {
    filter.isDraftModeEnabled = false
    if let image = filter.outputImage,
       let space = CGColorSpace(name: CGColorSpace.displayP3),
       let cg = CIContext().createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: space) {
        let url = outDir.appendingPathComponent("apple_single.jpg")
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
            CGImageDestinationFinalize(dest)
            files["apple_single"] = url.lastPathComponent
        }
    }
}

struct Report: Encodable {
    var burst: String
    var frames: Int
    var referenceIndex: Int
    var framesMerged: Int
    var meanEffectiveN: Double
    var notes: String
    var seconds: Double
    var stageSeconds: [String: Double]
    var files: [String: String]
    var settings: ProcessingSettings
    var metal: Bool
}
let report = Report(burst: burstDir.lastPathComponent, frames: frames.count, referenceIndex: output.reference.index,
                    framesMerged: output.framesMerged, meanEffectiveN: output.meanEffectiveN, notes: output.notes,
                    seconds: Date().timeIntervalSince(started), stageSeconds: profiler.totals, files: files,
                    settings: settings, metal: MetalContext.shared != nil)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
try encoder.encode(report).write(to: outDir.appendingPathComponent("report.json"))
print(String(data: try encoder.encode(report), encoding: .utf8)!)
