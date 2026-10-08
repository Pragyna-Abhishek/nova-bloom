//
//  RenderKernels.metal
//  Nova Bloom
//
//  Phase 6 renderer kernels. Each kernel mirrors a CPU reference in Render/*CPU.swift line by line
//  (see there for the maths). Names are prefixed rd_ to avoid clashing with the merge kernels.
//
//  Texture formats: mosaic / variance / luma plane r32Float; working RGBA rgba16Float
//  (a = luma sigma); chroma grid rgba32Float (y, c1, c2, sigma); gain map r32Float; outputs rgba16Unorm.
//

#include <metal_stdlib>
using namespace metal;

struct RDDemosaicParams {
    float4 offsets;   // per CFA slot R, G1, G2, B
    float4 gains;
    int4 pos;         // quad index (y*2+x) of R, G1, G2, B
    int4 dims;        // width, height
    float4 misc;      // x = luma sigma scale
};

struct RDDenoiseParams {
    float4 chroma;    // x spatialSigma, y chromaTolerance, z lumaGuide, w upsampleBlend
    float4 luma;      // x nlmH, y nlmBlend, z sharpAmount, w coring
    float4 scale;     // x chromaLowSigmaScale, y lumaLowOverChromaLow, z unused, w unused
    int4 dims;        // full w, h, low w, h
};

struct RDToneParams {
    float4 row0;      // camera -> P3 row 0 (xyz), w unused
    float4 row1;
    float4 row2;
    float4 luma;      // P3 luminance weights
    float4 curve;     // x knee, y sContrast, z dither, w black point
    int4 dims;        // image w, h, gain map w, h
};

struct RDLowLightParams {
    float4 mix;       // x strength, y pedestal, z gain, w chroma scale
    float4 chromaOff; // mean C1, mean C2, slope C1/Y, slope C2/Y of the luma-correlated chroma to remove
    float4 misc;      // x mean Y
    float4 keep;      // x,y luma detail-keep SNR range; z,w chroma range
    int4 dims;        // full w, h, low w, h
};

// MARK: demosaic

inline int rd_reflect(int i, int n) { return i < 0 ? -i : (i >= n ? 2 * n - 2 - i : i); }

inline float rd_slotValue(float4 v, int slot) {
    return slot == 0 ? v.x : (slot == 1 ? v.y : (slot == 2 ? v.z : v.w));
}

inline int rd_slot(constant RDDemosaicParams& p, int q) {
    return q == p.pos.x ? 0 : (q == p.pos.y ? 1 : (q == p.pos.z ? 2 : 3));
}

inline float rd_scaled(texture2d<float, access::read> m, constant RDDemosaicParams& p, int x, int y) {
    x = rd_reflect(x, p.dims.x); y = rd_reflect(y, p.dims.y);
    int c = rd_slot(p, (y & 1) * 2 + (x & 1));
    return (m.read(uint2(x, y)).r - rd_slotValue(p.offsets, c)) * rd_slotValue(p.gains, c);
}

inline float rd_scaledVar(texture2d<float, access::read> v, constant RDDemosaicParams& p, int x, int y) {
    x = rd_reflect(x, p.dims.x); y = rd_reflect(y, p.dims.y);
    int c = rd_slot(p, (y & 1) * 2 + (x & 1));
    float g = rd_slotValue(p.gains, c);
    return v.read(uint2(x, y)).r * g * g;
}

kernel void rd_demosaic(texture2d<float, access::read> mosaic [[texture(0)]],
                        texture2d<float, access::read> variance [[texture(1)]],
                        texture2d<float, access::write> outTex [[texture(2)]],
                        constant RDDemosaicParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y;
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    int x = int(gid.x), y = int(gid.y);
    float c = rd_scaled(mosaic, p, x, y);
    float n1 = rd_scaled(mosaic, p, x, y - 1), s1 = rd_scaled(mosaic, p, x, y + 1);
    float w1 = rd_scaled(mosaic, p, x - 1, y), e1 = rd_scaled(mosaic, p, x + 1, y);
    float n2 = rd_scaled(mosaic, p, x, y - 2), s2 = rd_scaled(mosaic, p, x, y + 2);
    float w2 = rd_scaled(mosaic, p, x - 2, y), e2 = rd_scaled(mosaic, p, x + 2, y);
    float d = rd_scaled(mosaic, p, x - 1, y - 1) + rd_scaled(mosaic, p, x + 1, y - 1)
            + rd_scaled(mosaic, p, x - 1, y + 1) + rd_scaled(mosaic, p, x + 1, y + 1);
    float cross1 = n1 + s1 + w1 + e1;
    int q = (y & 1) * 2 + (x & 1);
    int pR = p.pos.x, pB = p.pos.w;
    float r, g, b;
    if (q == pR || q == pB) {
        float gg = (4 * c + 2 * cross1 - (n2 + s2 + w2 + e2)) * 0.125;
        float diag = (6 * c + 2 * d - 1.5 * (n2 + s2 + w2 + e2)) * 0.125;
        g = min(max(gg, min(min(n1, s1), min(w1, e1))), max(max(n1, s1), max(w1, e1)));
        float dn = rd_scaled(mosaic, p, x - 1, y - 1), dne = rd_scaled(mosaic, p, x + 1, y - 1);
        float ds = rd_scaled(mosaic, p, x - 1, y + 1), dse = rd_scaled(mosaic, p, x + 1, y + 1);
        float dOpp = min(max(diag, min(min(dn, dne), min(ds, dse))), max(max(dn, dne), max(ds, dse)));
        if (q == pR) { r = c; b = dOpp; } else { b = c; r = dOpp; }
    } else {
        g = c;
        float h5 = (5 * c + 4 * (w1 + e1) - (w2 + e2) - d + 0.5 * (n2 + s2)) * 0.125;
        float v5 = (5 * c + 4 * (n1 + s1) - (n2 + s2) - d + 0.5 * (w2 + e2)) * 0.125;
        bool redInRow = (pR >> 1) == (y & 1);
        float hc = min(max(h5, min(w1, e1)), max(w1, e1)), vc = min(max(v5, min(n1, s1)), max(n1, s1));
        if (redInRow) { r = hc; b = vc; } else { r = vc; b = hc; }
    }
    float vsum = 0;
    for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++) vsum += rd_scaledVar(variance, p, x + dx, y + dy);
    float a = sqrt(max(vsum * (1.0 / 9.0), 0.0)) * p.misc.x;
    outTex.write(float4(r, g, b, a), gid);
}

// MARK: chroma

inline float rd_luma(float3 c) { return 0.25 * (c.x + 2 * c.y + c.z); }

kernel void rd_chroma_down(texture2d<float, access::read> img [[texture(0)]],
                           texture2d<float, access::write> low [[texture(1)]],
                           constant RDDenoiseParams& p [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    int lw = p.dims.z, lh = p.dims.w, w = p.dims.x, h = p.dims.y;
    if (int(gid.x) >= lw || int(gid.y) >= lh) return;
    float sy = 0, s1 = 0, s2 = 0, sv = 0, n = 0;
    for (int yy = int(gid.y) * 4; yy < min(int(gid.y) * 4 + 4, h); yy++) {
        for (int xx = int(gid.x) * 4; xx < min(int(gid.x) * 4 + 4, w); xx++) {
            float4 v = img.read(uint2(xx, yy));
            float y = rd_luma(v.xyz);
            sy += y; s1 += v.x - y; s2 += v.z - y; sv += v.w * v.w; n += 1;
        }
    }
    low.write(float4(sy / n, s1 / n, s2 / n, sqrt(sv / n) * p.scale.x), gid);
}

kernel void rd_chroma_bilateral(texture2d<float, access::read> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                constant RDDenoiseParams& p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
    int lw = p.dims.z, lh = p.dims.w;
    int x = int(gid.x), y = int(gid.y);
    if (x >= lw || y >= lh) return;
    float4 c0 = src.read(gid);
    float sc = max(c0.w, 1e-9);
    float inv2ss = 1.0 / (2 * p.chroma.x * p.chroma.x);
    float invC = 1.0 / (2 * p.chroma.y * p.chroma.y * sc * sc);
    float sy = sc * p.scale.y;
    float invY = 1.0 / (2 * p.chroma.z * p.chroma.z * max(sy, 1e-9) * max(sy, 1e-9));
    float a1 = 0, a2 = 0, ws = 0;
    for (int dy = -4; dy <= 4; dy++) {
        int yq = clamp(y + dy, 0, lh - 1);
        for (int dx = -4; dx <= 4; dx++) {
            int xq = clamp(x + dx, 0, lw - 1);
            float4 q = src.read(uint2(xq, yq));
            float ds = float(dx * dx + dy * dy);
            float dc1 = q.y - c0.y, dc2 = q.z - c0.z, dyy = q.x - c0.x;
            float wgt = exp(-ds * inv2ss - (dc1 * dc1 + dc2 * dc2) * invC - dyy * dyy * invY);
            a1 += wgt * q.y; a2 += wgt * q.z; ws += wgt;
        }
    }
    dst.write(float4(c0.x, a1 / ws, a2 / ws, c0.w), gid);
}

kernel void rd_chroma_apply(texture2d<float, access::read> img [[texture(0)]],
                            texture2d<float, access::read> low [[texture(1)]],
                            texture2d<float, access::write> outTex [[texture(2)]],
                            constant RDDenoiseParams& p [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y, lw = p.dims.z, lh = p.dims.w;
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    float gy = (float(y) + 0.5) / 4.0 - 0.5, gx = (float(x) + 0.5) / 4.0 - 0.5;
    int y0 = int(floor(gy)), x0 = int(floor(gx));
    float fy = gy - float(y0), fx = gx - float(x0);
    float4 v = img.read(gid);
    float Y = rd_luma(v.xyz);
    float sig = v.w;
    float a1 = 0, a2 = 0, ws = 0, b1 = 0, b2 = 0, bw = 0;
    for (int t = 0; t < 4; t++) {
        int xo = t & 1, yo = t >> 1;
        int xq = clamp(x0 + xo, 0, lw - 1), yq = clamp(y0 + yo, 0, lh - 1);
        float4 q = low.read(uint2(xq, yq));
        float wb = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy);
        float tol = 3 * sig + 0.1 * abs(q.x) + 1e-9;
        float dy = Y - q.x;
        float wgt = wb * exp(-dy * dy / (2 * tol * tol));
        a1 += wgt * q.y; a2 += wgt * q.z; ws += wgt;
        b1 += wb * q.y; b2 += wb * q.z; bw += wb;
    }
    float c1u, c2u;
    if (ws > 1e-4 * bw) { c1u = a1 / ws; c2u = a2 / ws; } else { c1u = b1 / bw; c2u = b2 / bw; }
    float c1 = v.x - Y, c2 = v.z - Y;
    c1u = c1 + p.chroma.w * (c1u - c1); c2u = c2 + p.chroma.w * (c2u - c2);
    outTex.write(float4(Y + c1u, Y - 0.5 * (c1u + c2u), Y + c2u, v.w), gid);
}

// MARK: learned-denoiser mix

/// out = mix(a, b, t) on rgb, alpha (sigma) of a; t = p.mix.x. Blends the classic path with the learned denoiser.
kernel void rd_mix(texture2d<float, access::read> a [[texture(0)]],
                   texture2d<float, access::read> b [[texture(1)]],
                   texture2d<float, access::write> outTex [[texture(2)]],
                   constant RDDenoiseParams& p [[buffer(0)]],
                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= a.get_width() || gid.y >= a.get_height()) return;
    float4 va = a.read(gid), vb = b.read(gid);
    outTex.write(float4(mix(va.xyz, vb.xyz, p.scale.z), va.w), gid);
}

// MARK: luma

kernel void rd_extract_luma(texture2d<float, access::read> img [[texture(0)]],
                            texture2d<float, access::write> outTex [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= img.get_width() || gid.y >= img.get_height()) return;
    outTex.write(float4(rd_luma(img.read(gid).xyz), 0, 0, 0), gid);
}

kernel void rd_luma_nlm(texture2d<float, access::read> yTex [[texture(0)]],
                        texture2d<float, access::read> img [[texture(1)]],
                        texture2d<float, access::write> outTex [[texture(2)]],
                        constant RDDenoiseParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y;
    int px = int(gid.x), py = int(gid.y);
    if (px >= w || py >= h) return;
    float sg = img.read(gid).w;
    float c = yTex.read(gid).r;
    if (sg <= 1e-9) { outTex.write(float4(c, 0, 0, 0), gid); return; }
    float invH2 = 1.0 / (p.luma.x * p.luma.x * sg * sg);
    float nz = sg * sg;
    float pp[9];
    for (int k = 0; k < 9; k++) {
        int xx = clamp(px + k % 3 - 1, 0, w - 1), yy = clamp(py + k / 3 - 1, 0, h - 1);
        pp[k] = yTex.read(uint2(xx, yy)).r;
    }
    float acc = 0, ws = 0;
    for (int qy = -3; qy <= 3; qy++) {
        for (int qx = -3; qx <= 3; qx++) {
            int cx = clamp(px + qx, 0, w - 1), cy = clamp(py + qy, 0, h - 1);
            float d2 = 0;
            for (int k = 0; k < 9; k++) {
                int xx = clamp(cx + k % 3 - 1, 0, w - 1), yy = clamp(cy + k / 3 - 1, 0, h - 1);
                float dd = pp[k] - yTex.read(uint2(xx, yy)).r;
                d2 += dd * dd;
            }
            d2 *= (1.0 / 9.0);
            float wgt = exp(-max(d2 - nz, 0.0) * invH2);
            acc += wgt * yTex.read(uint2(cx, cy)).r; ws += wgt;
        }
    }
    float nl = acc / ws;
    outTex.write(float4(c + p.luma.y * (nl - c), 0, 0, 0), gid);
}

kernel void rd_luma_finish(texture2d<float, access::read> img [[texture(0)]],
                           texture2d<float, access::read> yd [[texture(1)]],
                           texture2d<float, access::write> outTex [[texture(2)]],
                           constant RDDenoiseParams& p [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y;
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    float4 v = img.read(gid);
    float yOrig = rd_luma(v.xyz);
    float yc = yd.read(gid).r;
    float ynew = yc;
    if (p.luma.z > 0) {
        const float k[5] = {1, 4, 6, 4, 1};
        float blur = 0;
        for (int dy = -2; dy <= 2; dy++) {
            int yy = clamp(y + dy, 0, h - 1);
            for (int dx = -2; dx <= 2; dx++) {
                int xx = clamp(x + dx, 0, w - 1);
                blur += k[dy + 2] * k[dx + 2] * yd.read(uint2(xx, yy)).r;
            }
        }
        blur *= (1.0 / 256.0);
        float detail = yc - blur;
        float t = p.luma.w * v.w;
        float core = detail * detail / (detail * detail + t * t + 1e-20);
        ynew += p.luma.z * core * detail;
    }
    float dY = ynew - yOrig;
    outTex.write(float4(v.x + dY, v.y + dY, v.z + dY, v.w), gid);
}

// MARK: tone

inline float3 rd_toP3(float4 v, constant RDToneParams& p) {
    return float3(max(dot(p.row0.xyz, v.xyz), 0.0), max(dot(p.row1.xyz, v.xyz), 0.0), max(dot(p.row2.xyz, v.xyz), 0.0));
}

kernel void rd_low_luma(texture2d<float, access::read> img [[texture(0)]],
                        texture2d<float, access::write> low [[texture(1)]],
                        constant RDToneParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y, lw = p.dims.z, lh = p.dims.w;
    if (int(gid.x) >= lw || int(gid.y) >= lh) return;
    float s = 0, n = 0;
    for (int y = int(gid.y) * 8; y < min(int(gid.y) * 8 + 8, h); y++) {
        for (int x = int(gid.x) * 8; x < min(int(gid.x) * 8 + 8, w); x++) {
            float3 c = rd_toP3(img.read(uint2(x, y)), p);
            s += dot(p.luma.xyz, c); n += 1;
        }
    }
    low.write(float4(s / n, 0, 0, 0), gid);
}

inline float rd_srgbEncode(float v) { return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055; }

inline float rd_hashNoise(int x, int y) {
    uint h = uint(x) * 374761393u + uint(y) * 668265263u;
    h = (h ^ (h >> 13)) * 1274126177u;
    h ^= h >> 16;
    return float(h & 0xFFFFu) / 32767.5 - 1.0;
}

inline float rd_gainAt(texture2d<float, access::read> g, constant RDToneParams& p, int x, int y) {
    int gw = p.dims.z, gh = p.dims.w;
    float gx = (float(x) + 0.5) / 8.0 - 0.5, gy = (float(y) + 0.5) / 8.0 - 0.5;
    int x0 = int(floor(gx)), y0 = int(floor(gy));
    float fx = gx - float(x0), fy = gy - float(y0);
    int xa = clamp(x0, 0, gw - 1), xb = clamp(x0 + 1, 0, gw - 1);
    int ya = clamp(y0, 0, gh - 1), yb = clamp(y0 + 1, 0, gh - 1);
    float top = g.read(uint2(xa, ya)).r * (1 - fx) + g.read(uint2(xb, ya)).r * fx;
    float bot = g.read(uint2(xa, yb)).r * (1 - fx) + g.read(uint2(xb, yb)).r * fx;
    return top * (1 - fy) + bot * fy;
}

kernel void rd_tone(texture2d<float, access::read> img [[texture(0)]],
                    texture2d<float, access::read> gainMap [[texture(1)]],
                    texture2d<float, access::write> toneOut [[texture(2)]],
                    texture2d<float, access::write> linearOut [[texture(3)]],
                    constant RDToneParams& p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y;
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    float3 c = rd_toP3(img.read(gid), p);
    linearOut.write(float4(min(c, 1.0), 1.0), gid);
    c = max(c - p.curve.w, 0.0) * rd_gainAt(gainMap, p, x, y);
    float Y = dot(p.luma.xyz, c);
    if (Y > 1e-9) {
        float k = p.curve.x;
        float t = Y < k ? Y : k + (1 - k) * (1 - exp(-(Y - k) / (1 - k)));
        c *= t / Y;
    }
    float n = rd_hashNoise(x, y) * p.curve.z;
    float3 o;
    for (int i = 0; i < 3; i++) {
        float e = rd_srgbEncode(clamp(c[i], 0.0, 1.0));
        float s = e + p.curve.y * e * (1 - e) * (2 * e - 1) + n;
        o[i] = clamp(s, 0.0, 1.0);
    }
    toneOut.write(float4(o, 1.0), gid);
}


// MARK: low light (see LowLight.swift)

kernel void rd_ll_down(texture2d<float, access::read> img [[texture(0)]],
                       texture2d<float, access::write> low [[texture(1)]],
                       constant RDLowLightParams& p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y, lw = p.dims.z, lh = p.dims.w;
    if (int(gid.x) >= lw || int(gid.y) >= lh) return;
    const int B = 8;
    float sy = 0, s1 = 0, s2 = 0, sv = 0, n = 0;
    for (int y = int(gid.y) * B; y < min(int(gid.y) * B + B, h); y++) {
        for (int x = int(gid.x) * B; x < min(int(gid.x) * B + B, w); x++) {
            float4 v = img.read(uint2(x, y));
            float Y = rd_luma(v.xyz);
            sy += Y; s1 += v.x - Y; s2 += v.z - Y; sv += v.w * v.w; n += 1;
        }
    }
    low.write(float4(sy / n, s1 / n, s2 / n, sqrt(sv / n)), gid);
}

inline float3 rd_ll_bilinear(texture2d<float, access::read> low, int lw, int lh, int x, int y) {
    float gy = (float(y) + 0.5) / 8.0 - 0.5, gx = (float(x) + 0.5) / 8.0 - 0.5;
    int y0 = int(floor(gy)), x0 = int(floor(gx));
    float fy = gy - float(y0), fx = gx - float(x0);
    float3 r = float3(0);
    for (int t = 0; t < 4; t++) {
        int xo = t & 1, yo = t >> 1;
        int xq = clamp(x0 + xo, 0, lw - 1), yq = clamp(y0 + yo, 0, lh - 1);
        float wgt = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy);
        r += wgt * low.read(uint2(xq, yq)).xyz;
    }
    return r;
}

inline float rd_ll_keep(float snr, float lo, float hi) {
    float t = clamp((snr - lo) / (hi - lo), 0.0, 1.0);
    return t * t * (3 - 2 * t);
}

kernel void rd_ll_apply(texture2d<float, access::read> img [[texture(0)]],
                        texture2d<float, access::read> raw [[texture(1)]],
                        texture2d<float, access::read> dn [[texture(2)]],
                        texture2d<float, access::write> outTex [[texture(3)]],
                        constant RDLowLightParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y, lw = p.dims.z, lh = p.dims.w;
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    float4 v = img.read(gid);
    float Y = rd_luma(v.xyz);
    float C1 = v.x - Y, C2 = v.z - Y;
    float3 r = rd_ll_bilinear(raw, lw, lh, x, y), q = rd_ll_bilinear(dn, lw, lh, x, y);
    float sig = max(v.w, 1e-12);
    float snr = max(q.x - p.mix.y, 0.0) / sig;
    float aY = rd_ll_keep(snr, p.keep.x, p.keep.y), aC = rd_ll_keep(snr, p.keep.z, p.keep.w);
    float tY = q.x + aY * (Y - r.x), t1 = q.y + aC * (C1 - r.y), t2 = q.z + aC * (C2 - r.z);
    float s = p.mix.x;
    float g = 1 + s * (p.mix.z - 1);
    float Yn = (Y + s * (tY - Y) - s * p.mix.y) * g;
    float dark = 1 - rd_ll_keep(snr, p.keep.z, p.keep.w);
    float cs = 1 + s * dark * (p.mix.w - 1);
    float dY = q.x - p.misc.x;
    float bsnr = max(q.x - p.mix.y, 0.0) / (sig * p.misc.w);
    float cf = 1 - s * (1 - rd_ll_keep(bsnr, p.misc.y, p.misc.z));
    float c1 = (C1 + s * (t1 - C1 - dark * (p.chromaOff.x + p.chromaOff.z * dY))) * g * cs * cf;
    float c2 = (C2 + s * (t2 - C2 - dark * (p.chromaOff.y + p.chromaOff.w * dY))) * g * cs * cf;
    outTex.write(float4(Yn + c1, Yn - 0.5 * (c1 + c2), Yn + c2, v.w * g * max(1 - s * (1 - aY), 0.05)), gid);
}

// MARK: coarse chroma noise (see ChromaNoise.swift)

kernel void rd_cn_apply(texture2d<float, access::read> img [[texture(0)]],
                        texture2d<float, access::read> corr [[texture(1)]],
                        texture2d<float, access::write> outTex [[texture(2)]],
                        constant RDLowLightParams& p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int w = p.dims.x, h = p.dims.y, lw = p.dims.z, lh = p.dims.w;
    int x = int(gid.x), y = int(gid.y);
    if (x >= w || y >= h) return;
    float gy = (float(y) + 0.5) / 8.0 - 0.5, gx = (float(x) + 0.5) / 8.0 - 0.5;
    int y0 = int(floor(gy)), x0 = int(floor(gx));
    float fy = gy - float(y0), fx = gx - float(x0);
    float4 v = img.read(gid);
    float Y = rd_luma(v.xyz);
    float sig = v.w;
    float a1 = 0, a2 = 0, ws = 0, b1 = 0, b2 = 0, bw = 0, yb = 0;
    for (int t = 0; t < 4; t++) {
        int xo = t & 1, yo = t >> 1;
        int xq = clamp(x0 + xo, 0, lw - 1), yq = clamp(y0 + yo, 0, lh - 1);
        float4 q = corr.read(uint2(xq, yq));
        float wb = (xo == 1 ? fx : 1 - fx) * (yo == 1 ? fy : 1 - fy);
        float tol = 3 * sig + 0.1 * abs(q.x) + 1e-9;
        float dy = Y - q.x;
        float wgt = wb * exp(-dy * dy / (2 * tol * tol));
        a1 += wgt * q.y; a2 += wgt * q.z; ws += wgt;
        b1 += wb * q.y; b2 += wb * q.z; bw += wb; yb += wb * q.w;
    }
    float n1, n2;
    if (ws > 1e-4 * bw) { n1 = a1 / ws; n2 = a2 / ws; } else { n1 = b1 / bw; n2 = b2 / bw; }
    float tk = clamp(((yb / bw / max(sig, 1e-12) - p.mix.y) - p.keep.x) / (p.keep.y - p.keep.x), 0.0, 1.0);
    float fade = 1 - p.mix.x * (1 - tk * tk * (3 - 2 * tk));
    float c1 = (v.x - Y - n1) * fade, c2 = (v.z - Y - n2) * fade;
    outTex.write(float4(Y + c1, Y - 0.5 * (c1 + c2), Y + c2, v.w), gid);
}
