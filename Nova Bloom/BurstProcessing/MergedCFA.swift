//
//  MergedCFA.swift
//  Nova Bloom
//
//  Contract between the merge (Phase 5) and the full-resolution renderer (Phase 6).
//

import Foundation

/// A merged full-resolution Bayer mosaic in linear sensor units.
struct MergedCFA {
    /// Active-area size (e.g. 4032 x 3024); the crop margins of the raw buffer are already removed.
    var width: Int
    var height: Int
    /// CFA pattern of the cropped mosaic, e.g. "BGGR".
    var pattern: String
    /// Row-major linear samples: black-subtracted, divided by (white - black), exposure-normalised
    /// to the reference frame. May be slightly negative (no clipping at zero) or above 1.
    var samples: [Float]
    /// Per-pixel variance of the merged value, same layout and units as `samples`.
    var variance: [Float]
    /// Mean effective number of frames per pixel (1 = a single frame).
    var meanEffectiveN: Float
    var framesMerged: Int
    /// Per-pixel n_eff = var_ref / var_merged. Only filled when NOVA_DUMP_EFFN is set (debug).
    var effectiveN: [Float]? = nil
}

struct FullResRenderOutput {
    var previewURL: URL?
    var toneMappedURL: URL?
    var linearURL: URL?
    var width: Int
    var height: Int
}
