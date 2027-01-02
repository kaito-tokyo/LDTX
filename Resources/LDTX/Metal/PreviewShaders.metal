// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include <metal_stdlib>
using namespace metal;

static inline float previewSampleUint8(texture2d<uint, access::read> texture, float2 uv, uint channel) {
    float2 size = float2(texture.get_width(), texture.get_height());
    float2 pixel = clamp(uv, float2(0.0f), float2(1.0f)) * size - 0.5f;
    int2 p0 = int2(floor(pixel));
    int2 p1 = p0 + int2(1);
    int2 maxPixel = int2(int(texture.get_width()) - 1, int(texture.get_height()) - 1);
    uint2 c00 = uint2(clamp(p0, int2(0), maxPixel));
    uint2 c10 = uint2(clamp(int2(p1.x, p0.y), int2(0), maxPixel));
    uint2 c01 = uint2(clamp(int2(p0.x, p1.y), int2(0), maxPixel));
    uint2 c11 = uint2(clamp(p1, int2(0), maxPixel));
    float2 f = fract(pixel);
    float v00 = float(texture.read(c00)[channel]);
    float v10 = float(texture.read(c10)[channel]);
    float v01 = float(texture.read(c01)[channel]);
    float v11 = float(texture.read(c11)[channel]);
    return mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y);
}

static inline half previewSampleLuma(texture2d<uint, access::read> luma, float2 uv) {
    return half(previewSampleUint8(luma, uv, 0u) / 255.0f);
}

static inline half2 previewSampleChroma(texture2d<uint, access::read> chroma, float2 uv) {
    return half2(
        half(previewSampleUint8(chroma, uv, 0u) / 255.0f),
        half(previewSampleUint8(chroma, uv, 1u) / 255.0f)
    );
}

static inline half3 yuvFullToRGB(half y, half2 uv) {
    half cb = uv.x - 0.5h;
    half cr = uv.y - 0.5h;
    half r = y + 1.5748h * cr;
    half g = y - 0.1873h * cb - 0.4681h * cr;
    half b = y + 1.8556h * cb;
    return clamp(half3(r, g, b), half3(0.0h), half3(1.0h));
}

// Draw one preview directly into a region of the drawable; no intermediate BGRA image.
kernel void previewNV12RegionKernel(
    texture2d<uint, access::read> sourceLuma [[texture(0)]],
    texture2d<uint, access::read> sourceChroma [[texture(1)]],
    texture2d<half, access::write> outputBGRA [[texture(2)]],
    constant uint4& region [[buffer(0)]],
    constant uint& state [[buffer(1)]],
    constant uint& videoRange [[buffer(2)]],
    constant float2& chromaOffset [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 destination = region.xy + gid;
    if (any(gid >= region.zw) || destination.x >= outputBGRA.get_width()
        || destination.y >= outputBGRA.get_height()) return;
    if (state != 1u && state != 3u) {
        half level = state == 2u ? 0.25h : 0.0h;
        outputBGRA.write(half4(level, level, level, 1.0h), destination);
        return;
    }
    float2 sourceSize = float2(sourceLuma.get_width(), sourceLuma.get_height());
    float2 outputSize = float2(region.zw);
    float scale = min(outputSize.x / sourceSize.x, outputSize.y / sourceSize.y);
    float2 origin = (outputSize - sourceSize * scale) * 0.5f;
    float2 pixel = (float2(gid) + 0.5f - origin) / scale;
    if (any(pixel < 0.0f) || any(pixel >= sourceSize)) {
        outputBGRA.write(half4(0.0h, 0.0h, 0.0h, 1.0h), destination);
        return;
    }
    float2 uv = pixel / sourceSize;
    half luma = previewSampleLuma(sourceLuma, uv);
    if (videoRange != 0u) {
        luma = saturate((luma - 16.0h / 255.0h) * (255.0h / 219.0h));
    }
    if (state == 3u) {
        outputBGRA.write(half4(luma, luma, luma, 1.0h), destination);
        return;
    }
    // Chroma is positioned relative to the center of a 2x2 source block.
    half2 chroma = previewSampleChroma(sourceChroma, (pixel - chromaOffset) / sourceSize);
    if (videoRange != 0u) {
        chroma = (chroma - 128.0h / 255.0h) * (255.0h / 224.0h) + 128.0h / 255.0h;
    }
    outputBGRA.write(half4(yuvFullToRGB(luma, chroma), 1.0h), destination);
}
