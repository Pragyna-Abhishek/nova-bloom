//
//  SuperResKernels.metal
//  Nova Bloom
//
//  Experimental handheld multi-frame super-resolution / joint demosaic (Wronski et al. 2019,
//  "Handheld Multi-Frame Super-Resolution"), simplified. These kernels mirror the pure-Swift
//  reference in SuperResolution.swift (CPUSuperResolver); keep the two in sync. Parameter structs
//  contain only 4-byte scalars (or structs of them) so Swift structs with the same field order have
//  identical layout.
//
//  Why a gather: every output pixel (full resolution, reference grid) collects the raw Bayer samples
//  of each frame that fall near its position mapped into that frame (p + 2 * vector, the tile vectors
//  are in half-resolution pixels). One thread owns one output pixel, so no atomics are needed.
//  Each sample is weighted by an anisotropic Gaussian whose covariance follows the local gradient
//  structure tensor of the reference (narrow across edges, stretched along them, wide in flat noisy
//  areas), by the alignment confidence, by a robustness term against the reference and by inverse
//  variance. Accumulating all three colours per pixel gives a demosaiced RGB image directly.
//
//  Per frame: srDecode -> srBin -> srBlur -> srRobust -> srSplat. The reference additionally runs
//  srTensor (its structure tensor) once. srFinalize turns the accumulators into value / trust /
//  variance in place.
//
//  Buffers: full-resolution planes are one float per site, row major, index = y * width + x. Colour
//  planes (num, den, wv) are three such planes back to back (R, G, B). Half-resolution buffers are
//  float4 per 2x2 block. Channel codes: 0 = R, 1 = G, 2 = B; "pos" = (y & 1) * 2 + (x & 1).
//

#include <metal_stdlib>
using namespace metal;

constant float kSRInvalid = -1e9f;
constant float kSRInvalidThreshold = -1e8f;

struct SRVignette {
    uint enabled;
    float k0, k1, k2, k3, k4;
    float cx, cy;        // optical centre in pixels
    float invM2;         // 1 / (distance to the farthest corner)^2
    float strength;      // exponent on the gain
};

static inline float srVignetteGain(constant SRVignette &v, float x, float y)
{
    if (v.enabled == 0) return 1.0f;
    float dx = x - v.cx, dy = y - v.cy;
    float r2 = (dx * dx + dy * dy) * v.invM2;
    float g = 1.0f + r2 * (v.k0 + r2 * (v.k1 + r2 * (v.k2 + r2 * (v.k3 + r2 * v.k4))));
    return v.strength == 1.0f ? g : pow(max(g, 1e-3f), v.strength);
}

struct SRNoise {
    float shotS;
    float readR, readG, readB;   // read-noise variance per colour (normalised units, before the gain)
    float gain;                  // exposure gain of the frame (reference scale / frame scale)
};

/// Variance of a decoded sample with signal `signal` after exposure gain and vignette gain `g`:
/// (gain g) S x + (gain g)^2 O (see MergeNoise.variance, applied with the effective gain).
static inline float srVar(constant SRNoise &n, float effGain, float signal, int ch)
{
    float rv = ch == 0 ? n.readR : (ch == 1 ? n.readG : n.readB);
    return max(effGain * n.shotS * max(signal, 0.0f) + effGain * effGain * rv, 1e-12f);
}

// MARK: decode

struct SRDecodeParams {
    uint bufferWidth, bufferHeight, cropX, cropY, width, height;
    float black0, black1, black2, black3;
    float invRange0, invRange1, invRange2, invRange3;
    float gain;
    uint hasHotMask;
    float satThreshold;      // decoded units (satLevel * gain)
    uint pad;
    SRVignette vig;
};

/// Black level, exposure gain and vignette gain; hot pixels and clipped samples become kSRInvalid
/// (super-resolution skips them instead of using the interpolated repair value).
kernel void srDecode(device const ushort *cfa [[buffer(0)]],
                     device const uint *hot [[buffer(1)]],
                     constant SRDecodeParams &p [[buffer(2)]],
                     device float *out [[buffer(3)]],
                     uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    const float black[4] = { p.black0, p.black1, p.black2, p.black3 };
    const float invRange[4] = { p.invRange0, p.invRange1, p.invRange2, p.invRange3 };
    uint pos = (gid.y & 1u) * 2u + (gid.x & 1u);
    uint idx = (p.cropY + gid.y) * p.bufferWidth + p.cropX + gid.x;
    bool isHot = p.hasHotMask != 0 && ((hot[idx >> 5] >> (idx & 31u)) & 1u) != 0;
    float v = (float(cfa[idx]) - black[pos]) * invRange[pos] * p.gain;
    if (isHot || v >= p.satThreshold) {
        out[gid.y * p.width + gid.x] = kSRInvalid;
    } else {
        out[gid.y * p.width + gid.x] = v * srVignetteGain(p.vig, float(gid.x) + 0.5f, float(gid.y) + 0.5f);
    }
}

// MARK: half-resolution colour bins

struct SRBinParams {
    uint width, height;           // full resolution
    uint ch0, ch1, ch2, ch3;      // colour code at pos 0...3
};

/// 2x2 block -> (R, G mean, B, valid). A block with any invalid site is marked invalid (all zero).
kernel void srBin(device const float *frame [[buffer(0)]],
                  constant SRBinParams &p [[buffer(1)]],
                  device float4 *bins [[buffer(2)]],
                  uint2 gid [[thread_position_in_grid]])
{
    uint hw = p.width / 2, hh = p.height / 2;
    if (gid.x >= hw || gid.y >= hh) return;
    const uint ch[4] = { p.ch0, p.ch1, p.ch2, p.ch3 };
    float sum[3] = { 0.0f, 0.0f, 0.0f }, n[3] = { 0.0f, 0.0f, 0.0f };
    bool valid = true;
    for (uint dy = 0; dy < 2; dy++) {
        for (uint dx = 0; dx < 2; dx++) {
            float v = frame[(gid.y * 2 + dy) * p.width + gid.x * 2 + dx];
            if (v < kSRInvalidThreshold) { valid = false; continue; }
            uint c = ch[dy * 2 + dx];
            sum[c] += v;
            n[c] += 1.0f;
        }
    }
    float4 o = float4(0.0f);
    if (valid) o = float4(sum[0] / n[0], sum[1] / n[1], sum[2] / n[2], 1.0f);
    bins[gid.y * hw + gid.x] = o;
}

struct SRBlurParams {
    uint hw, hh;
    uint mode;                    // 0: w = valid fraction, 1 (reference): w = vignette gain at the block centre
    uint pad;
    SRVignette vig;
};

/// 3x3 mean of the valid bins around each bin (a 6x6 pixel footprint).
kernel void srBlur(device const float4 *bins [[buffer(0)]],
                   constant SRBlurParams &p [[buffer(1)]],
                   device float4 *blurred [[buffer(2)]],
                   uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;
    float3 sum = float3(0.0f);
    float n = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int x = int(gid.x) + dx, y = int(gid.y) + dy;
            if (x < 0 || y < 0 || x >= int(p.hw) || y >= int(p.hh)) continue;
            float4 b = bins[uint(y) * p.hw + uint(x)];
            if (b.w < 0.5f) continue;
            sum += b.xyz;
            n += 1.0f;
        }
    }
    float3 mean = n > 0.0f ? sum / n : float3(0.0f);
    float w = p.mode == 0 ? n / 9.0f : srVignetteGain(p.vig, float(gid.x) * 2.0f + 1.0f, float(gid.y) * 2.0f + 1.0f);
    blurred[gid.y * p.hw + gid.x] = float4(mean, w);
}

// MARK: field

struct SRField {
    uint hasField, tileSize, tilesX, tilesY;
};

/// Bilinear interpolation of tile vectors/confidence at half-res pixel `half2` (AlignmentField.sample).
static inline void srSampleField(constant SRField &f, device const float2 *vectors, device const float *confidence,
                                 uint2 half2, thread float2 &vec, thread float &conf)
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

static inline float srOutlierWeight(float t, float k)
{
    if (t <= k) return 1.0f;
    if (t >= 2.0f * k) return 0.0f;
    float s = (t - k) / k;
    return 1.0f - s * s * (3.0f - 2.0f * s);
}

// MARK: kernel shape (structure tensor of the reference)

struct SRTensorParams {
    uint hw, hh;
    float wbR, wbG, wbB;         // white-balance gains for the luma used by the gradients
    SRNoise noise;
    float edgeLo, edgeHi;        // edge SNR where the kernel starts / finishes switching to "detail"
    float sigmaDetail, sigmaFlat;
    float stretch, shrink;
};

static inline float srBinLuma(device const float4 *bins, constant SRTensorParams &p, int x, int y)
{
    x = clamp(x, 0, int(p.hw) - 1);
    y = clamp(y, 0, int(p.hh) - 1);
    float4 b = bins[uint(y) * p.hw + uint(x)];
    return b.w < 0.5f ? 0.0f : 0.25f * p.wbR * b.x + 0.5f * p.wbG * b.y + 0.25f * p.wbB * b.z;
}

/// Per half-res block of the reference: inverse covariance (a, b, c of [[a b][b c]]) of the Gaussian
/// kernel and its area 2 pi sigma1 sigma2.
kernel void srTensor(device const float4 *bins [[buffer(0)]],
                     device const float4 *sig [[buffer(1)]],
                     constant SRTensorParams &p [[buffer(2)]],
                     device float4 *tensor [[buffer(3)]],
                     uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;
    int cx = int(gid.x), cy = int(gid.y);
    float ixx = 0.0f, ixy = 0.0f, iyy = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            int x = cx + dx, y = cy + dy;
            float gx = (srBinLuma(bins, p, x + 1, y - 1) + 2.0f * srBinLuma(bins, p, x + 1, y) + srBinLuma(bins, p, x + 1, y + 1)
                      - srBinLuma(bins, p, x - 1, y - 1) - 2.0f * srBinLuma(bins, p, x - 1, y) - srBinLuma(bins, p, x - 1, y + 1)) * 0.125f;
            float gy = (srBinLuma(bins, p, x - 1, y + 1) + 2.0f * srBinLuma(bins, p, x, y + 1) + srBinLuma(bins, p, x + 1, y + 1)
                      - srBinLuma(bins, p, x - 1, y - 1) - 2.0f * srBinLuma(bins, p, x, y - 1) - srBinLuma(bins, p, x + 1, y - 1)) * 0.125f;
            ixx += gx * gx; ixy += gx * gy; iyy += gy * gy;
        }
    }
    ixx *= 1.0f / 9.0f; ixy *= 1.0f / 9.0f; iyy *= 1.0f / 9.0f;

    // Noise of the Sobel gradients (variance 12/64 of the binned luma variance) is removed from the
    // tensor's diagonal; its square root is the unit of the edge SNR.
    float4 s = sig[gid.y * p.hw + gid.x];
    float g = s.w;
    float vy = 0.0625f * p.wbR * p.wbR * srVar(p.noise, g, s.x, 0)
             + 0.125f * p.wbG * p.wbG * srVar(p.noise, g, s.y, 1)
             + 0.0625f * p.wbB * p.wbB * srVar(p.noise, g, s.z, 2);
    float vg = 0.1875f * vy;
    ixx -= vg; iyy -= vg;

    float tr = ixx + iyy;
    float disc = sqrt(0.25f * (ixx - iyy) * (ixx - iyy) + ixy * ixy);
    float l1 = max(0.5f * tr + disc, 0.0f);
    float l2 = max(0.5f * tr - disc, 0.0f);
    float edge = smoothstep(p.edgeLo, p.edgeHi, sqrt(l1 / max(vg, 1e-20f)));
    float an = l1 > 0.0f ? sqrt(max(l1 - l2, 0.0f) / (l1 + l2 + 1e-30f)) : 0.0f;

    float2 e1 = float2(ixy, l1 - ixx);
    if (dot(e1, e1) < 1e-30f) e1 = ixx >= iyy ? float2(1.0f, 0.0f) : float2(0.0f, 1.0f);
    e1 = normalize(e1);
    float sp = mix(p.sigmaFlat, p.sigmaDetail / (1.0f + p.shrink * an), edge);     // across the edge
    float sq = mix(p.sigmaFlat, p.sigmaDetail * (1.0f + p.stretch * an), edge);    // along the edge
    float ip = 1.0f / (sp * sp), iq = 1.0f / (sq * sq);
    float a = e1.x * e1.x * ip + e1.y * e1.y * iq;
    float b = e1.x * e1.y * (ip - iq);
    float c = e1.y * e1.y * ip + e1.x * e1.x * iq;
    tensor[gid.y * p.hw + gid.x] = float4(a, b, c, 6.2831853f * sp * sq);
}

// MARK: robustness

struct SRRobustParams {
    uint hw, hh;
    SRField field;
    SRNoise noise;               // of the moving frame
    float k;                     // outlier threshold in sigma
    float tolerance;             // misalignment tolerance, in half-res pixels
    uint pad0, pad1;
};

/// Robustness of the moving frame against the reference per half-res block: blurred colour
/// difference in units of its noise plus a gradient-proportional misalignment allowance.
kernel void srRobust(device const float4 *refSig [[buffer(0)]],
                     device const float4 *moving [[buffer(1)]],
                     device const float2 *vectors [[buffer(2)]],
                     device const float *confidence [[buffer(3)]],
                     constant SRRobustParams &p [[buffer(4)]],
                     device float *rob [[buffer(5)]],
                     uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.hw || gid.y >= p.hh) return;
    uint i = gid.y * p.hw + gid.x;
    float2 vec;
    float conf;
    srSampleField(p.field, vectors, confidence, gid, vec, conf);
    float u = float(gid.x) + vec.x, v = float(gid.y) + vec.y;
    float fu = floor(u), fv = floor(v);
    float fx = u - fu, fy = v - fv;
    float3 m = float3(0.0f);
    float cov = 0.0f;
    for (int dj = 0; dj < 2; dj++) {
        for (int di = 0; di < 2; di++) {
            float wt = (di == 0 ? 1.0f - fx : fx) * (dj == 0 ? 1.0f - fy : fy);
            int tx = int(fu) + di, ty = int(fv) + dj;
            if (wt <= 1e-6f || tx < 0 || ty < 0 || tx >= int(p.hw) || ty >= int(p.hh)) continue;
            float4 b = moving[uint(ty) * p.hw + uint(tx)];
            if (b.w < 0.5f) continue;
            m += wt * b.xyz;
            cov += wt;
        }
    }
    if (cov < 0.5f) { rob[i] = 0.0f; return; }
    m /= cov;

    float4 r = refSig[i];
    float rc[3] = { r.x, r.y, r.z };
    float mc[3] = { m.x, m.y, m.z };
    // Reference gradient per colour (central differences of the blurred bins, half-res pixels).
    int xl = max(int(gid.x) - 1, 0), xr = min(int(gid.x) + 1, int(p.hw) - 1);
    int yu = max(int(gid.y) - 1, 0), yd = min(int(gid.y) + 1, int(p.hh) - 1);
    float4 gl = refSig[gid.y * p.hw + uint(xl)], gr = refSig[gid.y * p.hw + uint(xr)];
    float4 gu = refSig[uint(yu) * p.hw + gid.x], gd = refSig[uint(yd) * p.hw + gid.x];
    float3 gx = (gr.xyz - gl.xyz) * 0.5f, gy = (gd.xyz - gu.xyz) * 0.5f;
    float gm[3] = { length(float2(gx.x, gy.x)), length(float2(gx.y, gy.y)), length(float2(gx.z, gy.z)) };
    float t2 = 0.0f;
    for (int c = 0; c < 3; c++) {
        float vref = srVar(p.noise, r.w, rc[c], c);
        float vmov = srVar(p.noise, p.noise.gain * r.w, rc[c], c);
        float binFactor = c == 1 ? 0.5f : 1.0f;
        float var = (vref + vmov) * binFactor * (1.0f / 9.0f);
        float tol = p.tolerance * gm[c];
        float d = mc[c] - rc[c];
        t2 += d * d / (var + tol * tol);
    }
    rob[i] = srOutlierWeight(sqrt(t2 * (1.0f / 3.0f)), p.k);
}

// MARK: splat (gather)

struct SRSplatParams {
    uint width, height;
    SRField field;
    uint hasRob;
    uint ch0, ch1, ch2, ch3;     // colour code at pos 0...3
    SRNoise noise;               // of the frame
    int radius;                  // search radius in frame pixels around the mapped position
    float maxDist2;              // taps beyond this Mahalanobis distance are skipped
    float chromaScale2;          // kernel area factor of the sparser R and B samples (sigma^2 ratio to G)
    uint pad0;
};

kernel void srSplat(device const float *frame [[buffer(0)]],
                    device const float4 *sig [[buffer(1)]],
                    device const float4 *tensor [[buffer(2)]],
                    device const float *rob [[buffer(3)]],
                    device const float2 *vectors [[buffer(4)]],
                    device const float *confidence [[buffer(5)]],
                    device float *num [[buffer(6)]],
                    device float *den [[buffer(7)]],
                    device float *wv [[buffer(8)]],
                    constant SRSplatParams &p [[buffer(9)]],
                    uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint hw = p.width / 2;
    uint hi = (gid.y >> 1) * hw + (gid.x >> 1);
    float2 vec;
    float a;
    srSampleField(p.field, vectors, confidence, gid >> 1, vec, a);
    if (p.hasRob != 0) a *= rob[hi];
    if (a <= 1e-4f) return;

    float4 T = tensor[hi];
    float4 s = sig[hi];
    float sg[3] = { s.x, s.y, s.z };
    float g = s.w;
    const uint chOfPos[4] = { p.ch0, p.ch1, p.ch2, p.ch3 };
    float2 q = float2(gid) + 2.0f * vec;
    int qx = int(rint(q.x)), qy = int(rint(q.y));
    float sn[3] = { 0.0f, 0.0f, 0.0f }, sd[3] = { 0.0f, 0.0f, 0.0f }, sv[3] = { 0.0f, 0.0f, 0.0f };
    for (int sy = qy - p.radius; sy <= qy + p.radius; sy++) {
        if (sy < 0 || sy >= int(p.height)) continue;
        for (int sx = qx - p.radius; sx <= qx + p.radius; sx++) {
            if (sx < 0 || sx >= int(p.width)) continue;
            float x = frame[uint(sy) * p.width + uint(sx)];
            if (x < kSRInvalidThreshold) continue;
            float dx = float(sx) - q.x, dy = float(sy) - q.y;
            uint c = chOfPos[(uint(sy) & 1u) * 2u + (uint(sx) & 1u)];
            float d2 = (T.x * dx * dx + 2.0f * T.y * dx * dy + T.z * dy * dy) / (c == 1 ? 1.0f : p.chromaScale2);
            if (d2 > p.maxDist2) continue;
            float v0 = srVar(p.noise, g, sg[c], int(c));
            float vs = srVar(p.noise, p.noise.gain * g, sg[c], int(c));
            float w = exp(-0.5f * d2) * a * (v0 / vs);
            sn[c] += w * x;
            sd[c] += w;
            sv[c] += w * w * vs;
        }
    }
    uint n = p.width * p.height;
    uint i = gid.y * p.width + gid.x;
    for (uint c = 0; c < 3; c++) {
        if (sd[c] <= 0.0f) continue;
        num[c * n + i] += sn[c];
        den[c * n + i] += sd[c];
        wv[c * n + i] += sv[c];
    }
}

struct SRFinalizeParams {
    uint width, height;
    float betaLo, betaHi;        // trust ramp in units of "frames' worth" of kernel coverage
    float chromaScale2;
    uint pad0, pad1, pad2;
};

/// In place: num <- value, den <- trust in 0...1, wv <- variance of the value.
kernel void srFinalize(device float *num [[buffer(0)]],
                       device float *den [[buffer(1)]],
                       device float *wv [[buffer(2)]],
                       device const float4 *tensor [[buffer(3)]],
                       constant SRFinalizeParams &p [[buffer(4)]],
                       uint2 gid [[thread_position_in_grid]])
{
    if (gid.x >= p.width || gid.y >= p.height) return;
    uint n = p.width * p.height;
    uint i = gid.y * p.width + gid.x;
    float area = tensor[(gid.y >> 1) * (p.width / 2) + (gid.x >> 1)].w;
    for (uint c = 0; c < 3; c++) {
        float d = den[c * n + i];
        float density = c == 1 ? 0.5f : 0.25f * p.chromaScale2;     // sites of this colour per kernel-area unit in one frame
        if (d > 1e-9f) {
            num[c * n + i] = num[c * n + i] / d;
            wv[c * n + i] = max(wv[c * n + i] / (d * d), 1e-14f);
            den[c * n + i] = smoothstep(p.betaLo, p.betaHi, d / (area * density));
        } else {
            num[c * n + i] = 0.0f;
            wv[c * n + i] = 1.0f;
            den[c * n + i] = 0.0f;
        }
    }
}

// MARK: renderer hook

struct SRBlendParams {
    float4 offsets;              // R, G1, G2, B black-offset residuals of the render plan
    float4 gains;                // R, G1, G2, B gains (white balance x exposure)
    int width, height;
    float pad0, pad1;
};

/// Replaces the MHC demosaic by the super-resolution RGB where it is trusted: out = mix(mhc, sr, trust)
/// per colour; alpha (luma noise sigma) is mixed with the sigma of the SR luma by the mean trust.
kernel void srBlend(texture2d<float, access::read> mhc [[texture(0)]],
                    texture2d<float, access::write> outTex [[texture(1)]],
                    device const float *val [[buffer(0)]],
                    device const float *trust [[buffer(1)]],
                    device const float *var [[buffer(2)]],
                    constant SRBlendParams &p [[buffer(3)]],
                    uint2 gid [[thread_position_in_grid]])
{
    if (int(gid.x) >= p.width || int(gid.y) >= p.height) return;
    uint n = uint(p.width) * uint(p.height);
    uint i = gid.y * uint(p.width) + gid.x;
    float4 m = mhc.read(gid);
    float3 off = float3(p.offsets.x, p.offsets.y, p.offsets.w);
    float3 gain = float3(p.gains.x, p.gains.y, p.gains.w);
    float3 sr = (float3(val[i], val[n + i], val[2 * n + i]) - off) * gain;
    float3 t = float3(trust[i], trust[n + i], trust[2 * n + i]);
    float3 rgb = mix(m.xyz, sr, t);
    float vy = 0.0625f * gain.x * gain.x * var[i] + 0.25f * gain.y * gain.y * var[n + i]
             + 0.0625f * gain.z * gain.z * var[2 * n + i];
    float sigma = mix(m.w, sqrt(max(vy, 0.0f)), (t.x + t.y + t.z) * (1.0f / 3.0f));
    outTex.write(float4(rgb, sigma), gid);
}
