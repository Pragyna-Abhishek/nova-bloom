//
//  main.swift
//  dneval
//
//  Compares, on the held-out synthetic noisy tiles dumped by train.py (runs/<name>/eval), the PSNR of
//    noisy input | classic DenoiseCPU (app default look) | learned (CPU reference) | learned (Metal)
//    | learned + light classic (what the app runs with mlDenoise = true)
//  and checks CPU reference vs Metal. Built from the app sources by tools/denoiser/build_eval.sh.
//
//  dneval <eval-dir> [--no-gpu]
//

import Foundation

func readF32(_ path: String) -> [Float] {
    guard let d = FileManager.default.contents(atPath: path) else { fatalError("missing \(path)") }
    return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}

let args = CommandLine.arguments
guard args.count >= 2 else { fatalError("usage: dneval <eval-dir> [--no-gpu]") }
let dir = args[1]
let useGPU = !args.contains("--no-gpu")
let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: dir + "/meta.json"))) as! [String: Any]
let size = meta["size"] as! Int
let items = meta["items"] as! [[String: Any]]
guard let weights = DenoiserWeights.shared else { fatalError("no weights (set NOVA_DENOISER)") }
let gpu = useGPU ? MetalContext.shared.flatMap { LearnedDenoiser.make(context: $0) } : nil
var rp = RenderParams(settings: ProcessingSettings())
rp.mlDenoise = false
let lightRP = LearnedDenoiser.classicParams(after: rp)

func psnr(_ a: RGBAImage, _ clean: [Float]) -> Double {
    var se = 0.0, n = 0.0
    for y in 8..<(size - 8) { for x in 8..<(size - 8) { for c in 0..<3 {
        let d = Double(a.data[(y * size + x) * 4 + c] - clean[c * size * size + y * size + x]); se += d * d; n += 1
    } } }
    return 10 * log10(1.0 / (se / n))
}

var byLevel: [Int: [[Double]]] = [:]
var worstGPU: Float = 0
var sumSq = 0.0, sumN = 0.0
for it in items {
    let id = it["id"] as! Int, level = it["level"] as! Int
    let clean = readF32("\(dir)/clean_\(id).f32"), noisy = readF32("\(dir)/noisy_\(id).f32"), alpha = readF32("\(dir)/alpha_\(id).f32")
    var img = RGBAImage(width: size, height: size)
    for i in 0..<(size * size) {
        for c in 0..<3 { img.data[i * 4 + c] = noisy[c * size * size + i] }
        img.data[i * 4 + 3] = alpha[i]
    }
    let classic = DenoiseCPU.denoise(img, params: rp)
    let ml = LearnedDenoiserCPU.denoise(img, weights: weights)
    let mlLight = DenoiseCPU.denoise(ml, params: lightRP)
    var row = [psnr(img, clean), psnr(classic, clean), psnr(ml, clean), psnr(mlLight, clean)]
    if let gpu {
        let g = try await gpu.denoise(img)
        var worst: Float = 0
        for y in 16..<(size - 16) { for x in 16..<(size - 16) { for c in 0..<3 {
            let i = (y * size + x) * 4 + c
            let d = abs(g.data[i] - ml.data[i]) / max(alpha[y * size + x], 1e-6)   // in units of sigma
            worst = max(worst, d); sumSq += Double(d * d); sumN += 1
        } } }
        worstGPU = max(worstGPU, worst)
        row.append(psnr(g, clean))
    }
    byLevel[level, default: []].append(row)
}
print("level  noisy  classic  ml-cpu  ml+light" + (gpu != nil ? "  ml-gpu" : ""))
for level in byLevel.keys.sorted() {
    let rows = byLevel[level]!
    let m = (0..<rows[0].count).map { j in rows.map { $0[j] }.reduce(0, +) / Double(rows.count) }
    print(String(format: "%d      ", level) + m.map { String(format: "%6.2f ", $0) }.joined(separator: " "))
}
if gpu != nil { print("max |GPU - CPU reference| in the interior = \(worstGPU) sigma, rms \((sumSq / max(sumN, 1)).squareRoot()) sigma") }
