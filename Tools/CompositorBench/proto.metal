// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include <metal_stdlib>
using namespace metal;

// Shared layer description for the prototypes.
struct Layer {
    int4 dst;          // x0, y0, x1, y1 in output luma pixels
    float2 uv0;        // source crop origin (normalized)
    float2 uvScale;    // source crop size (normalized)
    float4 color;      // solid: Y, Cb, Cr (Cb/Cr centered at 0), alpha
    uint kind;         // 0 solid, 1 camera, 2 camera + mask, 3 overlay (565 + alpha)
    uint slot;         // texture slot
    uint videoRange;   // camera source is video range
    uint pad;
};

constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);

static inline float camLuma(float v, uint videoRange) {
    return videoRange != 0 ? (v - 16.0f / 255.0f) * (255.0f / 219.0f) : v;
}
static inline float2 camChroma(float2 v, uint videoRange) {
    return videoRange != 0 ? (v - 128.0f / 255.0f) * (255.0f / 224.0f) : (v - 128.0f / 255.0f);
}
static inline float3 rgbToYCbCr(float3 rgb) {
    float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    return float3(y, (rgb.b - y) / 1.8556f, (rgb.r - y) / 1.5748f);
}

#define MAX_SLOTS 4

// ---------------------------------------------------------------------------
// B: fused compute. One thread per 2x2 luma block; every layer is blended in
// float registers and the block is written once as video-range NV12.
// ---------------------------------------------------------------------------
kernel void fusedNV12Kernel(
    texture2d<float, access::write> outY [[texture(0)]],
    texture2d<float, access::write> outC [[texture(1)]],
    array<texture2d<float>, MAX_SLOTS> camY [[texture(2)]],
    array<texture2d<float>, MAX_SLOTS> camC [[texture(6)]],
    array<texture2d<float>, MAX_SLOTS> mask [[texture(10)]],
    array<texture2d<float>, MAX_SLOTS> ovColor [[texture(14)]],
    array<texture2d<float>, MAX_SLOTS> ovAlpha [[texture(18)]],
    constant Layer* layers [[buffer(0)]],
    constant uint& layerCount [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int2 base = int2(gid) * 2;
    if (base.x >= int(outY.get_width()) || base.y >= int(outY.get_height())) return;
    float4 y4 = float4(0.0f);          // pixels (0,0) (1,0) (0,1) (1,1)
    float2 c = float2(0.0f);
    float2 outSize = float2(outY.get_width(), outY.get_height());

    for (uint i = 0; i < layerCount; i++) {
        Layer L = layers[i];
        if (base.x + 1 < L.dst.x || base.y + 1 < L.dst.y || base.x >= L.dst.z || base.y >= L.dst.w) continue;
        float2 dstSize = float2(L.dst.zw - L.dst.xy);
        float4 a4 = float4(0.0f);
        float4 sy4 = float4(0.0f);
        float2 cSum = float2(0.0f);
        float aSum = 0.0f;
        for (uint k = 0; k < 4; k++) {
            int2 p = base + int2(k & 1, k >> 1);
            if (p.x < L.dst.x || p.y < L.dst.y || p.x >= L.dst.z || p.y >= L.dst.w) continue;
            float2 uv = L.uv0 + ((float2(p - L.dst.xy) + 0.5f) / dstSize) * L.uvScale;
            float a; float sy; float2 sc;
            if (L.kind == 0) {
                a = L.color.a; sy = L.color.x; sc = L.color.yz;
            } else if (L.kind == 3) {
                float3 rgb = ovColor[L.slot].sample(linearClamp, uv).rgb;
                a = ovAlpha[L.slot].sample(linearClamp, uv).r;
                float3 ycc = rgbToYCbCr(rgb);
                sy = ycc.x; sc = ycc.yz;
            } else {
                sy = camLuma(camY[L.slot].sample(linearClamp, uv).r, L.videoRange);
                a = L.kind == 2 ? saturate(mask[L.slot].sample(linearClamp, uv).r) : 1.0f;
                sc = float2(0.0f); // camera chroma is sampled once per block below
            }
            a4[k] = a; sy4[k] = sy;
            cSum += sc * a; aSum += a;
        }
        if (L.kind == 1 || L.kind == 2) {
            float2 center = float2(base) + 1.0f;
            float2 uv = L.uv0 + ((center - float2(L.dst.xy)) / dstSize) * L.uvScale;
            cSum = camChroma(camC[L.slot].sample(linearClamp, uv).rg, L.videoRange) * aSum;
        }
        y4 = sy4 * a4 + y4 * (1.0f - a4);
        c = cSum * 0.25f + c * (1.0f - aSum * 0.25f);
    }
    float4 yOut = 16.0f / 255.0f + y4 * (219.0f / 255.0f);
    float2 cOut = 128.0f / 255.0f + c * (224.0f / 255.0f);
    outY.write(float4(yOut.x), uint2(base));
    outY.write(float4(yOut.y), uint2(base + int2(1, 0)));
    outY.write(float4(yOut.z), uint2(base + int2(0, 1)));
    outY.write(float4(yOut.w), uint2(base + int2(1, 1)));
    outC.write(float4(cOut, 0.0f, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// C: render pipeline into an rgba16Float (Y, Cb, Cr, 1) canvas with hardware
// blending, then a compute pass that packs the canvas into video-range NV12.
// ---------------------------------------------------------------------------
struct QuadOut {
    float4 position [[position]];
    float2 uv;
    uint layer [[flat]];
};

vertex QuadOut layerQuadVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant Layer* layers [[buffer(0)]],
    constant float2& canvasSize [[buffer(1)]]
) {
    Layer L = layers[iid];
    float2 corner = float2(vid & 1, vid >> 1);
    float2 px = mix(float2(L.dst.xy), float2(L.dst.zw), corner);
    QuadOut o;
    o.position = float4(px / canvasSize * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
    o.uv = L.uv0 + corner * L.uvScale;
    o.layer = iid;
    return o;
}

fragment float4 layerFragment(
    QuadOut in [[stage_in]],
    constant Layer* layers [[buffer(0)]],
    array<texture2d<float>, MAX_SLOTS> camY [[texture(0)]],
    array<texture2d<float>, MAX_SLOTS> camC [[texture(4)]],
    array<texture2d<float>, MAX_SLOTS> mask [[texture(8)]],
    array<texture2d<float>, MAX_SLOTS> ovColor [[texture(12)]],
    array<texture2d<float>, MAX_SLOTS> ovAlpha [[texture(16)]]
) {
    Layer L = layers[in.layer];
    if (L.kind == 0) return float4(L.color.xyz, L.color.a);
    if (L.kind == 3) {
        float3 ycc = rgbToYCbCr(ovColor[L.slot].sample(linearClamp, in.uv).rgb);
        return float4(ycc, ovAlpha[L.slot].sample(linearClamp, in.uv).r);
    }
    float y = camLuma(camY[L.slot].sample(linearClamp, in.uv).r, L.videoRange);
    float2 cc = camChroma(camC[L.slot].sample(linearClamp, in.uv).rg, L.videoRange);
    float a = L.kind == 2 ? saturate(mask[L.slot].sample(linearClamp, in.uv).r) : 1.0f;
    return float4(y, cc, a);
}

kernel void packCanvasNV12Kernel(
    texture2d<float, access::read> canvas [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outC [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 base = gid * 2;
    if (base.x >= outY.get_width() || base.y >= outY.get_height()) return;
    float3 p00 = canvas.read(base).xyz;
    float3 p10 = canvas.read(base + uint2(1, 0)).xyz;
    float3 p01 = canvas.read(base + uint2(0, 1)).xyz;
    float3 p11 = canvas.read(base + uint2(1, 1)).xyz;
    float4 y = float4(p00.x, p10.x, p01.x, p11.x) * (219.0f / 255.0f) + 16.0f / 255.0f;
    outY.write(float4(y.x), base);
    outY.write(float4(y.y), base + uint2(1, 0));
    outY.write(float4(y.z), base + uint2(0, 1));
    outY.write(float4(y.w), base + uint2(1, 1));
    float2 c = (p00.yz + p10.yz + p01.yz + p11.yz) * 0.25f;
    outC.write(float4(c * (224.0f / 255.0f) + 128.0f / 255.0f, 0.0f, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// Iteration 2
// ---------------------------------------------------------------------------
static inline float3 yccToRGB(float3 ycc) {
    return saturate(float3(ycc.x + 1.5748f * ycc.z,
                           ycc.x - 0.1873f * ycc.y - 0.4681f * ycc.z,
                           ycc.x + 1.8556f * ycc.y));
}

template <typename T>
struct Block { vec<T, 4> y; vec<T, 2> c; };

template <typename T>
static inline Block<T> composeBlock(
    int2 base,
    thread const array<texture2d<T>, MAX_SLOTS>& camY,
    thread const array<texture2d<T>, MAX_SLOTS>& camC,
    thread const array<texture2d<T>, MAX_SLOTS>& mask,
    thread const array<texture2d<T>, MAX_SLOTS>& ovColor,
    thread const array<texture2d<T>, MAX_SLOTS>& ovAlpha,
    constant Layer* layers, uint layerCount)
{
    typedef vec<T, 2> T2; typedef vec<T, 3> T3; typedef vec<T, 4> T4;
    Block<T> b; b.y = T4(0); b.c = T2(0);
    for (uint i = 0; i < layerCount; i++) {
        constant Layer& L = layers[i];
        if (base.x + 1 < L.dst.x || base.y + 1 < L.dst.y || base.x >= L.dst.z || base.y >= L.dst.w) continue;
        float2 dstSize = float2(L.dst.zw - L.dst.xy);
        bool inside = base.x >= L.dst.x && base.y >= L.dst.y && base.x + 2 <= L.dst.z && base.y + 2 <= L.dst.w;
        T4 a4 = T4(0); T4 sy4 = T4(0); T2 cSum = T2(0); T aSum = 0;
        if (L.kind == 0) {
            T4 cov = T4(1);
            if (!inside) for (uint k = 0; k < 4; k++) { int2 p = base + int2(k & 1, k >> 1);
                cov[k] = (p.x < L.dst.x || p.y < L.dst.y || p.x >= L.dst.z || p.y >= L.dst.w) ? T(0) : T(1); }
            a4 = cov * T(L.color.a); sy4 = T4(T(L.color.x)); aSum = a4.x + a4.y + a4.z + a4.w; cSum = T2(L.color.yz) * aSum;
        } else {
            for (uint k = 0; k < 4; k++) {
                int2 p = base + int2(k & 1, k >> 1);
                if (!inside && (p.x < L.dst.x || p.y < L.dst.y || p.x >= L.dst.z || p.y >= L.dst.w)) continue;
                float2 uv = L.uv0 + ((float2(p - L.dst.xy) + 0.5f) / dstSize) * L.uvScale;
                if (L.kind == 3) {
                    T3 ycc = T3(rgbToYCbCr(float3(ovColor[L.slot].sample(linearClamp, uv).rgb)));
                    T a = ovAlpha[L.slot].sample(linearClamp, uv).r;
                    a4[k] = a; sy4[k] = ycc.x; cSum += ycc.yz * a; aSum += a;
                } else {
                    T v = camY[L.slot].sample(linearClamp, uv).r;
                    sy4[k] = L.videoRange != 0 ? (v - T(16.0 / 255.0)) * T(255.0 / 219.0) : v;
                    T a = L.kind == 2 ? saturate(mask[L.slot].sample(linearClamp, uv).r) : T(1);
                    a4[k] = a; aSum += a;
                }
            }
            if (L.kind != 3) {
                float2 uv = L.uv0 + ((float2(base) + 1.0f - float2(L.dst.xy)) / dstSize) * L.uvScale;
                T2 v = camC[L.slot].sample(linearClamp, uv).rg;
                T2 cc = L.videoRange != 0 ? (v - T(128.0 / 255.0)) * T(255.0 / 224.0) : (v - T(128.0 / 255.0));
                cSum = cc * aSum;
            }
        }
        b.y = sy4 * a4 + b.y * (T(1) - a4);
        b.c = cSum * T(0.25) + b.c * (T(1) - aSum * T(0.25));
    }
    return b;
}

template <typename T>
static inline void writeBlock(Block<T> b, uint2 gid,
    texture2d<float, access::write> outY, texture2d<float, access::write> outC)
{
    uint2 base = gid * 2;
    float4 y = 16.0f / 255.0f + float4(b.y) * (219.0f / 255.0f);
    outY.write(float4(y.x), base);
    outY.write(float4(y.y), base + uint2(1, 0));
    outY.write(float4(y.z), base + uint2(0, 1));
    outY.write(float4(y.w), base + uint2(1, 1));
    outC.write(float4(128.0f / 255.0f + float2(b.c) * (224.0f / 255.0f), 0.0f, 1.0f), gid);
}

#define FUSED_ARGS(T) \
    texture2d<float, access::write> outY [[texture(0)]], \
    texture2d<float, access::write> outC [[texture(1)]], \
    array<texture2d<T>, MAX_SLOTS> camY [[texture(2)]], \
    array<texture2d<T>, MAX_SLOTS> camC [[texture(6)]], \
    array<texture2d<T>, MAX_SLOTS> mask [[texture(10)]], \
    array<texture2d<T>, MAX_SLOTS> ovColor [[texture(14)]], \
    array<texture2d<T>, MAX_SLOTS> ovAlpha [[texture(18)]], \
    constant Layer* layers [[buffer(0)]], \
    constant uint& layerCount [[buffer(1)]], \
    uint2 gid [[thread_position_in_grid]]

kernel void fused2Kernel(FUSED_ARGS(float)) {
    if (gid.x * 2 >= outY.get_width() || gid.y * 2 >= outY.get_height()) return;
    Block<float> b = composeBlock<float>(int2(gid) * 2, camY, camC, mask, ovColor, ovAlpha, layers, layerCount);
    writeBlock(b, gid, outY, outC);
}

kernel void fused2HalfKernel(FUSED_ARGS(half)) {
    if (gid.x * 2 >= outY.get_width() || gid.y * 2 >= outY.get_height()) return;
    Block<half> b = composeBlock<half>(int2(gid) * 2, camY, camC, mask, ovColor, ovAlpha, layers, layerCount);
    writeBlock(b, gid, outY, outC);
}

// Also writes the half-resolution BGRA preview from the same block.
kernel void fused2PreviewKernel(FUSED_ARGS(half), texture2d<half, access::write> preview [[texture(22)]]) {
    if (gid.x * 2 >= outY.get_width() || gid.y * 2 >= outY.get_height()) return;
    Block<half> b = composeBlock<half>(int2(gid) * 2, camY, camC, mask, ovColor, ovAlpha, layers, layerCount);
    writeBlock(b, gid, outY, outC);
    float yAvg = float(b.y.x + b.y.y + b.y.z + b.y.w) * 0.25f;
    preview.write(half4(half3(yccToRGB(float3(yAvg, float2(b.c)))), 1.0h), gid);
}

// C-tile: canvas stays in tile memory; a tile kernel packs NV12 (and preview).
struct CanvasPixel { half4 color [[color(0)]]; };

kernel void packTileKernel(
    imageblock<CanvasPixel, imageblock_layout_implicit> blk,
    texture2d<float, access::write> outY [[texture(0)]],
    texture2d<float, access::write> outC [[texture(1)]],
    texture2d<half, access::write> preview [[texture(2)]],
    constant uint& writePreview [[buffer(0)]],
    ushort2 lid [[thread_position_in_threadgroup]],
    uint2 gid [[thread_position_in_grid]]
) {
    if ((lid.x & 1) != 0 || (lid.y & 1) != 0) return;
    if (gid.x >= outY.get_width() || gid.y >= outY.get_height()) return;
    half3 p00 = blk.read(lid).color.xyz;
    half3 p10 = blk.read(lid + ushort2(1, 0)).color.xyz;
    half3 p01 = blk.read(lid + ushort2(0, 1)).color.xyz;
    half3 p11 = blk.read(lid + ushort2(1, 1)).color.xyz;
    float4 y = float4(p00.x, p10.x, p01.x, p11.x) * (219.0f / 255.0f) + 16.0f / 255.0f;
    outY.write(float4(y.x), gid);
    outY.write(float4(y.y), gid + uint2(1, 0));
    outY.write(float4(y.z), gid + uint2(0, 1));
    outY.write(float4(y.w), gid + uint2(1, 1));
    float2 c = float2(p00.yz + p10.yz + p01.yz + p11.yz) * 0.25f;
    outC.write(float4(c * (224.0f / 255.0f) + 128.0f / 255.0f, 0.0f, 1.0f), gid / 2);
    if (writePreview != 0) {
        float yAvg = float(p00.x + p10.x + p01.x + p11.x) * 0.25f;
        preview.write(half4(half3(yccToRGB(float3(yAvg, c))), 1.0h), gid / 2);
    }
}

kernel void fused2PreviewFloatKernel(FUSED_ARGS(float), texture2d<half, access::write> preview [[texture(22)]]) {
    if (gid.x * 2 >= outY.get_width() || gid.y * 2 >= outY.get_height()) return;
    Block<float> b = composeBlock<float>(int2(gid) * 2, camY, camC, mask, ovColor, ovAlpha, layers, layerCount);
    writeBlock(b, gid, outY, outC);
    float yAvg = (b.y.x + b.y.y + b.y.z + b.y.w) * 0.25f;
    preview.write(half4(half3(yccToRGB(float3(yAvg, b.c))), 1.0h), gid);
}

kernel void packCanvasNV12PreviewKernel(
    texture2d<float, access::read> canvas [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outC [[texture(2)]],
    texture2d<half, access::write> preview [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 base = gid * 2;
    if (base.x >= outY.get_width() || base.y >= outY.get_height()) return;
    float3 p00 = canvas.read(base).xyz;
    float3 p10 = canvas.read(base + uint2(1, 0)).xyz;
    float3 p01 = canvas.read(base + uint2(0, 1)).xyz;
    float3 p11 = canvas.read(base + uint2(1, 1)).xyz;
    float4 y = float4(p00.x, p10.x, p01.x, p11.x) * (219.0f / 255.0f) + 16.0f / 255.0f;
    outY.write(float4(y.x), base);
    outY.write(float4(y.y), base + uint2(1, 0));
    outY.write(float4(y.z), base + uint2(0, 1));
    outY.write(float4(y.w), base + uint2(1, 1));
    float3 avg = (p00 + p10 + p01 + p11) * 0.25f;
    outC.write(float4(avg.yz * (224.0f / 255.0f) + 128.0f / 255.0f, 0.0f, 1.0f), gid);
    preview.write(half4(half3(yccToRGB(avg)), 1.0h), gid);
}

// Iteration 3: 10-bit unorm canvas stores chroma offset by +0.5.
fragment float4 layerFragmentOffset(
    QuadOut in [[stage_in]],
    constant Layer* layers [[buffer(0)]],
    array<texture2d<float>, MAX_SLOTS> camY [[texture(0)]],
    array<texture2d<float>, MAX_SLOTS> camC [[texture(4)]],
    array<texture2d<float>, MAX_SLOTS> mask [[texture(8)]],
    array<texture2d<float>, MAX_SLOTS> ovColor [[texture(12)]],
    array<texture2d<float>, MAX_SLOTS> ovAlpha [[texture(16)]]
) {
    Layer L = layers[in.layer];
    if (L.kind == 0) return float4(L.color.x, L.color.yz + 0.5f, L.color.a);
    if (L.kind == 3) {
        float3 ycc = rgbToYCbCr(ovColor[L.slot].sample(linearClamp, in.uv).rgb);
        return float4(ycc.x, ycc.yz + 0.5f, ovAlpha[L.slot].sample(linearClamp, in.uv).r);
    }
    float y = camLuma(camY[L.slot].sample(linearClamp, in.uv).r, L.videoRange);
    float2 cc = camChroma(camC[L.slot].sample(linearClamp, in.uv).rg, L.videoRange);
    float a = L.kind == 2 ? saturate(mask[L.slot].sample(linearClamp, in.uv).r) : 1.0f;
    return float4(y, cc + 0.5f, a);
}

kernel void packCanvasOffsetPreviewKernel(
    texture2d<float, access::read> canvas [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outC [[texture(2)]],
    texture2d<half, access::write> preview [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 base = gid * 2;
    if (base.x >= outY.get_width() || base.y >= outY.get_height()) return;
    float3 p00 = canvas.read(base).xyz;
    float3 p10 = canvas.read(base + uint2(1, 0)).xyz;
    float3 p01 = canvas.read(base + uint2(0, 1)).xyz;
    float3 p11 = canvas.read(base + uint2(1, 1)).xyz;
    float4 y = float4(p00.x, p10.x, p01.x, p11.x) * (219.0f / 255.0f) + 16.0f / 255.0f;
    outY.write(float4(y.x), base);
    outY.write(float4(y.y), base + uint2(1, 0));
    outY.write(float4(y.z), base + uint2(0, 1));
    outY.write(float4(y.w), base + uint2(1, 1));
    float3 avg = (p00 + p10 + p01 + p11) * 0.25f - float3(0.0f, 0.5f, 0.5f);
    outC.write(float4(avg.yz * (224.0f / 255.0f) + 128.0f / 255.0f, 0.0f, 1.0f), gid);
    preview.write(half4(half3(yccToRGB(avg)), 1.0h), gid);
}

// Iteration 4: linear-light RGB canvas.
static inline float3 bt709ToLinear(float3 v) {
    v = saturate(v);
    return select(pow((v + 0.099f) / 1.099f, float3(1.0f / 0.45f)), v / 4.5f, v < 0.081f);
}
static inline float3 linearToBT709(float3 l) {
    l = saturate(l);
    return select(1.099f * pow(l, float3(0.45f)) - 0.099f, 4.5f * l, l < 0.018f);
}
fragment float4 layerFragmentLinear(
    QuadOut in [[stage_in]],
    constant Layer* layers [[buffer(0)]],
    array<texture2d<float>, MAX_SLOTS> camY [[texture(0)]],
    array<texture2d<float>, MAX_SLOTS> camC [[texture(4)]],
    array<texture2d<float>, MAX_SLOTS> mask [[texture(8)]],
    array<texture2d<float>, MAX_SLOTS> ovColor [[texture(12)]],
    array<texture2d<float>, MAX_SLOTS> ovAlpha [[texture(16)]]
) {
    Layer L = layers[in.layer];
    float3 rgb; float a;
    if (L.kind == 0) { rgb = yccToRGB(L.color.xyz); a = L.color.a; }
    else if (L.kind == 3) { rgb = ovColor[L.slot].sample(linearClamp, in.uv).rgb; a = ovAlpha[L.slot].sample(linearClamp, in.uv).r; }
    else {
        float y = camLuma(camY[L.slot].sample(linearClamp, in.uv).r, L.videoRange);
        float2 cc = camChroma(camC[L.slot].sample(linearClamp, in.uv).rg, L.videoRange);
        rgb = yccToRGB(float3(y, cc));
        a = L.kind == 2 ? saturate(mask[L.slot].sample(linearClamp, in.uv).r) : 1.0f;
    }
    return float4(bt709ToLinear(rgb), a);
}
kernel void packLinearPreviewKernel(
    texture2d<float, access::read> canvas [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outC [[texture(2)]],
    texture2d<half, access::write> preview [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 base = gid * 2;
    if (base.x >= outY.get_width() || base.y >= outY.get_height()) return;
    float3 l00 = canvas.read(base).rgb, l10 = canvas.read(base + uint2(1, 0)).rgb;
    float3 l01 = canvas.read(base + uint2(0, 1)).rgb, l11 = canvas.read(base + uint2(1, 1)).rgb;
    float3 y00 = rgbToYCbCr(linearToBT709(l00)), y10 = rgbToYCbCr(linearToBT709(l10));
    float3 y01 = rgbToYCbCr(linearToBT709(l01)), y11 = rgbToYCbCr(linearToBT709(l11));
    float4 y = float4(y00.x, y10.x, y01.x, y11.x) * (219.0f / 255.0f) + 16.0f / 255.0f;
    outY.write(float4(y.x), base);
    outY.write(float4(y.y), base + uint2(1, 0));
    outY.write(float4(y.z), base + uint2(0, 1));
    outY.write(float4(y.w), base + uint2(1, 1));
    float3 avg = (y00 + y10 + y01 + y11) * 0.25f;
    outC.write(float4(avg.yz * (224.0f / 255.0f) + 128.0f / 255.0f, 0.0f, 1.0f), gid);
    preview.write(half4(half3(linearToBT709((l00 + l10 + l01 + l11) * 0.25f)), 1.0h), gid);
}
