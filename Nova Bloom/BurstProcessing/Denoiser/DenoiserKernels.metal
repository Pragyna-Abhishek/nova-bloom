//
//  DenoiserKernels.metal
//  Nova Bloom
//
//  Metal kernels of the learned denoiser (see LearnedDenoiser.swift, tools/denoiser/common.py).
//  Hand-written 3x3 convolutions over NHWC float buffers (channel counts are multiples of 4; the
//  output channels are processed in groups of 8, weights repacked as [group][tap][cin][8]).
//  Every kernel mirrors the pure-Swift CPU reference in LearnedDenoiser.swift. Names carry the dn_ prefix.
//

#include <metal_stdlib>
using namespace metal;

struct DNConvParams {
    int4 dims;    // inW, inH, outW, outH   (inW/inH are the logical input size, i.e. after nearest upsampling of A)
    int4 chan;    // cinA, cinB, coutPadded, groups
    int4 mode;    // stride, upsampleA, relu, unused
};

struct DNTileParams {
    int4 org;     // tile origin in image pixels (x, y), image width, height
    int4 core;    // core origin (x, y) in image pixels, core width, height
    float4 norm;  // 1/s_g, input scale, input clamp, s_g
    int4 tile;    // tile size in full-res pixels, unused...
};

inline int dn_reflect(int i, int n) {
    i = i < 0 ? -i : (i >= n ? 2 * n - 2 - i : i);
    return min(max(i, 0), n - 1);
}

/// Sub-sampled alpha (sigma) grid used for the per-tile median (every 8th pixel in x and y).
kernel void dn_alpha_grid(texture2d<float, access::read> img [[texture(0)]],
                          device float* out [[buffer(0)]],
                          constant int4& dims [[buffer(1)]],      // grid w, h, step, unused
                          uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= dims.x || int(gid.y) >= dims.y) return;
    uint2 p = uint2(min(int(gid.x) * dims.z, int(img.get_width()) - 1), min(int(gid.y) * dims.z, int(img.get_height()) - 1));
    out[gid.y * dims.x + gid.x] = img.read(p).w;
}

/// Gathers a (mirror-padded) tile as space-to-depth input: 16 channels = c * 4 + (sy * 2 + sx), c = r, g, b, alpha.
kernel void dn_gather(texture2d<float, access::read> img [[texture(0)]],
                      device float* out [[buffer(0)]],
                      constant DNTileParams& p [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    int hw = p.tile.x / 2;
    if (int(gid.x) >= hw || int(gid.y) >= hw) return;
    int iw = p.org.z, ih = p.org.w;
    device float* o = out + (int(gid.y) * hw + int(gid.x)) * 16;
    for (int sy = 0; sy < 2; sy++) {
        for (int sx = 0; sx < 2; sx++) {
            int gx = dn_reflect(p.org.x + 2 * int(gid.x) + sx, iw);
            int gy = dn_reflect(p.org.y + 2 * int(gid.y) + sy, ih);
            float4 v = img.read(uint2(gx, gy));
            int k = sy * 2 + sx;
            float3 c = clamp(v.xyz * p.norm.x, -p.norm.z, p.norm.z) * p.norm.y;
            o[0 * 4 + k] = c.x; o[1 * 4 + k] = c.y; o[2 * 4 + k] = c.z;
            o[3 * 4 + k] = v.w * p.norm.x * p.norm.y;
        }
    }
}

kernel void dn_conv(device const float* inA [[buffer(0)]],
                    device const float* inB [[buffer(1)]],
                    device const float4* wgt [[buffer(2)]],
                    device const float4* bias [[buffer(3)]],
                    device float* out [[buffer(4)]],
                    constant DNConvParams& p [[buffer(5)]],
                    uint3 gid [[thread_position_in_grid]]) {
    int outW = p.dims.z, outH = p.dims.w, inW = p.dims.x, inH = p.dims.y;
    int x = int(gid.x), y = int(gid.y), g = int(gid.z);
    if (x >= outW || y >= outH) return;
    int cinA = p.chan.x, cinB = p.chan.y, cin = cinA + cinB;
    float4 acc0 = bias[g * 2], acc1 = bias[g * 2 + 1];
    for (int ty = 0; ty < 3; ty++) {
        int iy = y * p.mode.x + ty - 1;
        if (iy < 0 || iy >= inH) continue;
        for (int tx = 0; tx < 3; tx++) {
            int ix = x * p.mode.x + tx - 1;
            if (ix < 0 || ix >= inW) continue;
            device const float4* wp = wgt + ((g * 9 + ty * 3 + tx) * cin) * 2;
            int pa = p.mode.y != 0 ? (iy >> 1) * (inW >> 1) + (ix >> 1) : iy * inW + ix;
            device const float4* a = (device const float4*)(inA + pa * cinA);
            for (int q = 0; q < cinA / 4; q++) {
                float4 v = a[q];
                for (int k = 0; k < 4; k++) {
                    acc0 += v[k] * wp[(4 * q + k) * 2];
                    acc1 += v[k] * wp[(4 * q + k) * 2 + 1];
                }
            }
            if (cinB > 0) {
                device const float4* b = (device const float4*)(inB + (iy * inW + ix) * cinB);
                device const float4* wb = wp + cinA * 2;
                for (int q = 0; q < cinB / 4; q++) {
                    float4 v = b[q];
                    for (int k = 0; k < 4; k++) {
                        acc0 += v[k] * wb[(4 * q + k) * 2];
                        acc1 += v[k] * wb[(4 * q + k) * 2 + 1];
                    }
                }
            }
        }
    }
    if (p.mode.z != 0) { acc0 = max(acc0, 0.0); acc1 = max(acc1, 0.0); }
    device float4* o = (device float4*)(out + (y * outW + x) * p.chan.z + g * 8);
    o[0] = acc0; o[1] = acc1;
}

/// Adds the predicted residual (scaled by s_g) to the core of the tile and writes the output texture.
kernel void dn_scatter(texture2d<float, access::read> img [[texture(0)]],
                       texture2d<float, access::write> outTex [[texture(1)]],
                       device const float* res [[buffer(0)]],        // half-res tile, 16 channels per pixel (12 used)
                       constant DNTileParams& p [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    if (int(gid.x) >= p.core.z || int(gid.y) >= p.core.w) return;
    int ix = p.core.x + int(gid.x), iy = p.core.y + int(gid.y);
    int tx = ix - p.org.x, ty = iy - p.org.y;
    int hw = p.tile.x / 2;
    int k = (ty & 1) * 2 + (tx & 1);
    device const float* r = res + ((ty >> 1) * hw + (tx >> 1)) * 16;
    float4 v = img.read(uint2(ix, iy));
    float3 d = float3(r[0 * 4 + k], r[1 * 4 + k], r[2 * 4 + k]);
    outTex.write(float4(v.xyz + p.norm.w * d, v.w), uint2(ix, iy));
}
