// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include <metal_stdlib>
using namespace metal;

// Canvas compositor (Sources/LDTXVideoRendering/docs/canvas-compositor.md).
//
// Components that need blending are drawn into an rgba16Float canvas that holds
// gamma-domain BT.709 Y'CbCr: x = Y' (0...1), y = Cb, z = Cr (centered on 0),
// blended with fixed-function source-over blending on the fragment's alpha.
// canvasPackNV12Kernel writes the composed region into the NV12 buffer.

struct CanvasQuadUniforms {
    float4 destinationRect;  // x0, y0, x1, y1 in canvas pixels
    float2 canvasSize;
    float2 padding;
};

struct CanvasQuadVertex {
    float4 position [[position]];
    float2 uv;  // 0...1 across the destination rectangle
};

vertex CanvasQuadVertex canvasQuadVertex(
    uint vertexID [[vertex_id]],
    constant CanvasQuadUniforms& quad [[buffer(0)]]
) {
    float2 corner = float2(vertexID & 1u, vertexID >> 1u);
    float2 pixel = mix(quad.destinationRect.xy, quad.destinationRect.zw, corner);
    CanvasQuadVertex out;
    out.position = float4(pixel / quad.canvasSize * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
    out.uv = corner;
    return out;
}

static inline float3 canvasRGBToYCbCr(float3 rgb) {
    float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    return float3(y, (rgb.b - y) / 1.8556f, (rgb.r - y) / 1.5748f);
}

// A clipped Direct layer can leave parts of a pooled output uncovered.
kernel void canvasClearScreenKernel(
    texture2d<float, access::write> outputLuma [[texture(0)]],
    texture2d<float, access::write> outputChroma [[texture(1)]],
    constant uint4& covered [[buffer(0)]],
    uint2 block [[thread_position_in_grid]]
) {
    uint2 p = block * 2u;
    if (all(p >= covered.xy) && all(p < covered.zw)) {
        return;
    }
    float4 black = float4(16.0f / 255.0f);
    outputLuma.write(black, p);
    outputLuma.write(black, p + uint2(1, 0));
    outputLuma.write(black, p + uint2(0, 1));
    outputLuma.write(black, p + uint2(1, 1));
    outputChroma.write(float4(128.0f / 255.0f), block);
}

// MARK: Solid color and gradients

fragment float4 canvasSolidColorFragment(
    CanvasQuadVertex in [[stage_in]],
    constant float4& color [[buffer(0)]]
) {
    return color;
}

struct CanvasGradientUniforms {
    float4 color0;    // Y', Cb, Cr, alpha
    float4 color1;
    float4 geometry;  // linear: point0.xy, axis.zw; radial: center.xy, inner, outer; conic: center.xy, start angle
};

fragment float4 canvasLinearGradientFragment(
    CanvasQuadVertex in [[stage_in]],
    constant CanvasGradientUniforms& g [[buffer(0)]]
) {
    float2 axis = g.geometry.zw;
    float t = saturate(dot(in.uv - g.geometry.xy, axis) / dot(axis, axis));
    return mix(g.color0, g.color1, t);
}

fragment float4 canvasRadialGradientFragment(
    CanvasQuadVertex in [[stage_in]],
    constant CanvasGradientUniforms& g [[buffer(0)]]
) {
    float t = saturate((distance(in.uv, g.geometry.xy) - g.geometry.z) / (g.geometry.w - g.geometry.z));
    return mix(g.color0, g.color1, t);
}

fragment float4 canvasConicGradientFragment(
    CanvasQuadVertex in [[stage_in]],
    constant CanvasGradientUniforms& g [[buffer(0)]]
) {
    constexpr float invTwoPi = 0.15915494309189533577f;
    float2 delta = in.uv - g.geometry.xy;
    float t = fract((atan2(delta.y, delta.x) - g.geometry.z) * invTwoPi);
    return mix(g.color0, g.color1, t);
}

fragment float4 canvasTestPatternFragment(
    CanvasQuadVertex in [[stage_in]],
    constant float& timeSeconds [[buffer(0)]]
) {
    float t = timeSeconds * 0.5f;
    float right = step(0.5f, fract(in.uv.x * 12.0f - t));
    float left = step(0.5f, fract(in.uv.x * 11.0f + t));
    float down = step(0.5f, fract(in.uv.y * 8.0f - t));
    float up = step(0.5f, fract(in.uv.y * 7.0f + t));
    float3 rgb = float3((right + up) * 0.5f, (left + down) * 0.5f, (right + left + up + down) * 0.25f);
    return float4(canvasRGBToYCbCr(rgb), 1.0f);
}

// MARK: Camera input

// 0: no mask, 1: one-component 8-bit unsigned integer mask, 2: share of the foreground.
// The share of the foreground is the refined mask of LDTXBackgroundSegmentation: a pixel is in the
// foreground where the bilinear sample of the share is at least one half, as the MaskCompositor of
// obs-backgroundremoval removes the background.
constant uint canvasCameraAlphaKind [[function_constant(0)]];
constant bool canvasCameraHasAlpha8 = canvasCameraAlphaKind == 1u;
constant bool canvasCameraHasForegroundShare = canvasCameraAlphaKind == 2u;

struct CanvasCameraUniforms {
    float2 sourceOrigin;  // normalized crop origin
    float2 sourceScale;   // normalized crop size
    uint videoRange;
    uint padding0;
    float2 chromaOffset;
    float4 lumaBounds;
    float4 chromaBounds;
};

constexpr sampler canvasLinearClamp(coord::normalized, address::clamp_to_edge, filter::linear);

static inline float2 canvasChromaUV(float2 uv, constant CanvasCameraUniforms& camera) {
    return clamp(uv + camera.chromaOffset, camera.chromaBounds.xy, camera.chromaBounds.zw);
}

static inline float canvasSampleUint8(texture2d<uint, access::read> texture, float2 uv) {
    float2 size = float2(texture.get_width(), texture.get_height());
    float2 pixel = clamp(uv, float2(0.0f), float2(1.0f)) * size - 0.5f;
    int2 p0 = int2(floor(pixel));
    int2 maxPixel = int2(size) - 1;
    uint2 c00 = uint2(clamp(p0, int2(0), maxPixel));
    uint2 c10 = uint2(clamp(p0 + int2(1, 0), int2(0), maxPixel));
    uint2 c01 = uint2(clamp(p0 + int2(0, 1), int2(0), maxPixel));
    uint2 c11 = uint2(clamp(p0 + int2(1, 1), int2(0), maxPixel));
    float2 f = fract(pixel);
    float v00 = float(texture.read(c00).r);
    float v10 = float(texture.read(c10).r);
    float v01 = float(texture.read(c01).r);
    float v11 = float(texture.read(c11).r);
    return mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y) / 255.0f;
}

fragment float4 canvasCameraFragment(
    CanvasQuadVertex in [[stage_in]],
    constant CanvasCameraUniforms& camera [[buffer(0)]],
    texture2d<float> luma [[texture(0)]],
    texture2d<float> chroma [[texture(1)]],
    texture2d<uint, access::read> alpha8 [[texture(2), function_constant(canvasCameraHasAlpha8)]],
    texture2d<float> foregroundShare [[texture(3), function_constant(canvasCameraHasForegroundShare)]]
) {
    float2 uv = camera.sourceOrigin + in.uv * camera.sourceScale;
    float2 lumaUV = clamp(uv, camera.lumaBounds.xy, camera.lumaBounds.zw);
    float y = luma.sample(canvasLinearClamp, lumaUV).r;
    float2 c = chroma.sample(canvasLinearClamp, canvasChromaUV(uv, camera)).rg - 128.0f / 255.0f;
    if (camera.videoRange != 0u) {
        y = (y - 16.0f / 255.0f) * (255.0f / 219.0f);
        c *= 255.0f / 224.0f;
    }
    float a = 1.0f;
    if (canvasCameraHasAlpha8) {
        a = canvasSampleUint8(alpha8, uv);
    } else if (canvasCameraHasForegroundShare) {
        a = step(0.5f, foregroundShare.sample(canvasLinearClamp, uv).r);
    }
    return float4(saturate(y), c, a);
}

// Direct places 420v texels at integer coordinates. Replicating each original CbCr
// across its own 2x2 block makes a partial overlay affect just the covered pixels.
fragment float4 canvasDirectScreenFragment(
    CanvasQuadVertex in [[stage_in]],
    constant uint4& origins [[buffer(0)]],
    constant float4& sampling [[buffer(1)]], // shift and visible extent in chroma texels
    texture2d<float, access::read> luma [[texture(0)]],
    texture2d<float> chroma [[texture(1)]]
) {
    uint2 pixel = origins.xy + (uint2(in.position.xy) - origins.zw);
    float y = (luma.read(pixel).r * 255.0f - 16.0f) / 219.0f;
    uint2 block = pixel / 2u;
    float2 cbcr;
    if (all(sampling.xy == 0.0f)) {
        cbcr = chroma.read(block).rg;
    } else {
        // Clamp interpolation to the visible crop, even inside a larger texture.
        float2 first = float2(origins.xy / 2u);
        float2 last = first + sampling.zw - 1.0f;
        float2 sampleBlock = clamp(float2(block) + sampling.xy, first, last);
        float2 size = float2(chroma.get_width(), chroma.get_height());
        cbcr = chroma.sample(canvasLinearClamp, (sampleBlock + 0.5f) / size).rg;
    }
    float2 c = (cbcr * 255.0f - 128.0f) / 224.0f;
    return float4(y, c, 1.0f);
}

// MARK: Retained texture

constant bool canvasRetainedHasAlpha [[function_constant(1)]];

struct CanvasRetainedUniforms {
    float2 sourceOrigin;
    float2 sourceScale;
};

fragment float4 canvasRetainedTextureFragment(
    CanvasQuadVertex in [[stage_in]],
    constant CanvasRetainedUniforms& retained [[buffer(0)]],
    texture2d<float> color [[texture(0)]],
    texture2d<float> alpha [[texture(1), function_constant(canvasRetainedHasAlpha)]]
) {
    float2 uv = retained.sourceOrigin + in.uv * retained.sourceScale;
    float3 ycc = canvasRGBToYCbCr(saturate(color.sample(canvasLinearClamp, uv).rgb));
    float a = canvasRetainedHasAlpha ? alpha.sample(canvasLinearClamp, uv).r : 1.0f;
    return float4(ycc, a);
}

// MARK: Pack

// Video inputs are already aligned to the output grid. Average all four
// contributions so an overlay on just one row or column remains visible.
kernel void canvasPackNV12Kernel(
    texture2d<float, access::read> canvas [[texture(0)]],
    texture2d<float, access::write> outputLuma [[texture(1)]],
    texture2d<float, access::write> outputChroma [[texture(2)]],
    constant uint& videoRange [[buffer(0)]],
    constant uint2& firstBlock [[buffer(1)]],
    uint2 offset [[thread_position_in_grid]]
) {
    uint2 gid = firstBlock + offset;
    if (gid.x >= outputChroma.get_width() || gid.y >= outputChroma.get_height()) {
        return;
    }
    uint2 size = uint2(outputLuma.get_width(), outputLuma.get_height());
    uint2 base = gid * 2u;
    float lumaScale = videoRange != 0u ? 219.0f / 255.0f : 1.0f;
    float lumaOffset = videoRange != 0u ? 16.0f / 255.0f : 0.0f;
    float chromaScale = videoRange != 0u ? 224.0f / 255.0f : 1.0f;
    float2 chromaSum = float2(0.0f);
    bool directBlock = videoRange != 0u;
    float count = 0.0f;
    for (uint k = 0u; k < 4u; k++) {
        uint2 p = base + uint2(k & 1u, k >> 1u);
        if (p.x >= size.x || p.y >= size.y) {
            continue;
        }
        float4 ycc = canvas.read(p);
        // Untouched Direct pixels preserve even footroom and headroom code values.
        bool direct = videoRange != 0u && ycc.a == 1.0f;
        directBlock = directBlock && direct;
        float y = direct ? ycc.x : saturate(ycc.x);
        outputLuma.write(float4(y * lumaScale + lumaOffset), p);
        chromaSum += ycc.yz;
        count += 1.0f;
    }
    float2 c = chromaSum / count;
    if (!directBlock) {
        c = clamp(c, float2(-0.5f), float2(0.5f));
    }
    outputChroma.write(float4(c * chromaScale + 128.0f / 255.0f, 0.0f, 1.0f), gid);
}

struct CanvasDirectChromaUniforms {
    CanvasCameraUniforms camera;
    uint2 firstBlock;
    uint layerIndex;
    uint layerCount;
    uint outputVideoRange;
};

// Replace the packed chroma only where this opaque camera owns the entire block.
// Preserve the per-pixel blend wherever a later layer could cover even one pixel.
kernel void canvasDirectCameraChromaKernel(
    texture2d<float> chroma [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant CanvasDirectChromaUniforms& uniforms [[buffer(0)]],
    constant uint4* rects [[buffer(1)]],
    uint2 tid [[thread_position_in_grid]]
) {
    uint2 gid = tid + uniforms.firstBlock;
    uint2 base = gid * 2u;
    for (uint i = uniforms.layerIndex + 1u; i < uniforms.layerCount; ++i) {
        uint4 rect = rects[i];
        if (all(rect.xy < rect.zw) && all(base < rect.zw) && all(base + 2u > rect.xy)) {
            return;
        }
    }

    uint4 rect = rects[uniforms.layerIndex];
    float2 center = float2(base - rect.xy) + 1.0f;
    float2 uv = uniforms.camera.sourceOrigin
        + center / float2(rect.zw - rect.xy) * uniforms.camera.sourceScale;
    float2 c = chroma.sample(canvasLinearClamp, canvasChromaUV(uv, uniforms.camera)).rg - 128.0f / 255.0f;
    if (uniforms.camera.videoRange != 0u) {
        c *= 255.0f / 224.0f;
    }
    float scale = uniforms.outputVideoRange != 0u ? 224.0f / 255.0f : 1.0f;
    c = clamp(c, float2(-0.5f), float2(0.5f)) * scale + 128.0f / 255.0f;
    output.write(float4(c, 0.0f, 1.0f), gid);
}
