//
//  BayerPipeline.swift
//  Nova Bloom
//
//  The Bayer burst pipeline without Core Data: burst folder frames -> reference selection ->
//  alignment -> robust merge -> render. `BurstProcessor.processBayer` (app) and the `nbproc`
//  command-line tool (tools/nbproc, runs on the Mac against bursts pulled from the phone) both
//  call `run`, so what is tuned on the Mac is exactly what ships.
//

import Foundation

/// Plug-in point for Phase 4: returns the alignment of frame `n` (position among the used frames)
/// relative to the reference, or nil for identity.
typealias BayerAlignmentProvider = (Int, BayerFrameInfo) async -> AlignmentField?

/// A frame that has a raw Bayer plane (legacy `.cfa`, or DNG + `.lsb` residual, see `RawFrameCodec`)
/// and a usable sidecar.
struct BayerBurstFrame {
    let index: Int
    var info: BayerFrameInfo
    /// The raw-plane file named by the sidecar (`.cfa` or `.lsb`).
    let cfaURL: URL
    let dngURL: URL

    /// The full buffer plane (`bufferWidth x bufferHeight` UInt16 words). A legacy `.cfa` is memory
    /// mapped, an `.lsb` frame is decoded from its DNG (about 20 ms on a Mac, 25 MB heap).
    func loadCFA() throws -> Data {
        try RawFrameCodec.loadPlane(rawURL: cfaURL, dngURL: dngURL)
    }
}

struct BayerPipelineOutput {
    var stack: FullResRenderOutput?
    var single: FullResRenderOutput?
    /// Half-resolution fallback render (fullResolution off or renderer unavailable).
    var halfRes: RawRenderer.Output?
    var reference: BayerBurstFrame
    var framesMerged: Int
    var meanEffectiveN: Double
    var notes: String
    /// Merged mosaic as a DNG (settings.writeMergedDNG), editable in Photos / Lightroom.
    var mergedDNG: URL?
}

enum BayerPipeline {
    /// Loads sidecars of every frame_NNN.json in a burst directory (no Core Data).
    static func loadFrames(directory: URL) -> [BayerBurstFrame] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let samples: [(Int, URL)] = names.compactMap { name in
            guard name.hasPrefix("frame_"), name.hasSuffix(".json"),
                  let index = Int(name.dropFirst(6).dropLast(5)) else { return nil }
            let dng = directory.appendingPathComponent(name).deletingPathExtension().appendingPathExtension("dng")
            return (index, dng)
        }.sorted { $0.0 < $1.0 }
        return loadFrames(samples: samples)
    }

    /// `samples`: (sequence index, DNG url); the sidecar and the raw-plane file live next to the DNG.
    static func loadFrames(samples: [(Int, URL)]) -> [BayerBurstFrame] {
        let decoder = JSONDecoder()
        var frames: [BayerBurstFrame] = []
        for (index, url) in samples {
            let dir = url.deletingLastPathComponent()
            let sidecar = url.deletingPathExtension().appendingPathExtension("json")
            guard let data = try? Data(contentsOf: sidecar),
                  let record = try? decoder.decode(CaptureFrameRecord.self, from: data),
                  let info = BayerFrameInfo.make(from: record),
                  let cfaName = record.pixelBuffer.cfaFile else { continue }
            let cfaURL = dir.appendingPathComponent(cfaName)
            guard RawFrameCodec.isAvailable(rawURL: cfaURL, dngURL: url) else { continue }
            frames.append(BayerBurstFrame(index: index, info: info, cfaURL: cfaURL, dngURL: url))
        }
        return frames
    }

    /// Returns nil when there are no usable Bayer frames.
    static func run(frames inputFrames: [BayerBurstFrame],
                    settings: ProcessingSettings,
                    calibration: NoiseCalibration?,
                    profiler: ProcessingProfiler,
                    directory: URL,
                    alignmentProvider: BayerAlignmentProvider? = nil,
                    progress: ((BurstProcessingProgress) -> Void)? = nil) async throws -> BayerPipelineOutput? {
        var frames = inputFrames
        guard let first = frames.first else { return nil }
        // Keep only frames with the same geometry/pattern as the first.
        frames = frames.filter {
            $0.info.bufferWidth == first.info.bufferWidth && $0.info.bufferHeight == first.info.bufferHeight &&
            $0.info.activeWidth == first.info.activeWidth && $0.info.activeHeight == first.info.activeHeight &&
            $0.info.pattern == first.info.pattern
        }
        guard CFALayout.offsets(pattern: first.info.pattern) != nil else { return nil }

        // Exposure sanity: the sensor sometimes delivers a frame (typically frame 0, AE lag) at an ISO/shutter
        // nobody asked for. Such frames are dropped before black estimation, hot pixels and merging, and never
        // become the reference. Planned bracket frames (matching their request) stay and are scaled.
        let exposurePlan = BurstExposure.plan(infos: frames.map(\.info))
        var exposureNote = ""
        if !exposurePlan.excluded.isEmpty {
            let list = exposurePlan.excluded.map { frames[$0].index }
            exposureNote = "; dropped \(list.count) frame(s) with an unrequested exposure (frame \(list.map(String.init).joined(separator: ", ")))"
            if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                for i in exposurePlan.excluded {
                    let f = frames[i].info
                    print("exposure: dropping frame \(frames[i].index) (ISO \(f.iso), \(f.exposure) s, raw scale \(BurstExposure.rawScale(f)) vs dominant \(exposurePlan.dominantScale))")
                }
            }
        }
        // Positions (in the kept list) allowed as reference.
        let keptSet = Set(exposurePlan.used)
        var candidates: [Int] = exposurePlan.referenceCandidates.map { c in exposurePlan.used.firstIndex(of: c)! }
        if keptSet.count != frames.count { frames = exposurePlan.used.map { frames[$0] } }
        if let limit = BayerDebug.maxFrames, limit >= 1, limit < frames.count {   // debug: NOVA_MAX_FRAMES
            frames = Array(frames.prefix(limit))
            candidates = candidates.filter { $0 < limit }
            if candidates.isEmpty { candidates = [0] }
        }

        var calibration = calibration
        // Black pedestal from the data (see BlackLevelEstimator): lowers the calibration / DNG level when the
        // burst's own block means prove it too high. Without a calibration it also stands in as the entry.
        do {
            let info = frames[0].info
            var prior = [Double](repeating: info.blackLevel, count: 4)
            if let blacks = calibration?.blackOffset(iso: info.iso, shutter: info.exposure), blacks.count == 4,
               blacks.allSatisfy({ abs($0 - info.blackLevel) <= 0.03 * (info.whiteLevel - info.blackLevel) }) {
                prior = blacks
            }
            let black = profiler.measure(.load) {
                BlackLevelEstimator.estimate(frames: frames, prior: prior)
            }
            if let black {
                if settings.dataBlackLevel {
                    for i in frames.indices { frames[i].info.blackOverride = black }
                }
                if calibration?.entries.isEmpty ?? true {
                    let entry = NoiseCalibrationEntry(iso: info.iso, shutter: info.exposure, blackMean: black,
                                                      readNoiseVariance: [0, 0, 0, 0], noiseProfile: nil)
                    if var cal = calibration {
                        cal.entries = [entry]
                        calibration = cal
                    } else {
                        calibration = NoiseCalibration(deviceIdentifier: "burst", width: info.bufferWidth,
                                                       height: info.bufferHeight, cfaPattern: info.pattern,
                                                       entries: [entry], hotPixels: [])
                    }
                }
                if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                    print("black: nominal \(info.blackLevel), prior \(prior.map { String(format: "%.2f", $0) }), data \(black.map { String(format: "%.2f", $0) })")
                }
            }
        }


        // Phase 4: with alignment on, the reference is the sharpest of the first 3 frames
        // and every other frame is registered to it per tile (gyro only seeds the search).
        let aligning = settings.alignFrames && alignmentProvider == nil && frames.count > 1
        var refPyramid: LumaPyramid?
        var gyroSamples: [GyroSample] = []
        // `candidates` is every frame unless the exposure plan found mismatched ones.
        var refPos = candidates[min(max(settings.referenceExposureIndex, 0), candidates.count - 1)]
        if aligning {
            progress?(.message("Selecting reference frame", stage: .aligning(0)))
            var pyramids: [LumaPyramid] = []
            let firstCandidates = Array(candidates.prefix(3))
            for pos in firstCandidates {
                let frame = frames[pos]
                guard let data = try? frame.loadCFA(),
                      let pyramid = LumaPyramid.make(cfaData: data, info: frame.info) else { continue }
                pyramids.append(pyramid)
            }
            if pyramids.count == firstCandidates.count {
                let pick = ReferenceSelector.select(from: pyramids, limit: 3)
                refPos = firstCandidates[pick]
                refPyramid = pyramids[pick]
            }
            let motionURL = frames[0].cfaURL.deletingLastPathComponent().appendingPathComponent("motion.json")
            if let data = try? Data(contentsOf: motionURL) { gyroSamples = GyroSeed.decodeSamples(data) }
        }
        // Debug: NOVA_REF_INDEX forces the reference (and its pyramid, which the aligner needs).
        if let forced = BayerDebug.forcedReference, forced >= 0, forced < frames.count {
            refPos = forced
            if aligning {
                let frame = frames[forced]
                if let data = try? frame.loadCFA(), let pyramid = LumaPyramid.make(cfaData: data, info: frame.info) {
                    refPyramid = pyramid
                }
            }
        }
        let reference = frames[refPos]

        // Per-burst hot pixels, folded into the calibration's hot-pixel list that both stackers repair.
        var hotPixelCount = 0
        if settings.removeHotPixels {
            progress?(.message("Finding hot pixels", stage: .loading))
            let hot = profiler.measure(.load) { HotPixelDetector.detect(frames: frames) }
            hotPixelCount = hot.count
            if !hot.isEmpty {
                let info = reference.info
                if var cal = calibration, cal.width == info.bufferWidth, cal.height == info.bufferHeight {
                    cal.hotPixels = Array(Set(cal.hotPixels).union(hot)).sorted()
                    calibration = cal
                } else {
                    calibration = NoiseCalibration(deviceIdentifier: "burst", width: info.bufferWidth,
                                                   height: info.bufferHeight, cfaPattern: info.pattern,
                                                   entries: [], hotPixels: hot)
                }
            }
        }

        func makeStacker() -> BayerStacker {
            if let ctx = MetalContext.shared { return MetalBayerStacker(context: ctx, calibration: calibration) }
            return CPUBayerStacker(calibration: calibration)
        }
        let stacker = makeStacker()

        // The reference is decoded first and stays resident: it merges at identity and is the
        // yardstick of the outlier test for every other frame.
        progress?(.message("Stacking reference frame", stage: .fusing(0)))
        let referenceCFA = try reference.loadCFA()
        try await profiler.measureAsync(.fuse) {
            try await stacker.setReference(cfa: referenceCFA, info: reference.info)
        }
        let robustness: Double? = settings.motionRobustness > 0 ? settings.motionRobustness : nil
        // Partial correction (gain^0.6): full correction quadruples corner noise and looks flatter than
        // Apple's renders, which keep some fall-off (stock shot: corners at 0.16 of the centre).
        let vignette = VignetteRadial.load(dngURL: reference.dngURL)?.scaled(strength: 0.6)

        // Experimental super-resolution (SuperResolution.swift): consumes the same frames and alignment
        // fields as the merge; a failure only drops the feature, never the stack.
        var resolver: MetalSuperResolver?
        var superNote = ""
        if settings.superResolution {
            if let ctx = MetalContext.shared {
                let extraHot = settings.removeHotPixels
                    ? profiler.measure(.load) { HotPixelDetector.detect(frames: frames, maxSamples: 12, sigmas: 3.5) } : []
                let candidate = MetalSuperResolver(context: ctx, calibration: calibration, vignette: vignette,
                                                   extraHotPixels: extraHot)
                do {
                    try await profiler.measureAsync(.fuse) { try await candidate.setReference(cfa: referenceCFA, info: reference.info) }
                    resolver = candidate
                } catch is CancellationError { throw CancellationError() } catch {
                    superNote = "; super-resolution failed: \(error.localizedDescription)"
                }
            } else {
                superNote = "; super-resolution needs Metal"
            }
        }

        let others = frames.enumerated().filter { $0.offset != refPos }
        for (done, entry) in others.enumerated() {
            let (n, frame) = entry
            try Task.checkCancellation()
            progress?(.message("Stacking frame \(done + 2) of \(frames.count)",
                               stage: .fusing(Double(done + 1) / Double(frames.count))))

            let cfa = try frame.loadCFA()
            var field: AlignmentField?
            if let alignmentProvider {
                field = try await profiler.measureAsync(.align) { await alignmentProvider(n, frame.info) }
            } else if let refPyramid, let moving = LumaPyramid.make(cfaData: cfa, info: frame.info) {
                progress?(.message("Aligning frame \(done + 2) of \(frames.count)",
                                   stage: .aligning(Double(done) / Double(frames.count))))
                let info = frame.info
                let refTime = reference.info.photoTimestamp
                let samples = gyroSamples
                field = profiler.measure(.align) {
                    let seed = GyroSeed.make(samples: samples, referenceTime: refTime,
                                             frameTime: info.photoTimestamp,
                                             focalLengthPx: GyroSeed.focalLengthPx(equivalent35mm: 24,
                                                                                   imageWidth: refPyramid.levels[0].width,
                                                                                   imageHeight: refPyramid.levels[0].height),
                                             width: refPyramid.levels[0].width,
                                             height: refPyramid.levels[0].height)
                    // A resting phone: the attitude seed only drifts (see StillGuard), so search around zero and
                    // keep tile vectors from jumping away from the burst-wide translation.
                    let still = ProcessInfo.processInfo.environment["NOVA_NO_STILLGUARD"] == nil
                        && StillGuard.isStill(samples: samples, from: refTime, to: info.photoTimestamp)
                    let raw = BurstAligner.align(reference: refPyramid, moving: moving, seed: still ? nil : seed,
                                                 noiseVariance: refPyramid.expectedNoiseVariance(info: reference.info))
                    guard still else { return raw }
                    let guarded = StillGuard.apply(to: raw)
                    if ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                        print("still guard: frame t=\(info.photoTimestamp) replaced \(guarded.replaced) of \(raw.vectors.count) tile vectors")
                    }
                    return guarded.field
                }
            }
            try Task.checkCancellation()
            if let field, ProcessInfo.processInfo.environment["NOVA_DEBUG"] != nil {
                print("align frame \(frame.index): \(BayerPipeline.describe(field))")
            }

            // Raw-domain gain (shutter x analog gain), not ISO x shutter: the raw stops scaling above ~ISO 430.
            let gain = BurstExposure.gain(from: frame.info, to: reference.info)
            try await profiler.measureAsync(.fuse) {
                try await stacker.add(cfa: cfa, info: frame.info, gain: gain, field: field, robustness: robustness)
                if let active = resolver {
                    do { try await active.add(cfa: cfa, info: frame.info, gain: gain, field: field, robustness: robustness) }
                    catch is CancellationError { throw CancellationError() }
                    catch { resolver = nil; superNote = "; super-resolution failed: \(error.localizedDescription)" }
                }
            }
        }
        try Task.checkCancellation()

        progress?(.message("Finalizing merge", stage: .fusing(1.0)))
        var merged = try await stacker.finalize()
        var superRes: SuperResResult?
        if let active = resolver {
            do { superRes = try await profiler.measureAsync(.fuse) { try await active.finalize() } }
            catch is CancellationError { throw CancellationError() }
            catch { superNote = "; super-resolution failed: \(error.localizedDescription)" }
            resolver = nil
        }
        // Unique per run: outputs of different bursts share the processed/ directory.
        let run = "\(reference.cfaURL.deletingLastPathComponent().lastPathComponent.prefix(8))-\(Int(Date().timeIntervalSince1970))"
        var notes = "Stack of \(merged.framesMerged) frames (full resolution, mean effective N \(String(format: "%.1f", merged.meanEffectiveN)), \(hotPixelCount) hot pixels repaired)\(exposureNote)"
        if BayerDebug.dumpEffN != nil {
            BayerDebug.writeEffN(merged, to: directory.appendingPathComponent("\(run)-effn.png"))
        }
        // The DNG gets the uncorrected mosaic: it carries the vignetting opcode for the raw developer.
        var mergedDNG: URL?
        if settings.writeMergedDNG || settings.renderEngine == .apple {
            progress?(.message("Writing merged DNG", stage: .finishing))
            let url = directory.appendingPathComponent("\(run)-merged.dng")
            do {
                _ = try MergedDNGWriter.write(merged: merged, reference: reference, to: url)
                mergedDNG = url
            } catch {
                notes += "; merged DNG failed: \(error.localizedDescription)"
            }
        }
        vignette?.apply(to: &merged)
        superRes?.matchPedestal(to: merged)

        var output = BayerPipelineOutput(reference: reference, framesMerged: merged.framesMerged,
                                         meanEffectiveN: Double(merged.meanEffectiveN), notes: notes,
                                         mergedDNG: mergedDNG)

        progress?(.message("Rendering", stage: .finishing))
        let orientation = RawRenderer.orientation(ofImageAt: reference.dngURL)

        // Full-resolution path: own demosaic/render of the merged mosaic. Falls back to the
        // half-resolution preview renderer when disabled or while the renderer isn't available.
        if settings.renderEngine == .apple, let dng = mergedDNG {
            // Apple's raw engine develops the merged DNG (its colour, vignetting, tone and NR).
            let developed = try profiler.measure(.render) {
                var options = AppleRawDevelop.Options()
                options.exposure = AppleRawDevelop.autoExposureEV(dngURL: dng) + Float(settings.toneMapExposure)
                return try AppleRawDevelop.develop(dngURL: dng, options: options, directory: directory, label: "\(run)-stack")
            }
            output.stack = FullResRenderOutput(previewURL: developed.previewURL, toneMappedURL: developed.heicURL,
                                               linearURL: nil, width: developed.width, height: developed.height)
            output.notes += " (Apple raw engine)"
            embedMetadata([output.stack], frames: frames, framesMerged: merged.framesMerged, reference: reference)
            return output
        }

        if settings.fullResolution {
            do {
                output.stack = try await profiler.measureAsync(.render) {
                    try await FullResRenderer.renderAsync(merged: merged, info: reference.info, settings: settings,
                                                          orientation: orientation, directory: directory, label: "\(run)-stack",
                                                          superRes: superRes)
                }
                if superRes != nil { output.notes += "; super-resolution on" }
                output.notes += superNote
                if settings.writeSingleFrameBaseline {
                    progress?(.message("Rendering single-frame baseline", stage: .finishing))
                    output.single = try await renderSingleFrameBaseline(
                        reference: reference, referenceCFA: referenceCFA, stacker: makeStacker(),
                        settings: settings, orientation: orientation, directory: directory, profiler: profiler,
                        vignette: vignette, label: "\(run)-single")
                }
                embedMetadata([output.stack, output.single], frames: frames, framesMerged: merged.framesMerged,
                              reference: reference)
                return output
            } catch let error as NSError where isRendererUnavailable(error) {
                // Renderer not implemented yet: use the half-resolution path below.
            }
        }

        guard let halfRes = merged.halfResPlanes() else { return nil }
        output.halfRes = try profiler.measure(.render) {
            try RawRenderer().render(merged: halfRes, info: reference.info, settings: settings,
                                     orientation: orientation, directory: directory)
        }
        return output
    }

    /// One-line summary of an alignment field (debug): confident tile share, median vector, spread.
    static func describe(_ f: AlignmentField) -> String {
        let idx = f.confidence.indices.filter { f.confidence[$0] > 0.5 }
        guard !idx.isEmpty else { return "no confident tiles (0 of \(f.confidence.count))" }
        let xs = idx.map { f.vectors[$0].x }.sorted(), ys = idx.map { f.vectors[$0].y }.sorted()
        let mx = xs[xs.count / 2], my = ys[ys.count / 2]
        let spread = idx.map { hypot(f.vectors[$0].x - mx, f.vectors[$0].y - my) }.sorted()
        let meanConf = f.confidence.reduce(0, +) / Float(f.confidence.count)
        return String(format: "conf>0.5 %d/%d (mean conf %.2f), median shift (%.2f, %.2f) px, spread p50 %.2f p90 %.2f max %.2f",
                      idx.count, f.confidence.count, meanConf, mx, my, spread[spread.count / 2],
                      spread[Int(Float(spread.count - 1) * 0.9)], spread.last ?? 0)
    }

    /// Writes the reference frame's capture metadata (date, camera, lens, ISO, per-frame shutter, "N x t s"
    /// description) into the tone-mapped outputs. Failures leave the file as rendered.
    private static func embedMetadata(_ outputs: [FullResRenderOutput?], frames: [BayerBurstFrame],
                                      framesMerged: Int, reference: BayerBurstFrame) {
        let urls = outputs.compactMap { $0?.toneMappedURL }
        guard !urls.isEmpty else { return }
        let exposures = frames.map(\.info.exposure)
        let total = framesMerged == exposures.count
            ? exposures.reduce(0, +)
            : Double(framesMerged) * reference.info.exposure
        OutputMetadata.embed(into: urls, referenceDNG: reference.dngURL, iso: reference.info.iso,
                             shutter: reference.info.exposure, framesMerged: framesMerged, totalExposure: total)
    }

    /// True for the "not implemented" error thrown by the placeholder `FullResRenderer`.
    static func isRendererUnavailable(_ error: NSError) -> Bool {
        error.domain == "FullResRenderer" && error.code == -1
    }

    /// Merges just the reference frame (N = 1, same decode and merge code as the stack) and renders
    /// it with label "single" so it can be compared against the stack in the same renderer.
    /// A failure here must not lose the stack result, so non-cancellation errors yield nil.
    private static func renderSingleFrameBaseline(reference: BayerBurstFrame,
                                                  referenceCFA: Data,
                                                  stacker: BayerStacker,
                                                  settings: ProcessingSettings,
                                                  orientation: Int32,
                                                  directory: URL,
                                                  profiler: ProcessingProfiler,
                                                  vignette: VignetteRadial?,
                                                  label: String) async throws -> FullResRenderOutput? {
        do {
            try await stacker.setReference(cfa: referenceCFA, info: reference.info)
            var single = try await stacker.finalize()
            vignette?.apply(to: &single)
            return try await profiler.measureAsync(.render) {
                try await FullResRenderer.renderAsync(merged: single, info: reference.info, settings: settings,
                                                      orientation: orientation, directory: directory, label: label)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }
}
