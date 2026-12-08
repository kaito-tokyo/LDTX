// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include <metal_stdlib>
using namespace metal;

// Mirrors LDTXWebWidgetItem in LDTXWebWidgetWire.h; the item array is copied as is.
struct WebWidgetItem {
    float m[6];
    float x, y, w, h;
    float opacity;
    float radii[8];
    float borderWidth;
    float fontSize;
    float letterSpacing;
    float wordSpacing;
    float clip[4];
    float clipRadii[8];
    uint fill;
    uint border;
    uint source;
    uint fontFamily;
    uint glyphStart;
    uint glyphCount;
    ushort fontWeight;
    uchar kind;
    uchar italic;
    uchar hasClip;
    uchar reserved[3];
};

// Premultiplied colors resolved from an item's string table entries.
struct WebWidgetItemColors {
    float4 fill;
    float4 border;
};

struct WebWidgetUniforms {
    // Target pixels per canvas (viewport) pixel.
    float scale;
    float2 targetSize;
};

// A textured quad in an item's untransformed CSS pixels.
struct WebWidgetQuad {
    float4 rect;
    uint item;
};

struct WebWidgetVertexOutput {
    float4 position [[position]];
    float2 local;
    float2 canvas;
    uint item [[flat]];
};

constant float2 webWidgetCorners[6] = {
    float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 0), float2(1, 1), float2(0, 1)
};

static float2 webWidgetTransform(constant WebWidgetItem& item, float2 p) {
    return float2(item.m[0] * p.x + item.m[2] * p.y + item.m[4],
                  item.m[1] * p.x + item.m[3] * p.y + item.m[5]);
}

static WebWidgetVertexOutput webWidgetVertex(constant WebWidgetItem& item, float4 rect, float2 corner,
                                             uint index, constant WebWidgetUniforms& uniforms) {
    float2 local = rect.xy + corner * rect.zw;
    float2 canvas = webWidgetTransform(item, local);
    float2 target = canvas * uniforms.scale;
    WebWidgetVertexOutput output;
    output.position = float4(target.x / uniforms.targetSize.x * 2 - 1,
                             1 - target.y / uniforms.targetSize.y * 2, 0, 1);
    output.local = local;
    output.canvas = canvas;
    output.item = index;
    return output;
}

vertex WebWidgetVertexOutput webWidgetBoxVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetUniforms& uniforms [[buffer(1)]]
) {
    constant WebWidgetItem& item = items[instanceID];
    // Grow the quad by about a pixel and a half so the edge can be antialiased.
    float pixels = max(length(float2(item.m[0], item.m[1])), length(float2(item.m[2], item.m[3])))
        * uniforms.scale;
    float margin = 1.5 / max(pixels, 1e-3);
    float4 rect = float4(item.x - margin, item.y - margin, item.w + 2 * margin, item.h + 2 * margin);
    return webWidgetVertex(item, rect, webWidgetCorners[vertexID], instanceID, uniforms);
}

vertex WebWidgetVertexOutput webWidgetQuadVertex(
    uint vertexID [[vertex_id]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetUniforms& uniforms [[buffer(1)]],
    constant WebWidgetQuad& quad [[buffer(2)]]
) {
    return webWidgetVertex(items[quad.item], quad.rect, webWidgetCorners[vertexID], quad.item, uniforms);
}

// Corner radii: the horizontal radii of the top left, top right, bottom right and bottom left
// corners, and their vertical radii.
struct WebWidgetRadii {
    float4 x;
    float4 y;
};

// Radii in the order of LDTXWebWidgetRadii, scaled down together as CSS does where two corners
// would overlap along a side of a box of `size`.
static WebWidgetRadii webWidgetRadii(constant float* r, float2 size) {
    WebWidgetRadii radii = { max(float4(r[0], r[2], r[4], r[6]), 0.0), max(float4(r[1], r[3], r[5], r[7]), 0.0) };
    float4 sums = float4(radii.x.x + radii.x.y, radii.x.w + radii.x.z, radii.y.x + radii.y.w, radii.y.y + radii.y.z);
    float4 sides = float4(size.x, size.x, size.y, size.y);
    float4 fits = select(float4(1), sides / sums, sums > sides);
    float f = min(min(fits.x, fits.y), min(fits.z, fits.w));
    radii.x *= f;
    radii.y *= f;
    return radii;
}

// Signed distance from p to a rectangle centered at the origin with elliptical corners. A
// circular corner's distance is exact; an elliptical one's is estimated from its implicit
// function's gradient, which is enough to antialias its edge.
static float webWidgetRoundedRect(float2 p, float2 halfSize, WebWidgetRadii radii) {
    uint corner = p.y < 0 ? (p.x < 0 ? 0 : 1) : (p.x < 0 ? 3 : 2);
    float2 r = float2(radii.x[corner], radii.y[corner]);
    if (r.x == r.y) {
        float2 q = abs(p) - halfSize + r.x;
        return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r.x;
    }
    float2 q = abs(p) - halfSize + r;
    if (all(q > 0)) {
        float2 n = q / r;
        float l = length(n);
        return (l - 1) * l / length(n / r);
    }
    return max(q.x - r.x, q.y - r.y);
}

static WebWidgetRadii webWidgetInset(WebWidgetRadii radii, float width) {
    return { max(radii.x - width, 0.0), max(radii.y - width, 0.0) };
}

// Opacity and clip, shared by every item kind. The clip is compared in canvas pixels, its edges
// sharp and its rounded corners antialiased.
static float webWidgetCoverage(constant WebWidgetItem& item, float2 canvas) {
    float coverage = item.opacity;
    if (item.hasClip != 0) {
        float2 low = float2(item.clip[0], item.clip[1]);
        float2 size = float2(item.clip[2], item.clip[3]);
        if (any(canvas < low) || any(canvas >= low + size)) {
            return 0;
        }
        WebWidgetRadii radii = webWidgetRadii(item.clipRadii, size);
        if (any(radii.x > 0) && any(radii.y > 0)) {
            float d = webWidgetRoundedRect(canvas - low - size * 0.5, size * 0.5, radii);
            coverage *= saturate(0.5 - d / max(fwidth(d), 1e-4));
        }
    }
    return coverage;
}

fragment float4 webWidgetBoxFragment(
    WebWidgetVertexOutput input [[stage_in]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]]
) {
    constant WebWidgetItem& item = items[input.item];
    float2 halfSize = float2(item.w, item.h) * 0.5;
    float2 p = input.local - float2(item.x, item.y) - halfSize;
    WebWidgetRadii radii = webWidgetRadii(item.radii, halfSize * 2);
    float outer = webWidgetRoundedRect(p, halfSize, radii);
    float aa = max(fwidth(outer), 1e-4);
    float outerCoverage = saturate(0.5 - outer / aa);
    float innerCoverage = outerCoverage;
    float borderWidth = max(item.borderWidth, 0.0);
    if (borderWidth > 0) {
        float2 innerHalf = halfSize - borderWidth;
        if (all(innerHalf > 0)) {
            float inner = webWidgetRoundedRect(p, innerHalf, webWidgetInset(radii, borderWidth));
            innerCoverage = min(saturate(0.5 - inner / aa), outerCoverage);
        } else {
            innerCoverage = 0;
        }
    }
    float ring = outerCoverage - innerCoverage;
    WebWidgetItemColors color = colors[input.item];
    // The background extends under the border, which is painted over it. Under an opaque border
    // it stops at the border's inner edge, so that it doesn't bleed through the antialiased
    // outer edge.
    float4 result = color.fill * (color.border.a >= 1 && borderWidth > 0 ? innerCoverage : outerCoverage);
    result = color.border * ring + result * (1 - color.border.a * ring);
    return result * webWidgetCoverage(item, input.canvas);
}

fragment float4 webWidgetTextureFragment(
    WebWidgetVertexOutput input [[stage_in]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetQuad& quad [[buffer(2)]],
    texture2d<float> texture [[texture(0)]]
) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_zero);
    float2 uv = (input.local - quad.rect.xy) / quad.rect.zw;
    float4 color = texture.sample(linearClamp, uv);
    return color * webWidgetCoverage(items[input.item], input.canvas);
}

// n / 255 as Core Graphics approximates it for each term of a text composite, times 256.
static float4 webWidgetDivide255(float4 n) {
    return n + floor(n / 256) + 1;
}

// Composites one impression of text with coverage a (0 to 255) of a color whose straight
// components are `source` and alpha `alpha` (0 to 255) over the premultiplied destination d, in
// 8-bit steps as Core Graphics composites text. Opaque black is floor(d (255 - a) / 255). Any
// other opaque color divides s a and d (255 - a) by 255 on their own as n + n / 256 + 1 in
// 1 / 256 steps and floors their sum, which rounds up where an exact division would leave 254 /
// 255. A translucent color rounds its premultiplied color, its effective coverage e and each term
// on its own. Sweeps of every color component, coverage and destination against Core Graphics
// matched these exactly over opaque, translucent and transparent destinations.
static float4 webWidgetCompositeText(float4 d, float4 source, float alpha, float a) {
    if (a <= 0) {
        return d;
    }
    if (alpha >= 255) {
        if (all(source.rgb == 0)) {
            return floor((source * a + d * (255 - a)) / 255);
        }
        return floor((webWidgetDivide255(source * a) + webWidgetDivide255(d * (255 - a))) / 256);
    }
    float4 premultiplied = rint(source * alpha / 255);
    float e = rint(a * alpha / 255);
    float4 result = rint(premultiplied * a / 255) + rint(d * (255 - e) / 255);
    // The alpha term is e itself; computed apart, it can round the other way where a is a half
    // step, as under opacity 0.5, and leave an opaque page at 254.
    result.a = e + rint(d.a * (255 - e) / 255);
    return result;
}

// Fills the text color through a line's coverage over the canvas pixel under it, one slice
// after another: slice k holds the k-th glyph drawn over the pixel in WebKit's order, so
// overlapping glyphs and synthetic bold impressions are composited one at a time.
fragment float4 webWidgetTextFragment(
    WebWidgetVertexOutput input [[stage_in]],
    float4 destination [[color(0)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    constant WebWidgetQuad& quad [[buffer(2)]],
    texture2d_array<float> coverage [[texture(0)]]
) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_zero);
    float2 uv = (input.local - quad.rect.xy) / quad.rect.zw;
    float scale = 255 * webWidgetCoverage(items[input.item], input.canvas);
    float4 color = colors[input.item].fill;
    // Core Graphics rounds 8-bit color halves away from zero (0.7 is 179, not 178).
    float alpha = floor(color.a * 255 + 0.5);
    float4 source = float4(color.a > 0 ? floor(saturate(color.rgb / color.a) * 255 + 0.5) : float3(0), 255);
    float4 d = rint(destination * 255);
    // At most WebWidgetTextRasterizer.Layers.maximumSlices.
    uint slices = min(coverage.get_array_size(), 8u);
    for (uint slice = 0; slice < slices; slice++) {
        float a = coverage.sample(linearClamp, uv, slice).r * scale;
        // A texel sampled at its center comes back within rounding of a whole step.
        a = abs(a - rint(a)) < 0.01 ? rint(a) : a;
        d = webWidgetCompositeText(d, source, alpha, a);
    }
    return d / 255;
}

// A glyph raster of a line drawn from the atlas, in an item's untransformed CSS pixels.
struct WebWidgetGlyph {
    float4 rect;
    float4 texels;
    uint item;
};

struct WebWidgetGlyphOutput {
    float4 position [[position]];
    float2 local;
    float2 canvas;
    uint item [[flat]];
    float4 rect [[flat]];
    float4 texels [[flat]];
};

vertex WebWidgetGlyphOutput webWidgetGlyphVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetUniforms& uniforms [[buffer(1)]],
    constant WebWidgetGlyph* glyphs [[buffer(2)]]
) {
    constant WebWidgetGlyph& glyph = glyphs[instanceID];
    WebWidgetVertexOutput v = webWidgetVertex(items[glyph.item], glyph.rect, webWidgetCorners[vertexID],
                                              glyph.item, uniforms);
    WebWidgetGlyphOutput output;
    output.position = v.position;
    output.local = v.local;
    output.canvas = v.canvas;
    output.item = glyph.item;
    output.rect = glyph.rect;
    output.texels = glyph.texels;
    return output;
}

// Composites one glyph raster as webWidgetTextFragment composites one slice. A line's glyphs
// are instances of one draw, and Apple GPUs run fragments that read the color attachment in
// primitive order, so overlapping glyphs composite in the order the slices keep.
fragment float4 webWidgetGlyphFragment(
    WebWidgetGlyphOutput input [[stage_in]],
    float4 destination [[color(0)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    texture2d<float> atlas [[texture(0)]]
) {
    float2 position = (input.local - input.rect.xy) / input.rect.zw * input.texels.zw;
    uint2 texel = uint2(input.texels.xy + clamp(floor(position), float2(0), input.texels.zw - 1));
    float scale = 255 * webWidgetCoverage(items[input.item], input.canvas);
    float4 color = colors[input.item].fill;
    float alpha = floor(color.a * 255 + 0.5);
    float4 source = float4(color.a > 0 ? floor(saturate(color.rgb / color.a) * 255 + 0.5) : float3(0), 255);
    float4 d = rint(destination * 255);
    float a = atlas.read(texel).r * scale;
    a = abs(a - rint(a)) < 0.01 ? rint(a) : a;
    return webWidgetCompositeText(d, source, alpha, a) / 255;
}

// An image stretched over the item's box, masked by its rounded corners.
fragment float4 webWidgetImageFragment(
    WebWidgetVertexOutput input [[stage_in]],
    constant WebWidgetItem* items [[buffer(0)]],
    texture2d<float> texture [[texture(0)]]
) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    constant WebWidgetItem& item = items[input.item];
    float2 halfSize = float2(item.w, item.h) * 0.5;
    float2 p = input.local - float2(item.x, item.y) - halfSize;
    float distance = webWidgetRoundedRect(p, halfSize, webWidgetRadii(item.radii, halfSize * 2));
    float mask = saturate(0.5 - distance / max(fwidth(distance), 1e-4));
    float2 uv = (input.local - float2(item.x, item.y)) / float2(item.w, item.h);
    float4 color = texture.sample(linearClamp, uv);
    return color * mask * webWidgetCoverage(item, input.canvas);
}

struct WebWidgetFullScreenOutput {
    float4 position [[position]];
};

vertex WebWidgetFullScreenOutput webWidgetFullScreenVertex(uint vertexID [[vertex_id]]) {
    float2 p = float2((vertexID << 1) & 2, vertexID & 2);
    WebWidgetFullScreenOutput output;
    output.position = float4(p * 2 - 1, 0, 1);
    return output;
}

struct WebWidgetSplitOutput {
    half4 color [[color(1)]];
    half4 alpha [[color(2)]];
};

// Splits the premultiplied canvas pixel under it into straight RGB565 color and R8 alpha, the
// overlay boundary the compositor reads, as the last draw of the canvas pass.
fragment WebWidgetSplitOutput webWidgetSplitFragment(
    WebWidgetFullScreenOutput input [[stage_in]],
    float4 premultiplied [[color(0)]]
) {
    float alpha = premultiplied.a;
    float3 straight = alpha > 0 ? saturate(premultiplied.rgb / alpha) : float3(0);
    WebWidgetSplitOutput output;
    output.color = half4(half3(straight), 1.0h);
    output.alpha = half4(half(alpha), 0.0h, 0.0h, 1.0h);
    return output;
}
