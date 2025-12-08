//
//  BurstAligner.swift
//  Nova Bloom
//
//  Phase 4: top-level alignment API for the processing pipeline.
//

import Foundation

enum BurstAligner {
    /// Luma pyramid from a CFA plane (see `LumaPyramid.make`).
    static func buildPyramid(cfa: [UInt16], info: BayerFrameInfo) -> LumaPyramid {
        LumaPyramid.make(cfa: cfa, info: info)
    }

    static func buildPyramid(cfaData: Data, info: BayerFrameInfo) -> LumaPyramid? {
        LumaPyramid.make(cfaData: cfaData, info: info)
    }

    /// Aligns `moving` to `reference`. Vectors are in half-resolution pixels (reference p <-> moving p + v).
    /// `noiseVariance` is the expected per-pixel variance of the base-level luma (normalized 0-1 units),
    /// e.g. `reference.expectedNoiseVariance(info:)`. Border tiles whose displaced window leaves the image
    /// and tiles that do not match get confidence 0.
    static func align(reference: LumaPyramid, moving: LumaPyramid, seed: GyroSeed?, noiseVariance: Float,
                      config: TileAlignerConfig = TileAlignerConfig()) -> AlignmentField {
        TileAligner.align(reference: reference, moving: moving, seed: seed, noiseVariance: noiseVariance, config: config).field
    }

    /// Same as `align` but also returns the global motion estimate (for diagnostics).
    static func alignDetailed(reference: LumaPyramid, moving: LumaPyramid, seed: GyroSeed?, noiseVariance: Float,
                              config: TileAlignerConfig = TileAlignerConfig()) -> AlignmentResult {
        TileAligner.align(reference: reference, moving: moving, seed: seed, noiseVariance: noiseVariance, config: config)
    }
}
