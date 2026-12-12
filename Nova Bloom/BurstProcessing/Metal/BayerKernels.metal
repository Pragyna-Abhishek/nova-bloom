//
//  BayerKernels.metal
//  Nova Bloom
//
//  Full-resolution raw decode and robust streaming merge (Phases 3-5). These mirror the
//  pure-Swift reference in BayerMath.swift (BayerCPU.decodeFull, BayerMerge, CPUFullResAccumulator);
//  keep the two in sync. Parameter structs contain only 4-byte scalars (or structs of them) so
//  Swift structs with the same field order have identical layout.
//
//  Buffers are one float per CFA site of the active area, row major, index = y * width + x.
//  Per-frame pipeline: decodeFull -> warpFrame -> outlierZ2 -> accumulateFrame; the reference
//  frame skips warp/outlier (it is decoded into the reference buffer and accumulated directly).
//  finalizeFull writes the result in place (merged -> sumWX, variance -> sumW, n_eff -> sumA2V).
//

#include <metal_stdlib>
using namespace metal;

constant float kInvalid = -1e9f;
constant float kInvalidThreshold = -1e8f;
constant int kPoolRadius = 2;

struct FullDecodeParams {
    uint bufferWidth;
    uint bufferHeight;
    uint cropX;
    uint cropY;
    uint width;
    uint height;
    // Black level and 1/(white-black) per 2x2 position (y * 2 + x) of the cropped mosaic.
    float black0, black1, black2, black3;
    float invRange0, invRange1, invRange2, invRange3;
    float gain;
    uint hasHotMask;
};

kernel void decodeFull(device const ushort *cfa [[buffer(0)]],
                       device const uint *hot [[buffer(1)]],
                       constant FullDecodeParams &p [[buffer(2)]],
                       device float *out [[buffer(3)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    const float black[4] = { p.black0, p.black1, p.black2, p.black3 };
    const float invRange[4] = { p.invRange0, p.invRange1, p.invRange2, p.invRange3 };
    uint pos = (gid.y & 1u) * 2u + (gid.x & 1u);
    uint bx = p.cropX + gid.x, by = p.cropY + gid.y;
    uint idx = by * p.bufferWidth + bx;
    float raw = float(cfa[idx]);
    bool isHot = p.hasHotMask != 0 && ((hot[idx >> 5] >> (idx & 31u)) & 1u) != 0;
    if (isHot) {
        // Replace by the mean of the non-hot same-colour neighbours at distance 2.
        const int2 offs[4] = { int2(-2, 0), int2(2, 0), int2(0, -2), int2(0, 2) };
        float sum = 0.0f;
        float n = 0.0f;
        for (int k = 0; k < 4; k++) {
            int nx = int(bx) + offs[k].x;
            int ny = int(by) + offs[k].y;
            if (nx < 0 || ny < 0 || nx >= int(p.bufferWidth) || ny >= int(p.bufferHeight)) continue;
            uint nidx = uint(ny) * p.bufferWidth + uint(nx);
            if (((hot[nidx >> 5] >> (nidx & 31u)) & 1u) != 0) continue;
            sum += float(cfa[nidx]);
            n += 1.0f;
        }
        if (n > 0.0f) raw = sum / n;
    }
    out[gid.y * p.width + gid.x] = (raw - black[pos]) * invRange[pos] * p.gain;
}

struct NoiseParams {
    float gain;
    float shotS;
    // Read-noise variance per 2x2 position (y * 2 + x).
    float readVar0, readVar1, readVar2, readVar3;
};

static inline float sampleVariance(constant NoiseParams &n, float signal, uint pos)
{
    const float rv[4] = { n.readVar0, n.readVar1, n.readVar2, n.readVar3 };
    return max(n.gain * n.shotS * max(signal, 0.0f) + n.gain * n.gain * rv[pos], 1e-12f);
}

struct FieldParams {
    uint hasField;
    uint tileSize;
    uint tilesX;
    uint tilesY;
};

/// Bilinear interpolation of tile vectors/confidence at half-res pixel `half` (see AlignmentField.sample).
static inline void sampleField(constant FieldParams &f,
                               device const float2 *vectors,
                               device const float *confidence,
                               uint2 half2,
                               thread float2 &vec,
                               thread float &conf)
{
    vec = float2(0.0f);
    conf = 1.0f;
    if (f.hasField == 0) return;
    float2 g = (float2(half2) + 0.5f) / float(f.tileSize) - 0.5f;
    float2 gf = floor(g);
    float2 fr = g - gf;
    int x0 = int(gf.x), y0 = int(gf.y);
    int xa = clamp(x0, 0, int(f.tilesX) - 1), xb = clamp(x0 + 1, 0, int(f.tilesX) - 1);
    int ya = clamp(y0, 0, int(f.tilesY) - 1), yb = clamp(y0 + 1, 0, int(f.tilesY) - 1);
    float w00 = (1.0f - fr.x) * (1.0f - fr.y), w10 = fr.x * (1.0f - fr.y);
    float w01 = (1.0f - fr.x) * fr.y, w11 = fr.x * fr.y;
    uint i00 = uint(ya) * f.tilesX + uint(xa), i10 = uint(ya) * f.tilesX + uint(xb);
    uint i01 = uint(yb) * f.tilesX + uint(xa), i11 = uint(yb) * f.tilesX + uint(xb);
    vec = vectors[i00] * w00 + vectors[i10] * w10 + vectors[i01] * w01 + vectors[i11] * w11;
    conf = clamp(confidence[i00] * w00 + confidence[i10] * w10 + confidence[i01] * w01 + confidence[i11] * w11, 0.0f, 1.0f);
}

struct WarpParams {
    uint width;
    uint height;
    float satThreshold;      // decoded units (satLevel * gain)
    uint pad;
    FieldParams field;
};

/// Samples the decoded moving frame on the same-colour lattice at (X>>1, Y>>1) + vector (half-res
/// units): bilinear over the 4 surrounding same-colour sites. Clipped and out-of-frame taps are
/// dropped and the weights renormalised; sites without a valid tap get kInvalid.
kernel void warpFrame(device const float *frame [[buffer(0)]],
                      device float *warped [[buffer(1)]],
                      device const float2 *vectors [[buffer(2)]],
                      device const float *confidence [[buffer(3)]],
                      constant WarpParams &p [[buffer(4)]],
                      uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    float2 vec;
    float conf;
    sampleField(p.field, vectors, confidence, gid >> 1, vec, conf);
    float u = float(gid.x >> 1) + vec.x;
    float v = float(gid.y >> 1) + vec.y;
    float fu = floor(u), fv = floor(v);
    float fx = u - fu, fy = v - fv;
    int i0 = int(fu), j0 = int(fv);
    int px = int(gid.x & 1u), py = int(gid.y & 1u);
    float covered = 0.0f, accum = 0.0f;
    for (int dj = 0; dj < 2; dj++) {
        for (int di = 0; di < 2; di++) {
            float wt = (di == 0 ? 1.0f - fx : fx) * (dj == 0 ? 1.0f - fy : fy);
            if (wt <= 1e-6f) continue;
            int tx = px + 2 * (i0 + di);
            int ty = py + 2 * (j0 + dj);
            if (tx < 0 || ty < 0 || tx >= int(p.width) || ty >= int(p.height)) continue;
            float s = frame[uint(ty) * p.width + uint(tx)];
            if (s >= p.satThreshold) continue;
            covered += wt;
            accum += wt * s;
        }
    }
    warped[gid.y * p.width + gid.x] = covered >= 1e-3f ? accum / covered : kInvalid;
}

struct OutlierParams {
    uint width;
    uint height;
    uint pad0, pad1;
    NoiseParams ref;
    NoiseParams frame;
};

/// z^2 = (warped - ref)^2 / (var_ref + var_frame), -1 where either sample is invalid or the
/// reference is clipped. Written to `z2`.
kernel void outlierZ2(device const float *warped [[buffer(0)]],
                      device const float *ref [[buffer(1)]],
                      device float *z2 [[buffer(2)]],
                      constant OutlierParams &p [[buffer(3)]],
                      uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    float m = warped[i], r = ref[i];
    float out = -1.0f;
    // Reference clip threshold: 0.98 * reference gain.
    if (m >= kInvalidThreshold && r < 0.98f * p.ref.gain) {
        uint pos = (gid.y & 1u) * 2u + (gid.x & 1u);
        float signal = 0.5f * (m + r);
        float v = sampleVariance(p.ref, signal, pos) + sampleVariance(p.frame, signal, pos);
        float d = m - r;
        out = d * d / v;
    }
    z2[i] = out;
}

struct AccumParams {
    uint width;
    uint height;
    float satThreshold;
    uint hasReject;
    float rejectK;
    uint pad0, pad1, pad2;
    FieldParams field;
    NoiseParams noise;
};

static inline float outlierWeight(float t, float k)
{
    if (t <= k) return 1.0f;
    if (t >= 2.0f * k) return 0.0f;
    float s = (t - k) / k;
    return 1.0f - s * s * (3.0f - 2.0f * s);
}

/// Adds one (warped) frame to the accumulators: a = confidence * outlierWeight, w = a / var;
/// sumWX += w x, sumW += w, sumA2V += a^2 / var.
kernel void accumulateFrame(device const float *warped [[buffer(0)]],
                            device const float *z2 [[buffer(1)]],
                            device float *sumWX [[buffer(2)]],
                            device float *sumW [[buffer(3)]],
                            device float *sumA2V [[buffer(4)]],
                            device const float2 *vectors [[buffer(5)]],
                            device const float *confidence [[buffer(6)]],
                            constant AccumParams &p [[buffer(7)]],
                            uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    float value = warped[i];
    if (value < kInvalidThreshold || value >= p.satThreshold) return;

    float2 vec;
    float a;
    sampleField(p.field, vectors, confidence, gid >> 1, vec, a);
    if (p.hasReject != 0) {
        float sum = 0.0f, n = 0.0f, sum3 = 0.0f, n3 = 0.0f;
        int x0 = max(0, int(gid.x) - kPoolRadius), x1 = min(int(p.width) - 1, int(gid.x) + kPoolRadius);
        int y0 = max(0, int(gid.y) - kPoolRadius), y1 = min(int(p.height) - 1, int(gid.y) + kPoolRadius);
        for (int yy = y0; yy <= y1; yy++) {
            for (int xx = x0; xx <= x1; xx++) {
                float z = z2[uint(yy) * p.width + uint(xx)];
                if (z >= 0.0f) {
                    sum += z; n += 1.0f;
                    if (abs(xx - int(gid.x)) <= 1 && abs(yy - int(gid.y)) <= 1) { sum3 += z; n3 += 1.0f; }
                }
            }
        }
        if (n > 0.0f) {
            // Larger of the 5x5 and 3x3 means (mirrors BayerMerge.pooledOutlierWeight).
            float m = sum / n;
            if (n3 > 0.0f) m = max(m, sum3 / n3);
            a *= outlierWeight(sqrt(m), p.rejectK);
        }
    }
    if (a <= 0.0f) return;

    float w0 = sumW[i];
    float signal = w0 > 0.0f ? max(sumWX[i] / w0, 0.0f) : max(value, 0.0f);
    uint pos = (gid.y & 1u) * 2u + (gid.x & 1u);
    float variance = sampleVariance(p.noise, signal, pos);
    float w = a / variance;
    sumWX[i] += w * value;
    sumW[i] += w;
    sumA2V[i] += a * a / variance;
}

struct FinalizeParams {
    uint width;
    uint height;
    uint pad0, pad1;
    NoiseParams ref;
};

/// In place: sumWX <- merged value (reference value where nothing valid was seen), sumW <- merged
/// variance, sumA2V <- n_eff = var_ref / var_merged.
kernel void finalizeFull(device float *sumWX [[buffer(0)]],
                         device float *sumW [[buffer(1)]],
                         device float *sumA2V [[buffer(2)]],
                         device const float *ref [[buffer(3)]],
                         constant FinalizeParams &p [[buffer(4)]],
                         uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint i = gid.y * p.width + gid.x;
    uint pos = (gid.y & 1u) * 2u + (gid.x & 1u);
    float refVar = sampleVariance(p.ref, ref[i], pos);
    float w = sumW[i];
    float value, variance;
    if (w > 0.0f) {
        value = sumWX[i] / w;
        variance = max(sumA2V[i] / (w * w), 1e-14f);
    } else {
        value = ref[i];
        variance = refVar;
    }
    sumWX[i] = value;
    sumW[i] = variance;
    sumA2V[i] = refVar / variance;
}
