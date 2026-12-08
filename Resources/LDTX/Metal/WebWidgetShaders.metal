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
    float radius;
    float borderWidth;
    float fontSize;
    float letterSpacing;
    float wordSpacing;
    float clip[4];
    float clipRadii[4];
    float radii[4];
    float gradient[4];
    float shadow[4];
    uint fill;
    uint border;
    uint source;
    uint fontFamily;
    uint glyphStart;
    uint glyphCount;
    uint sideColors[3];
    ushort fontWeight;
    uchar kind;
    uchar italic;
    uchar hasClip;
    uchar typeset;
    uchar mitered;
    uchar layered;
    uchar tiled;
    uchar radial;
    uchar conic;
    uchar tabular;
    uchar blend;
    uchar inner;
    uchar unsmoothed;
    uchar skipsInk;
    uchar seamed;
    uchar upright;
    uchar smallCaps;
    // Zero, as in the C struct, which names its tail padding.
    uchar reserved[1];
};

// Whether a pipeline draws into the layer of the group being drawn (color 3) instead of the
// canvas (color 0); its pipeline writes only that attachment (H109).
constant bool webWidgetLayered [[function_constant(0)]];

// A fragment's color for the canvas and the group layer; a pipeline's write mask keeps one.
struct WebWidgetTarget {
    float4 canvas [[color(0)]];
    float4 layer [[color(3)]];
};

static WebWidgetTarget webWidgetTarget(float4 color) {
    WebWidgetTarget target;
    target.canvas = color;
    target.layer = color;
    return target;
}

// Premultiplied colors resolved from an item's string table entries.
struct WebWidgetItemColors {
    float4 fill;
    // The top side's border color, and the right, bottom and left sides' (H140).
    float4 border;
    float4 right;
    float4 bottom;
    float4 left;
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
    // 1 when rect is in canvas pixels, drawn without the item's transform (H71).
    uint untransformed;
};

struct WebWidgetVertexOutput {
    float4 position [[position]];
    float2 local;
    float2 canvas;
    uint item [[flat]];
    // For an item without a transform, its box and the box inside its border, snapped to whole
    // target pixels as WebKit snaps them (left, top, right, bottom); otherwise left > right.
    float4 snapped [[flat]];
    float4 snappedInner [[flat]];
    // For an item under a transform without rotation or skew, its box and the box inside its
    // border in target pixels, unsnapped; otherwise left > right.
    float4 aligned [[flat]];
    float4 alignedInner [[flat]];
    // For an item under a rotation or skew, the corners of its snapped local box in target
    // pixels, two to a vector, and the target scale in rotated; otherwise rotated is 0.
    float4 cornersA [[flat]];
    float4 cornersB [[flat]];
    float rotated [[flat]];
    // Its snapped local box and radii in target pixels, and the transform's translation there.
    float4 localBox [[flat]];
    float4 shiftRadius [[flat]];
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
    bool untransformed = item.m[0] == 1 && item.m[1] == 0 && item.m[2] == 0 && item.m[3] == 1
        && item.m[4] == 0 && item.m[5] == 0;
    float2 low = round(float2(item.x, item.y) * uniforms.scale);
    float2 high = round(float2(item.x + item.w, item.y + item.h) * uniforms.scale);
    // A part of an underline skipping ink ends where a gap starts or ends, unsnapped, as WebKit
    // fills it (H156): bit 1 marks its left end, bit 2 its right.
    if ((item.skipsInk & 2) != 0) {
        low.x = item.x * uniforms.scale;
    }
    if ((item.skipsInk & 4) != 0) {
        high.x = (item.x + item.w) * uniforms.scale;
    }
    float border = round(max(item.borderWidth, 0.0) * uniforms.scale);
    output.snapped = untransformed ? float4(low, high) : float4(1, 0, 0, 0);
    output.snappedInner = float4(low + border, high - border);
    bool axisAligned = item.m[1] == 0 && item.m[2] == 0 && item.m[0] != 0 && item.m[3] != 0;
    // The local box, snapped to target pixels as without a transform, under the transform.
    float2 stretch = float2(item.m[0], item.m[3]);
    float2 shift = float2(item.m[4], item.m[5]) * uniforms.scale;
    float2 a = low * stretch + shift;
    float2 b = high * stretch + shift;
    float2 inset = abs(float2(item.m[0], item.m[3])) * max(item.borderWidth, 0.0) * uniforms.scale;
    float4 box = float4(min(a, b), max(a, b));
    output.aligned = axisAligned && !untransformed ? box : float4(1, 0, 0, 0);
    output.alignedInner = float4(box.xy + inset, box.zw - inset);
    float2x2 linear = float2x2(float2(item.m[0], item.m[1]), float2(item.m[2], item.m[3]));
    output.cornersA = float4(linear * low + shift, linear * float2(high.x, low.y) + shift);
    output.cornersB = float4(linear * high + shift, linear * float2(low.x, high.y) + shift);
    output.rotated = axisAligned ? 0 : uniforms.scale;
    output.localBox = float4(low, high);
    // WebKit keeps a radius in 1/64 CSS pixels, shrinks one that doesn't fit, and scales it with
    // the snapped box on each axis (H49, H52).
    float css = min(floor(max(item.radius, 0.0) * 64) / 64, min(item.w, item.h) / 2);
    float2 radius = css * (high - low) / max(float2(item.w, item.h), 1e-6);
    output.shiftRadius = float4(shift, radius);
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
    if (quad.untransformed == 0) {
        return webWidgetVertex(items[quad.item], quad.rect, webWidgetCorners[vertexID], quad.item, uniforms);
    }
    float2 canvas = quad.rect.xy + webWidgetCorners[vertexID] * quad.rect.zw;
    float2 target = canvas * uniforms.scale;
    WebWidgetVertexOutput output = {};
    output.position = float4(target.x / uniforms.targetSize.x * 2 - 1,
                             1 - target.y / uniforms.targetSize.y * 2, 0, 1);
    output.local = canvas;
    output.canvas = canvas;
    output.item = quad.item;
    return output;
}

// 1 where the target pixel centered at `position` lies in `rect` (left, top, right, bottom).
static float webWidgetInside(float2 position, float4 rect) {
    return all(position > rect.xy) && all(position < rect.zw) ? 1.0 : 0.0;
}

// The area of the target pixel centered at `position` that `rect` (left, top, right, bottom)
// covers.
static float webWidgetOverlap(float2 position, float4 rect) {
    float2 overlap = saturate(min(position + 0.5, rect.zw) - max(position - 0.5, rect.xy));
    return overlap.x * overlap.y;
}

// Clips the convex `polygon` of `count` vertices to the side of the edge from `from` to `to`
// that `orientation` names.
static void webWidgetClip(thread float2* polygon, thread int& count, float2 from, float2 to,
                          float orientation) {
    float2 edge = to - from;
    float2 normal = float2(-edge.y, edge.x) * orientation;
    if (all(normal == 0)) {
        return;
    }
    float2 clipped[12];
    int kept = 0;
    for (int i = 0; i < count; i++) {
        float2 p = polygon[i];
        float2 q = polygon[(i + 1) % count];
        float dp = dot(p - from, normal);
        float dq = dot(q - from, normal);
        if (dp >= 0 && kept < 12) {
            clipped[kept++] = p;
        }
        if ((dp >= 0) != (dq >= 0) && kept < 12) {
            clipped[kept++] = p + (q - p) * (dp / (dp - dq));
        }
    }
    count = kept;
    for (int i = 0; i < count; i++) {
        polygon[i] = clipped[i];
    }
}

// The area of the target pixel centered at `position` inside a rounded rectangle, its local box
// and radii in target pixels under `linear` and `shift`, its arcs flattened into 32 segments each
// (H62).
static float webWidgetRoundedQuadArea(float2 position, float4 box, float2 radius, float2x2 linear,
                                      float2 shift) {
    // Clipped relative to the pixel's corner, for precision.
    float2 a = position - 0.5;
    shift -= a;
    float2 polygon[12] = { float2(0), float2(1, 0), float2(1), float2(0, 1) };
    int count = 4;
    float orientation = sign(determinant(linear));
    const int segments = 32;
    float2 centers[4] = {
        box.xy + radius, float2(box.z - radius.x, box.y + radius.y), box.zw - radius,
        float2(box.x + radius.x, box.w - radius.y)
    };
    float2 previous = linear * (centers[3] + radius * float2(-1, 0)) + shift;
    for (int c = 0; c < 4 && count > 0; c++) {
        for (int j = 0; j <= segments && count > 0; j++) {
            float t = M_PI_F * (1 + 0.5 * (float(c) + float(j) / segments));
            float2 point = linear * (centers[c] + radius * float2(cos(t), sin(t))) + shift;
            webWidgetClip(polygon, count, previous, point, orientation);
            previous = point;
        }
    }
    float twice = 0;
    for (int i = 0; i < count; i++) {
        float2 p = polygon[i];
        float2 q = polygon[(i + 1) % count];
        twice += p.x * q.y - q.x * p.y;
    }
    return abs(twice) / 2;
}

// The area of the target pixel centered at `position` inside the convex quadrilateral of
// `cornersA` and `cornersB`, clipped edge by edge.
static float webWidgetQuadArea(float2 position, float4 cornersA, float4 cornersB) {
    // Clipped relative to the pixel's corner, for precision.
    float2 a = position - 0.5;
    float2 corners[4] = { cornersA.xy - a, cornersA.zw - a, cornersB.xy - a, cornersB.zw - a };
    float2 polygon[8] = { float2(0), float2(1, 0), float2(1), float2(0, 1) };
    int count = 4;
    float2 e0 = corners[1] - corners[0];
    float2 e1 = corners[2] - corners[1];
    float orientation = sign(e0.x * e1.y - e0.y * e1.x);
    for (int k = 0; k < 4 && count > 0; k++) {
        float2 from = corners[k];
        float2 edge = corners[(k + 1) % 4] - from;
        float2 normal = float2(-edge.y, edge.x) * orientation;
        float2 clipped[8];
        int kept = 0;
        for (int i = 0; i < count; i++) {
            float2 p = polygon[i];
            float2 q = polygon[(i + 1) % count];
            float dp = dot(p - from, normal);
            float dq = dot(q - from, normal);
            if (dp >= 0 && kept < 8) {
                clipped[kept++] = p;
            }
            if ((dp >= 0) != (dq >= 0) && kept < 8) {
                clipped[kept++] = p + (q - p) * (dp / (dp - dq));
            }
        }
        count = kept;
        for (int i = 0; i < count; i++) {
            polygon[i] = clipped[i];
        }
    }
    float twice = 0;
    for (int i = 0; i < count; i++) {
        float2 p = polygon[i];
        float2 q = polygon[(i + 1) % count];
        twice += p.x * q.y - q.x * p.y;
    }
    return abs(twice) / 2;
}

// Core Graphics coverage, floor(area × 256), of the target pixel centered at `position` by a local
// rectangle (left, top, right, bottom) in target pixels under `linear` and `shift` (H65).
static float webWidgetLocalRectCoverage(float2 position, float4 rect, float2x2 linear, float2 shift) {
    if (rect.x >= rect.z || rect.y >= rect.w) {
        return 0;
    }
    float4 a = float4(linear * rect.xy + shift, linear * float2(rect.z, rect.y) + shift);
    float4 b = float4(linear * rect.zw + shift, linear * float2(rect.x, rect.w) + shift);
    return min(floor(webWidgetQuadArea(position, a, b) * 256), 255.0) / 255;
}

// The coverage Core Graphics gives the target pixel centered at `position` under an axis-aligned
// rectangle (left, top, right, bottom), in 1/255 steps (H57). It rounds the edges to 1/256 of a
// pixel, takes each axis's overlap as floor(overlap × 255), and multiplies the two as
// floor(x × y / 255). A sweep of 7225 overlaps against Core Graphics matched all of them.
static float webWidgetArea(float2 position, float4 rect) {
    float4 edges = rint(rect * 256) / 256;
    float2 overlap = saturate(min(position + 0.5, edges.zw) - max(position - 0.5, edges.xy));
    float2 axes = floor(overlap * 255);
    return floor(axes.x * axes.y / 255) / 255;
}

// Mirrors WebWidgetCornerMasks.Slots: atlas texels (x, y, width, height) of an item's fill and
// border ring masks, zero when absent, the fill's inset from the snapped box in inset.x, and 1 in
// inset.y for a box drawn as a layer clipped by its fill.
struct WebWidgetItemMasks {
    int4 fill;
    int4 ring;
    int4 inset;
    int4 clip;
    int4 clipBox;
};

// The mask texel along one axis for the target pixel p of a snapped box `extent` pixels long:
// the mask's own pixels at either end, and its middle pixel along the straight edge between.
static int webWidgetMaskIndex(int p, int extent, int size) {
    int middle = size / 2;
    if (p < middle) {
        return p;
    }
    if (p >= extent - (size - middle)) {
        return p - (extent - size);
    }
    return middle;
}

// Core Graphics coverage of a snapped rounded box at the target pixel centered at `position`,
// from its mask (x, y, width, height) in the atlas (H49).
static float webWidgetCornerMask(float2 position, float4 snapped, int4 mask, texture2d<float> masks) {
    int2 p = int2(floor(position - snapped.xy));
    int2 extent = int2(snapped.zw - snapped.xy);
    if (any(p < 0) || any(p >= extent)) {
        return 0;
    }
    int2 m = int2(webWidgetMaskIndex(p.x, extent.x, mask.z), webWidgetMaskIndex(p.y, extent.y, mask.w));
    return masks.read(uint2(mask.xy + m)).r;
}

// Signed distance from p to a rounded rectangle centered at the origin.
static float webWidgetRoundedRect(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

// Opacity and the clip's box, shared by every item kind. The clip is compared in canvas pixels.
static float webWidgetCoverage(constant WebWidgetItem& item, float2 canvas) {
    float coverage = item.opacity;
    if (item.hasClip != 0) {
        float2 low = float2(item.clip[0], item.clip[1]);
        float2 high = low + float2(item.clip[2], item.clip[3]);
        if (any(canvas < low) || any(canvas >= high)) {
            coverage = 0;
        }
    }
    return coverage;
}

// The coverage of a rounded clip's corners, 0 to 255; 255 inside or without one. A clip reads
// the mask Core Graphics fills its path with; one whose mask didn't fit is sampled on a 16 by
// 16 grid (H110). Core Graphics multiplies a fill's coverage by it, so the shaders composite
// through it as through a path's coverage, not as opacity (H111).
static float webWidgetRoundedClip(constant WebWidgetItem& item, float2 canvas, float2 position,
                                  constant WebWidgetItemMasks& masks, texture2d<float> clipAtlas) {
    if (item.hasClip == 0) {
        return 255;
    }
    if (masks.clip.z > 0) {
        return rint(webWidgetCornerMask(position, float4(masks.clipBox), masks.clip, clipAtlas) * 255);
    }
    float2 low = float2(item.clip[0], item.clip[1]);
    float2 high = low + float2(item.clip[2], item.clip[3]);
    float2 center = (low + high) * 0.5;
    bool right = canvas.x >= center.x, bottom = canvas.y >= center.y;
    float radius = item.clipRadii[bottom ? (right ? 2 : 3) : (right ? 1 : 0)];
    if (radius <= 0) {
        return 255;
    }
    float2 halfSize = (high - low) * 0.5;
    radius = min(radius, min(halfSize.x, halfSize.y));
    float2 p = canvas - center;
    float pixel = max(fwidth(canvas.x), 1e-4);
    float distance = webWidgetRoundedRect(p, halfSize, radius);
    if (distance >= pixel) {
        return 0;
    }
    if (distance <= -pixel) {
        return 255;
    }
    int inside = 0;
    for (int j = 0; j < 16; j++) {
        for (int i = 0; i < 16; i++) {
            float2 offset = (float2(i, j) + 0.5) / 16 - 0.5;
            inside += webWidgetRoundedRect(p + offset * pixel, halfSize, radius) < 0 ? 1 : 0;
        }
    }
    return rint(float(inside) / 256 * 255);
}

// Coverage a (0 to 255) through a clip's coverage c (0 to 255), divided by 255 as Core Graphics
// divides each term of a composite.
static float webWidgetClipped(float a, float c) {
    float n = a * c;
    return c >= 255 ? a : floor((n + floor(n / 256) + 1) / 256);
}

// n / 255 as Core Graphics approximates it for each term of a composite, times 256.
static float4 webWidgetDivide255(float4 n) {
    return n + floor(n / 256) + 1;
}

// Fills a premultiplied color with coverage a (0 to 255) over the premultiplied destination d, in
// 8-bit steps as Core Graphics fills a path (H51). An opaque color divides s a and d (255 - a) by
// 255 on their own as n + n / 256 + 1 in 1 / 256 steps and floors their sum. A translucent color
// rounds its premultiplied color, its effective coverage e and each term on its own. Sweeps of
// color components, color alpha, coverage and destinations against Core Graphics matched these
// in all but one of 191250 cases.
static float4 webWidgetCompositeFill(float4 d, float4 color, float a) {
    if (a <= 0 || color.a <= 0) {
        return d;
    }
    // Core Graphics rounds 8-bit color halves away from zero (0.7 is 179, not 178).
    float alpha = floor(color.a * 255 + 0.5);
    float4 source = float4(floor(saturate(color.rgb / color.a) * 255 + 0.5), 255);
    if (alpha >= 255) {
        return floor((webWidgetDivide255(source * a) + webWidgetDivide255(d * (255 - a))) / 256);
    }
    float4 premultiplied = rint(source * alpha / 255);
    float e = rint(a * alpha / 255);
    float4 result = rint(premultiplied * a / 255) + rint(d * (255 - e) / 255);
    result.a = e + rint(d.a * (255 - e) / 255);
    return result;
}

// The area of a pixel on the positive side of a 45° diagonal, from s, the difference of the
// pixel center's offsets across and along it, which runs from -1 to 1 over the pixel (H154).
static float webWidgetDiagonalArea(float s) {
    if (s >= 1) {
        return 1;
    }
    if (s <= -1) {
        return 0;
    }
    return s >= 0 ? 1 - (1 - s) * (1 - s) / 2 : (1 + s) * (1 + s) / 2;
}

// A side's coverage of a pixel by a corner's diagonal: its area, or, where the clip isn't
// antialiased, all or nothing by the pixel's center (H161).
static float webWidgetDiagonal(float s, bool aliased) {
    return aliased ? (s >= 0 ? 1.0 : 0.0) : webWidgetDiagonalArea(s);
}

// Composites a premultiplied layer (0 to 255) through coverage a over the premultiplied
// destination d, in 8-bit steps as Core Graphics ends a transparency layer under a clip (H53).
static float4 webWidgetCompositeLayer(float4 d, float4 layer, float a) {
    if (a <= 0) {
        return d;
    }
    float e = rint(a * layer.a / 255);
    float4 result = rint(layer * a / 255) + rint(d * (255 - e) / 255);
    result.a = e + rint(d.a * (255 - e) / 255);
    return result;
}

fragment WebWidgetTarget webWidgetBoxFragment(
    WebWidgetVertexOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 groupLayer [[color(3)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> maskAtlas [[texture(0)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float4 destination = webWidgetLayered ? groupLayer : canvas;
    constant WebWidgetItem& item = items[input.item];
    float2 halfSize = float2(item.w, item.h) * 0.5;
    float2 p = input.local - float2(item.x, item.y) - halfSize;
    float radius = clamp(item.radius, 0.0, min(halfSize.x, halfSize.y));
    float outer = webWidgetRoundedRect(p, halfSize, radius);
    float aa = max(fwidth(outer), 1e-4);
    float outerCoverage = saturate(0.5 - outer / aa);
    float innerCoverage = outerCoverage;
    float borderWidth = max(item.borderWidth, 0.0);
    if (borderWidth > 0) {
        float2 innerHalf = halfSize - borderWidth;
        if (all(innerHalf > 0)) {
            float inner = webWidgetRoundedRect(p, innerHalf, max(radius - borderWidth, 0.0));
            innerCoverage = min(saturate(0.5 - inner / aa), outerCoverage);
        } else {
            innerCoverage = 0;
        }
    }
    // A square-cornered box without a transform has hard edges on whole pixels, as in WebKit
    // (H48).
    if (radius == 0 && input.snapped.x <= input.snapped.z) {
        outerCoverage = item.skipsInk >= 2 ? webWidgetArea(input.position.xy, input.snapped)
            : webWidgetInside(input.position.xy, input.snapped);
        innerCoverage = borderWidth > 0
            ? webWidgetInside(input.position.xy, input.snappedInner) * outerCoverage
            : outerCoverage;
    }
    // One under a transform without rotation or skew is covered as Core Graphics covers an
    // axis-aligned rectangle, which the distance field misjudges at the corners (H57).
    bool aligned = radius == 0 && input.aligned.x <= input.aligned.z;
    if (aligned && borderWidth == 0) {
        outerCoverage = webWidgetArea(input.position.xy, input.aligned);
        innerCoverage = outerCoverage;
    } else if (aligned) {
        outerCoverage = webWidgetArea(input.position.xy, input.aligned);
        innerCoverage = all(input.alignedInner.xy < input.alignedInner.zw)
            ? webWidgetArea(input.position.xy, input.alignedInner)
            : 0;
    }
    // A borderless square-cornered one under a rotation or skew covers about its exact area, as
    // Core Graphics covers a polygon: floor(area × 256), within a level (H61).
    float2x2 linear = float2x2(float2(item.m[0], item.m[1]), float2(item.m[2], item.m[3]));
    bool rotated = radius == 0 && borderWidth == 0 && input.rotated != 0;
    if (rotated) {
        float area = webWidgetQuadArea(input.position.xy, input.cornersA, input.cornersB);
        outerCoverage = min(floor(area * 256), 255.0) / 255;
        innerCoverage = outerCoverage;
    }
    // A borderless rounded one there too, its arcs flattened (H62).
    bool rotatedRounded = radius > 0 && borderWidth == 0 && input.rotated != 0;
    if (rotatedRounded) {
        // Only pixels near the edge, by the distance field, are clipped.
        float area = outer / aa < -1.5 ? 1 : 0;
        if (abs(outer / aa) <= 1.5) {
            area = webWidgetRoundedQuadArea(input.position.xy, input.localBox, input.shiftRadius.zw,
                                            linear, input.shiftRadius.xy);
        }
        outerCoverage = min(floor(area * 256), 255.0) / 255;
        innerCoverage = outerCoverage;
        rotated = true;
    }
    // A bordered square-cornered one there covers its outer and inner boxes the same way (H65).
    bool rotatedBorder = radius == 0 && borderWidth > 0 && input.rotated != 0;
    float4 localInner = input.localBox + float4(1, 1, -1, -1) * borderWidth * input.rotated;
    if (rotatedBorder) {
        outerCoverage = webWidgetLocalRectCoverage(input.position.xy, input.localBox, linear,
                                                   input.shiftRadius.xy);
        innerCoverage = webWidgetLocalRectCoverage(input.position.xy, localInner, linear,
                                                   input.shiftRadius.xy);
        rotated = true;
    }
    // A bordered rounded one there covers its background, its ring and, translucent, the box its
    // layer is clipped to by their areas, its arcs flattened (H66). Under an opaque border, the
    // background is shrunk by a target pixel, as without a rotation (H50).
    bool rotatedRoundedBorder = radius > 0 && borderWidth > 0 && input.rotated != 0;
    bool translucentBorder = colors[input.item].border.a < 1;
    float ringCoverage = -1;
    float layerBackground = 0;
    if (rotatedRoundedBorder) {
        float width = borderWidth * input.rotated;
        float4 box = input.localBox;
        float2 radii = input.shiftRadius.zw;
        float2 shift = input.shiftRadius.xy;
        float2 innerHalf = halfSize - borderWidth;
        float4 innerBox = box + float4(1, 1, -1, -1) * width;
        float o = outer / aa;
        float i = all(innerHalf > 0)
            ? webWidgetRoundedRect(p, innerHalf, max(radius - borderWidth, 0.0)) / aa
            : 2;
        // Only pixels near an edge, by the distance field, are clipped.
        float outerArea = o < -1.5 ? 1 : (o > 1.5 ? 0
            : webWidgetRoundedQuadArea(input.position.xy, box, radii, linear, shift));
        float innerArea = i < -1.5 ? 1 : (i > 1.5 ? 0
            : webWidgetRoundedQuadArea(input.position.xy, innerBox, max(radii - width, 0.0),
                                       linear, shift));
        ringCoverage = min(floor(max(outerArea - innerArea, 0.0) * 256), 255.0) / 255;
        if (translucentBorder) {
            outerCoverage = min(floor(outerArea * 256), 255.0) / 255;
            layerBackground = webWidgetLocalRectCoverage(input.position.xy, box, linear, shift);
        } else {
            float shrunk = o < -2.5 ? 1 : (o > 0.5 ? 0
                : webWidgetRoundedQuadArea(input.position.xy, box + float4(1, 1, -1, -1), radii,
                                           linear, shift));
            outerCoverage = min(floor(shrunk * 256), 255.0) / 255;
        }
        rotated = true;
    }
    float ring = ringCoverage >= 0 ? ringCoverage : max(outerCoverage - innerCoverage, 0.0);
    // A rounded box without a transform has the coverage Core Graphics fills its snapped path
    // and border ring with, its background shrunk under an opaque border, as in WebKit (H49,
    // H50).
    WebWidgetItemMasks mask = masks[input.item];
    bool masked = mask.fill.z > 0
        && (input.snapped.x <= input.snapped.z || input.aligned.x <= input.aligned.z);
    if (masked) {
        float4 inset = float4(float2(mask.inset.x), float2(-mask.inset.x));
        // Under a translation or scale, the mask holds the box's offsets within its edge pixels
        // (H58).
        bool snapped = input.snapped.x <= input.snapped.z;
        float4 box = snapped ? input.snapped : float4(floor(input.aligned.xy), ceil(input.aligned.zw));
        outerCoverage = webWidgetCornerMask(input.position.xy, snapped ? box + inset : box, mask.fill, maskAtlas);
        ring = mask.ring.z > 0
            ? webWidgetCornerMask(input.position.xy, box, mask.ring, maskAtlas)
            : 0;
    }
    WebWidgetItemColors color = colors[input.item];
    if (item.blend == 1 && color.fill.a >= 1) {
        // A multiplied opaque fill: over a translucent backdrop, the fill where it is clear and
        // the product where it isn't, each component rounded to 8 bits as Core Graphics blends
        // (H150).
        float3 under = rint(destination.rgb * 255);
        float3 fill = rint(color.fill.rgb * 255);
        color.fill.rgb = rint(fill * (255 - rint(destination.a * 255)) / 255 + fill * under / 255) / 255;
    } else if (item.blend == 2 && color.fill.a >= 1) {
        // A screened opaque fill: the fill plus what lies under it, premultiplied, less their
        // product, in 8-bit steps (H177).
        float3 under = rint(destination.rgb * 255);
        float3 fill = rint(color.fill.rgb * 255);
        color.fill.rgb = rint(fill + under - fill * under / 255) / 255;
    }
    float coverage = webWidgetCoverage(item, input.canvas);
    float clip = coverage > 0 ? webWidgetRoundedClip(item, input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    if (coverage <= 0 || clip <= 0) {
        return webWidgetTarget(destination);
    }
    // A box drawn from masks or, without a border, by its area, or under opacity, is composited
    // in Core Graphics' 8-bit steps (H51, H57). Under opacity, WebKit paints it into a transparent layer and composites the layer at
    // the opacity (H54). So is a translucent square-cornered box without a transform, whose
    // 8-bit alpha Core Graphics rounds half away from zero (H88).
    bool translucentSquare = radius == 0 && input.snapped.x <= input.snapped.z
        && (color.fill.a < 1 || color.border.a < 1);
    // A mitered border without a transform is painted as four sides, each antialiased along its
    // corners' diagonals, which bisect the pixels whose centers lie on them; two sides cover
    // each of those pixels by half (H120). WebKit paints the top and bottom sides before the
    // left and right ones, each in its own color, so a pixel off a diagonal takes its side's
    // color and one on it the horizontal side's, then the vertical side's (H140).
    bool seam = false;
    float4 borderColor = color.border;
    // A rounded one is painted as each side's ring through its polygon, whose edges are its
    // corners' diagonals, antialiased where its neighbors differ in color: a pixel's coverage of
    // a side is the ring's times the pixel's area on the side's side of each diagonal (H154).
    bool roundedSides = item.mitered != 0 && radius > 0 && input.snapped.x <= input.snapped.z
        && ring > 0;
    float sideCoverage[4] = {0, 0, 0, 0};
    if (roundedSides) {
        float2 q = input.position.xy;
        float4 o = input.snapped;
        float topLeft = (q.x - o.x) - (q.y - o.y);
        float topRight = (o.z - q.x) - (q.y - o.y);
        float bottomLeft = (q.x - o.x) - (o.w - q.y);
        float bottomRight = (o.z - q.x) - (o.w - q.y);
        // Where two neighbors share a color, WebKit clips without antialiasing: each side takes
        // the pixels whose centers lie on its side of the diagonal, or on it (H161).
        bool4 matches = bool4(all(color.border == color.left), all(color.border == color.right),
                              all(color.bottom == color.left), all(color.bottom == color.right));
        sideCoverage[0] = webWidgetDiagonal(topLeft, matches.x) * webWidgetDiagonal(topRight, matches.y);
        sideCoverage[1] = webWidgetDiagonal(bottomLeft, matches.z) * webWidgetDiagonal(bottomRight, matches.w);
        sideCoverage[2] = webWidgetDiagonal(-topLeft, matches.x) * webWidgetDiagonal(-bottomLeft, matches.z);
        sideCoverage[3] = webWidgetDiagonal(-topRight, matches.y) * webWidgetDiagonal(-bottomRight, matches.w);
        // Each polygon ends where its diagonals meet the line through the inner corners'
        // tangent points, half the inner radius inside the inner edge.
        float4 i = input.snappedInner;
        float inner = max(radius - borderWidth, 0.0) * (o.z - o.x) / item.w / 2;
        float4 bounds = float4(i.x + inner, i.y + inner, i.z - inner, i.w - inner);
        sideCoverage[0] *= q.y < bounds.y ? 1 : 0;
        sideCoverage[1] *= q.y > bounds.w ? 1 : 0;
        sideCoverage[2] *= q.x < bounds.x ? 1 : 0;
        sideCoverage[3] *= q.x > bounds.z ? 1 : 0;
    }
    float4 seamColors[2] = {color.border, color.border};
    if (item.mitered != 0 && radius == 0 && input.snapped.x <= input.snapped.z && ring > 0) {
        float2 q = input.position.xy;
        float4 o = input.snapped;
        float4 i = input.snappedInner;
        float2 near = q - o.xy;
        float2 far = o.zw - q;
        bool left = q.x < i.x, right = q.x > i.z, top = q.y < i.y, bottom = q.y > i.w;
        seam = (left && top && near.x == near.y) || (right && top && far.x == near.y)
            || (right && bottom && far.x == far.y) || (left && bottom && near.x == far.y);
        // The side a pixel lies in: in a corner, by its diagonal.
        float across = left ? near.x : far.x;
        float down = top ? near.y : far.y;
        bool horizontal = (top || bottom) && (!(left || right) || down < across);
        float4 vertical = left ? color.left : color.right;
        float4 level = top ? color.border : color.bottom;
        borderColor = horizontal ? level : ((left || right) ? vertical : level);
        seamColors[0] = level;
        seamColors[1] = vertical;
        // Adjacent sides of one color join without a seam, as WebKit joins them, unless all four
        // are one color: a double border's rings, whose sides WebKit paints apart (H120, H147).
        bool oneColor = all(color.border == color.right) && all(color.border == color.bottom)
            && all(color.border == color.left);
        if (seam && all(level == vertical) && !oneColor && item.seamed == 0) {
            seam = false;
            borderColor = level;
        }
    }
    if (masked || aligned || rotated || coverage < 1 || translucentSquare || clip < 255 || seam
        || roundedSides || item.skipsInk >= 2) {
        float4 d = rint(destination * 255);
        float4 target = coverage < 1 ? float4(0) : d;
        if ((masked && mask.inset.y != 0) || (rotatedRoundedBorder && translucentBorder)) {
            // A translucent border: the background, unclipped, and the border ring are painted
            // into a layer, which is composited through the box's path, as WebKit paints it (H53).
            // Between pixels, the background rectangle covers its edge pixels as Core Graphics
            // covers it (H59).
            float background = rotatedRoundedBorder ? layerBackground
                : input.snapped.x <= input.snapped.z
                ? (outerCoverage > 0 ? 1 : 0)
                : webWidgetArea(input.position.xy, input.aligned);
            float4 layer = webWidgetCompositeFill(float4(0), color.fill, rint(background * 255));
            layer = webWidgetCompositeFill(layer, color.border, rint(ring * 255));
            target = webWidgetCompositeLayer(target, layer, webWidgetClipped(rint(outerCoverage * 255), clip));
        } else {
            // The background extends under the border, which is painted over it.
            target = webWidgetCompositeFill(target, color.fill, webWidgetClipped(rint(outerCoverage * 255), clip));
            if ((aligned || rotatedBorder) && !masked && borderWidth > 0 && color.border.a >= 1) {
                // WebKit paints an opaque square border under a transform as four side
                // rectangles, each by its area, so the corners are painted twice (H63, H65). A
                // translucent one is painted once, as their union (H64).
                float4 o = rotatedBorder ? input.localBox : input.aligned;
                float4 i = rotatedBorder ? localInner : input.alignedInner;
                i = all(i.xy < i.zw) ? i : float4(o.zw, o.xy);
                float4 sides[4] = {
                    float4(o.x, o.y, o.z, i.y), float4(o.x, i.w, o.z, o.w),
                    float4(o.x, o.y, i.x, o.w), float4(i.z, o.y, o.z, o.w),
                };
                for (int side = 0; side < 4; side++) {
                    float area = rotatedBorder
                        ? webWidgetLocalRectCoverage(input.position.xy, sides[side], linear,
                                                     input.shiftRadius.xy)
                        : webWidgetArea(input.position.xy, sides[side]);
                    target = webWidgetCompositeFill(target, color.border, webWidgetClipped(rint(area * 255), clip));
                }
            } else if (roundedSides) {
                float4 sideColors[4] = {color.border, color.bottom, color.left, color.right};
                float ring8 = rint(ring * 255);
                for (int side = 0; side < 4; side++) {
                    float a = rint(ring8 * rint(sideCoverage[side] * 255) / 255);
                    target = webWidgetCompositeFill(target, sideColors[side], webWidgetClipped(a, clip));
                }
            } else if (seam) {
                for (int side = 0; side < 2; side++) {
                    target = webWidgetCompositeFill(target, seamColors[side], webWidgetClipped(128, clip));
                }
            } else {
                target = webWidgetCompositeFill(target, borderColor, webWidgetClipped(rint(ring * 255), clip));
            }
        }
        if (coverage < 1) {
            // Core Graphics rounds an 8-bit alpha half away from zero.
            target = webWidgetCompositeLayer(d, target, floor(coverage * 255 + 0.5));
        }
        return webWidgetTarget(target / 255);
    }
    // The background extends under the border, which is painted over it.
    float4 result = color.fill * outerCoverage;
    result = borderColor * ring + result * (1 - borderColor.a * ring);
    // Blending is the shader's: source over.
    return webWidgetTarget(result + destination * (1 - result.a));
}

fragment WebWidgetTarget webWidgetTextureFragment(
    WebWidgetVertexOutput input [[stage_in]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetQuad& quad [[buffer(2)]],
    texture2d<float> texture [[texture(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    constexpr sampler linearClamp(filter::linear, address::clamp_to_zero);
    float2 uv = (input.local - quad.rect.xy) / quad.rect.zw;
    float4 color = texture.sample(linearClamp, uv);
    float coverage = webWidgetCoverage(items[input.item], input.canvas);
    float clip = coverage > 0 ? webWidgetRoundedClip(items[input.item], input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    return webWidgetTarget(color * coverage * clip / 255);
}

// Fills an item's color through a mask texture of its coverage over the canvas pixel under it,
// as Core Graphics fills an inset shadow's color through its blurred layer (H152).
fragment WebWidgetTarget webWidgetMaskFragment(
    WebWidgetVertexOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 groupLayer [[color(3)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    constant WebWidgetQuad& quad [[buffer(2)]],
    texture2d<float> texture [[texture(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float4 destination = rint((webWidgetLayered ? groupLayer : canvas) * 255);
    constexpr sampler linearClamp(filter::linear, address::clamp_to_zero);
    float2 uv = (input.local - quad.rect.xy) / quad.rect.zw;
    float a = rint(texture.sample(linearClamp, uv).a * 255);
    float coverage = webWidgetCoverage(items[input.item], input.canvas);
    float clip = coverage > 0 ? webWidgetRoundedClip(items[input.item], input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    // Coverage and clip together run from 0 to 255.
    if (coverage * clip < 255) {
        a = rint(a * coverage * clip / 255);
    }
    return webWidgetTarget(webWidgetCompositeFill(destination, colors[input.item].fill, a) / 255);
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
fragment WebWidgetTarget webWidgetTextFragment(
    WebWidgetVertexOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 groupLayer [[color(3)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    constant WebWidgetQuad& quad [[buffer(2)]],
    texture2d_array<float> coverage [[texture(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float4 destination = webWidgetLayered ? groupLayer : canvas;
    constexpr sampler linearClamp(filter::linear, address::clamp_to_zero);
    float2 uv = (input.local - quad.rect.xy) / quad.rect.zw;
    float opacity = webWidgetCoverage(items[input.item], input.canvas);
    float clip = opacity > 0 ? webWidgetRoundedClip(items[input.item], input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    if (opacity <= 0 || clip <= 0) {
        return webWidgetTarget(destination);
    }
    float4 color = colors[input.item].fill;
    // Core Graphics rounds 8-bit color halves away from zero (0.7 is 179, not 178).
    float alpha = floor(color.a * 255 + 0.5);
    float4 source = float4(color.a > 0 ? floor(saturate(color.rgb / color.a) * 255 + 0.5) : float3(0), 255);
    float4 d = rint(destination * 255);
    // Under opacity, WebKit draws text into a transparent layer composited at the opacity (H54).
    float4 target = opacity < 1 ? float4(0) : d;
    // At most WebWidgetTextRasterizer.Layers.maximumSlices.
    uint slices = min(coverage.get_array_size(), 8u);
    for (uint slice = 0; slice < slices; slice++) {
        float a = coverage.sample(linearClamp, uv, slice).r * 255;
        // A texel sampled at its center comes back within rounding of a whole step.
        a = abs(a - rint(a)) < 0.01 ? rint(a) : a;
        target = webWidgetCompositeText(target, source, alpha, webWidgetClipped(a, clip));
    }
    if (opacity < 1) {
        target = webWidgetCompositeLayer(d, target, floor(opacity * 255 + 0.5));
    }
    return webWidgetTarget(target / 255);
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
fragment WebWidgetTarget webWidgetGlyphFragment(
    WebWidgetGlyphOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 groupLayer [[color(3)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemColors* colors [[buffer(1)]],
    texture2d<float> atlas [[texture(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float4 destination = webWidgetLayered ? groupLayer : canvas;
    float2 position = (input.local - input.rect.xy) / input.rect.zw * input.texels.zw;
    uint2 texel = uint2(input.texels.xy + clamp(floor(position), float2(0), input.texels.zw - 1));
    float scale = 255 * webWidgetCoverage(items[input.item], input.canvas);
    float4 color = colors[input.item].fill;
    float alpha = floor(color.a * 255 + 0.5);
    float4 source = float4(color.a > 0 ? floor(saturate(color.rgb / color.a) * 255 + 0.5) : float3(0), 255);
    float4 d = rint(destination * 255);
    float a = atlas.read(texel).r * scale;
    a = abs(a - rint(a)) < 0.01 ? rint(a) : a;
    if (scale > 0) {
        a = webWidgetClipped(a, webWidgetRoundedClip(items[input.item], input.canvas, input.position.xy, masks[input.item], clipAtlas));
    }
    return webWidgetTarget(webWidgetCompositeText(d, source, alpha, a) / 255);
}

// A color glyph raster of a line drawn from the color atlas: premultiplied color, blended over
// the canvas as a line's color layer is.
fragment WebWidgetTarget webWidgetColorGlyphFragment(
    WebWidgetGlyphOutput input [[stage_in]],
    constant WebWidgetItem* items [[buffer(0)]],
    texture2d<float> atlas [[texture(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float2 position = (input.local - input.rect.xy) / input.rect.zw * input.texels.zw;
    uint2 texel = uint2(input.texels.xy + clamp(floor(position), float2(0), input.texels.zw - 1));
    float coverage = webWidgetCoverage(items[input.item], input.canvas);
    float clip = coverage > 0 ? webWidgetRoundedClip(items[input.item], input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    return webWidgetTarget(atlas.read(texel) * coverage * clip / 255);
}

// An image stretched over the item's box, masked by its rounded corners.
fragment WebWidgetTarget webWidgetImageFragment(
    WebWidgetVertexOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 groupLayer [[color(3)]],
    constant WebWidgetItem* items [[buffer(0)]],
    constant WebWidgetItemMasks* masks [[buffer(3)]],
    texture2d<float> texture [[texture(0)]],
    texture2d<float> maskAtlas [[texture(1)]],
    texture2d<float> clipAtlas [[texture(7)]]
) {
    float4 destination = webWidgetLayered ? groupLayer : canvas;
    constexpr sampler linearClamp(filter::linear, address::clamp_to_edge);
    constant WebWidgetItem& item = items[input.item];
    float2 halfSize = float2(item.w, item.h) * 0.5;
    float2 p = input.local - float2(item.x, item.y) - halfSize;
    float radius = clamp(item.radius, 0.0, min(halfSize.x, halfSize.y));
    float distance = webWidgetRoundedRect(p, halfSize, radius);
    float mask = saturate(0.5 - distance / max(fwidth(distance), 1e-4));
    if (radius == 0 && input.snapped.x <= input.snapped.z) {
        mask = webWidgetInside(input.position.xy, input.snapped);
    }
    // A rounded image without a transform is clipped as Core Graphics fills its snapped path (H50).
    int4 corners = masks[input.item].fill;
    if (corners.z > 0 && input.snapped.x <= input.snapped.z) {
        mask = webWidgetCornerMask(input.position.xy, input.snapped, corners, maskAtlas);
    }
    // Under a translation or scale, a square image covers its pixels as Core Graphics covers a
    // rectangle, and a rounded one reads a mask filled at its offset and scale, as boxes do
    // (H57, H58, H60).
    bool aligned = input.aligned.x <= input.aligned.z;
    if (aligned && (corners.z > 0 || radius == 0)) {
        // The image's own edges, then the clip of its rounded path.
        mask = webWidgetArea(input.position.xy, input.aligned);
        if (corners.z > 0) {
            float clip = webWidgetCornerMask(input.position.xy, float4(floor(input.aligned.xy), ceil(input.aligned.zw)), corners, maskAtlas);
            mask = rint(mask * 255 * rint(clip * 255) / 255) / 255;
        }
    }
    // Under a rotation or skew, by linear ramps at its edges, not their area, times the flattened
    // area of its rounded clip near its edge (H67).
    bool rotated = input.rotated != 0;
    if (rotated) {
        float2x2 linear = float2x2(float2(item.m[0], item.m[1]), float2(item.m[2], item.m[3]));
        float2 shift = input.shiftRadius.xy;
        // The image's edges are linear ramps a target pixel wide, multiplied at the corners.
        float2 inside = halfSize - abs(p);
        float2 ramps = saturate(0.5 + inside / max(fwidth(p), 1e-4));
        mask = ramps.x * ramps.y;
        if (radius > 0) {
            float d = distance / max(fwidth(distance), 1e-4);
            float area = d < -1.5 ? 1 : (d > 1.5 ? 0
                : webWidgetRoundedQuadArea(input.position.xy, input.localBox, input.shiftRadius.zw,
                                           linear, shift));
            float clip = min(floor(area * 256), 255.0);
            mask = rint(mask * 255 * clip / 255) / 255;
        }
    }
    float2 uv = (input.local - float2(item.x, item.y)) / float2(item.w, item.h);
    float4 color = texture.sample(linearClamp, uv);
    float coverage = webWidgetCoverage(item, input.canvas);
    float clip = coverage > 0 ? webWidgetRoundedClip(item, input.canvas, input.position.xy, masks[input.item], clipAtlas) : 0;
    if (coverage <= 0 || clip <= 0) {
        return webWidgetTarget(destination);
    }
    // A rounded clip's coverage multiplies the image's own (H111).
    float clipped = webWidgetClipped(rint(mask * 255), clip);
    // Under opacity, WebKit draws the image into a transparent layer, clipped by its path, and
    // composites the layer at the opacity in Core Graphics' 8-bit steps (H54, H55).
    if (coverage < 1) {
        float4 layer = webWidgetCompositeFill(float4(0), color, clipped);
        float4 d = rint(destination * 255);
        return webWidgetTarget(webWidgetCompositeLayer(d, layer, floor(coverage * 255 + 0.5)) / 255);
    }
    if ((aligned && (corners.z > 0 || radius == 0)) || rotated || clip < 255) {
        // Core Graphics composites a drawn image as a layer, rounding each term (H60).
        return webWidgetTarget(webWidgetCompositeLayer(rint(destination * 255), rint(color * 255), clipped) / 255);
    }
    // Blending is the shader's: source over.
    float4 result = color * mask;
    return webWidgetTarget(result + destination * (1 - result.a));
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

// Composites the group layer under it over the canvas at the group's opacity, as WebKit
// composites a transparency layer in Core Graphics' 8-bit steps, and clears the layer (H109).
fragment WebWidgetTarget webWidgetGroupFragment(
    WebWidgetFullScreenOutput input [[stage_in]],
    float4 canvas [[color(0)]],
    float4 layer [[color(3)]],
    constant float& opacity [[buffer(4)]]
) {
    WebWidgetTarget target;
    target.canvas = layer.a > 0
        ? webWidgetCompositeLayer(rint(canvas * 255), rint(layer * 255), floor(opacity * 255 + 0.5)) / 255
        : canvas;
    target.layer = float4(0);
    return target;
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
