//
//  MetalContext.swift
//  Nova Bloom
//
//  Shared Metal device, command queue, shader library and compute pipeline cache.
//

import Foundation
import Metal

final class MetalContext {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary

    private var pipelines: [String: MTLComputePipelineState] = [:]
    private let lock = NSLock()

    /// nil when no Metal device or shader library is available (e.g. unsupported simulator).
    /// Outside the app bundle (the nbproc tool) the library comes from `NOVA_METALLIB`.
    static let shared: MetalContext? = MetalContext()
        ?? ProcessInfo.processInfo.environment["NOVA_METALLIB"].flatMap { MetalContext(libraryURL: URL(fileURLWithPath: $0)) }

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        self.device = device
        self.queue = queue
        self.library = library
    }

    /// Loads a precompiled metallib instead of the app bundle's default library (command-line tests).
    init?(libraryURL: URL) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(URL: libraryURL) else { return nil }
        self.device = device
        self.queue = queue
        self.library = library
    }

    func pipeline(named name: String) throws -> MTLComputePipelineState {
        lock.lock(); defer { lock.unlock() }
        if let cached = pipelines[name] { return cached }
        guard let function = library.makeFunction(name: name) else {
            throw NSError(domain: "MetalContext", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing Metal function \(name)"])
        }
        let state = try device.makeComputePipelineState(function: function)
        pipelines[name] = state
        return state
    }

    /// Commits the command buffer and suspends until the GPU finishes, without blocking a thread.
    func run(_ commandBuffer: MTLCommandBuffer) async throws {
        // GPU work submitted from the background is rejected by iOS.
        await AppActivity.waitUntilActive()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            commandBuffer.addCompletedHandler { _ in continuation.resume() }
            commandBuffer.commit()
        }
        if commandBuffer.status == .error {
            throw commandBuffer.error ?? NSError(domain: "MetalContext", code: -2,
                                                 userInfo: [NSLocalizedDescriptionKey: "GPU command failed"])
        }
    }

    func makeTexture(width: Int, height: Int, format: MTLPixelFormat = .rgba32Float) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite]
        d.storageMode = .shared
        return device.makeTexture(descriptor: d)
    }

    /// Reads a 4-channel float32 texture back as interleaved floats.
    func readback(_ texture: MTLTexture) -> [Float] {
        var out = [Float](repeating: 0, count: texture.width * texture.height * 4)
        out.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: texture.width * 16,
                             from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return out
    }
}
