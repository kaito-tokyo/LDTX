// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Display list wire format sent from a web widget frame to the host, and the flat structures it
// decodes into. The structures contain no pointers, so arrays of them can be copied into GPU
// buffers, and this header can be shared with Metal shaders.
//
// The wire format is little-endian:
//
//   header   u32 magic, u32 version, u32 itemCount, u32 glyphCount, u32 frameCount,
//            u32 canvasColor (string index)
//   frames   frameCount × { f32 m[6], f32 x, y, w, h, opacity, u8 visible }
//   items    itemCount × { u8 kind, f32 m[6], f32 x, y, w, h, opacity, u8 flags,
//            [f32 clip x, y, w, h, [f32 radii top left, top right, bottom right, bottom left]],
//            [f32 corner radii top left, top right, bottom right, bottom left],
//            kind-specific fields }
//            flags: bit 0 clip (the clip follows), bit 1 rounded clip (radii follow the clip; only
//            with bit 0), bit 2 corner radii (the item's own corners differ; `radius` is the
//            largest), bit 3 mitered (a box's border is painted as four sides meeting on their
//            corners' diagonals, as WebKit paints a double border), bit 4 layered (a box's
//            translucent border is painted in a layer clipped to its path, as WebKit paints it
//            over a background sent apart), bit 5 tiled (a gradient is painted through a pattern
//            of its box as a tile, as WebKit paints one under a border) or, for a box, skips ink
//            (an underline cut where the next text item's glyphs cross it), bit 6 radial (a
//            gradient's line is its center and horizontal and vertical radii) or, for a box,
//            blends (its opaque fill blends with what lies under it in a mode that follows), or, for a
//            shadow, inner (an inset shadow inside the item's box, its padding box), bit 7
//            conic (a gradient's line is its center, its starting angle in radians and 0) or,
//            for a box, seamed (its mitered border's sides are painted apart, every corner
//            antialiased along its diagonal); bits 6 and 7 are never both set
//     box    u32 fill, f32 radius, f32 radiusY, f32 borderWidth, u32 border,
//            [u32 right, bottom, left], [u8 blend]
//            `radiusY` is every corner's vertical radius when it differs from `radius`, the
//            horizontal one, and 0 for circular corners (H206)
//            with flag bit 3 (mitered), the right, bottom and left sides' border colors follow;
//            `border` is the top side's; with flag bit 6 (blends), its blend mode follows: 1
//            multiply, 2 screen
//     image  u32 source, f32 radius, [f32 tile x, y, w, h]: with flag bit 5 (tiled), the image
//            fills the item's box in tiles, the first at the rect that follows, as WebKit fills a
//            background image through a pattern (H200)
//     text   u32 fontFamily, f32 fontSize, u16 fontWeight, u8 style, u8 marks, f32 letterSpacing,
//            f32 wordSpacing, [f32 blur], [f32 stroke], u32 fill, u32 source, u32 glyphCount,
//            glyphCount × { f32 x, u8 length }
//            style: bit 0 italic, bit 1 typeset (glyph x are not WebKit's positions; LDTX lays
//            the line out itself), bit 2 blurred (the line is a text shadow blurred by `blur`
//            CSS pixels, which follows, drawn without its glyphs), bit 3 tabular (digits take
//            the font's tabular figures, as WebKit draws a list marker), bit 4 stroked (the line's
//            glyphs are stroked `stroke` CSS pixels wide, which follows, in its color, as WebKit
//            draws a text stroke), bit 5 unsmoothed (drawn without font smoothing, as WebKit
//            fills stroked text), bit 6 upright (one upright cluster of vertical text, drawn
//            from the item's center by the glyph's vertical translation), bit 7 small caps
//            (lowercase letters take the font's small capitals)
//            marks: 0, or 1 for an emphasis mark (the source's first glyph is the mark, the rest
//            the cluster it is centered over)
//     gradient u32 stops, f32 line x0, y0, x1, y1: a linear gradient over the item's box, along
//            the line from (x0, y0) to (x1, y1) in the frame's untransformed CSS pixels; stops is
//            "color location" pairs joined by ";", locations from 0 to 1 along the line; with
//            flag bit 6, a radial gradient centered at (x0, y0) with radii x1 and y1, its
//            locations along the horizontal radius; with flag bit 7, a conic gradient centered at
//            (x0, y0) starting from angle x1, its locations fractions of a turn; then u8
//            composite: 0 source over, 1 source in, into the layer of the group it is drawn in,
//            as WebKit composites a background clipped to text into its text (H196), 2
//            destination in, its alpha multiplying that layer, as WebKit applies a mask (H199)
//     shadow u32 color, u32 background, f32 blur, dx, dy, spread, f32 radiusY: an outer box
//            shadow, its corners elliptical with the vertical radius `radiusY` when it is nonzero,
//            every corner's horizontal radius the same (H212); the shadow is that of the
//            item's box, a border box whose background color is `background` and whose
//            circular corner radii are the item's corner radii, if sent, blurred by `blur` CSS
//            pixels as WebKit blurs it, moved by (dx, dy) and grown by `spread`, its rounded
//            corners with it; none of it is painted inside the box
//     blur   u32 fill, f32 deviation: the item's box filled with `fill` under a blur filter of
//            `deviation` CSS pixels, as WebKit blurs it: a Gaussian of that deviation in target
//            pixels, cut at twice it
//     wave   u32 fill, f32 step, f32 amplitude: a wavy underline as WebKit strokes it, the
//            item's box its line, `h` thick, stroked in `fill` along Bézier waves `step` CSS
//            pixels long whose control points lie `amplitude` CSS pixels above and below it,
//            clipped to the box grown by `amplitude` above and below
//     path   u32 fill, u32 points: a polygon filled with `fill` under the nonzero rule, as WebKit
//            fills a box clipped to a `polygon()` clip path, its vertices the string's
//            space-separated x and y in the frame's untransformed CSS pixels (H207)
//     dashed border  u32 color, u32 background, f32 radius, f32 borderWidth, u8 dotted: a
//            background, if any, filling the box and the dashed border over it, in a layer clipped
//            to the rounded box as WebKit paints a background under a border it doesn't hide
//            (H209), the border a dashed one of
//            `borderWidth` on every side of the item's box, its corners of `radius`, wider than
//            the border, as WebKit strokes a rounded dashed border's outer path in each side's
//            quad (H208); dotted (1) its dashes one width long instead of three, dashed (0)
//            otherwise (H209)
//     ring   u32 color, u32 background, f32 top, f32 right, f32 bottom, f32 left: a background,
//            if any, filling the box, and over it a solid border of those side widths, kept in
//            `shadow`, around the item's box with its corners' radii, in a layer clipped to the
//            rounded box as WebKit paints a background under a border that doesn't hide its edge;
//            the border painted as WebKit paints the sides of a rounded border of one color:
//            clipped out of the inner rounded box, whose radii are the outer ones less the
//            adjacent widths, each visible side filling its quad (H217)
//     group  u32 count: the next count items are drawn into a transparent layer composited at
//            the group's opacity; their opacity is relative to it. A nested group ends within the
//            group holding it.
//
// Strings (CSS colors, font families, image URLs and text lines) travel in a separate table and
// are referenced by index; LDTX_WEB_WIDGET_NO_STRING marks an absent string.
//
// A delta updates the last list of the same frame when only maps and opacity changed:
//
//   header   u32 magic, u32 version, u32 itemCount, u32 frameCount, u32 changedItemCount,
//            u32 changedFrameCount
//   items    changedItemCount × { u32 index, f32 m[6], f32 opacity }
//   frames   changedFrameCount × { u32 index, f32 m[6], f32 opacity }
//
// itemCount and frameCount are those of the list it applies to.
#ifndef LDTX_WEB_WIDGET_WIRE_H
#define LDTX_WEB_WIDGET_WIRE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define LDTX_WEB_WIDGET_WIRE_MAGIC 0x3157574Cu // the bytes "LWW1"
#define LDTX_WEB_WIDGET_WIRE_VERSION 15u
#define LDTX_WEB_WIDGET_WIRE_DELTA_MAGIC 0x3144574Cu // the bytes "LWD1"
#define LDTX_WEB_WIDGET_NO_STRING UINT32_MAX

typedef enum {
  LDTXWebWidgetItemKindBox = 0,
  LDTXWebWidgetItemKindImage = 1,
  LDTXWebWidgetItemKindText = 2,
  LDTXWebWidgetItemKindGroup = 3,
  LDTXWebWidgetItemKindGradient = 4,
  LDTXWebWidgetItemKindShadow = 5,
  LDTXWebWidgetItemKindBlur = 6,
  LDTXWebWidgetItemKindWave = 7,
  LDTXWebWidgetItemKindPath = 8,
  LDTXWebWidgetItemKindDashedBorder = 9,
  LDTXWebWidgetItemKindRing = 10,
} LDTXWebWidgetItemKind;

/// One drawable item. Geometry (x, y, w, h) is in the frame's untransformed CSS pixels; `m` is
/// the accumulated 2D affine transform (a, b, c, d, e, f) from those pixels to canvas pixels.
typedef struct {
  float m[6];
  float x, y, w, h;
  float opacity;
  float radius;
  /// Box: every corner's vertical radius in the frame's untransformed CSS pixels when the corners
  /// are elliptical, `radius` being the horizontal one; zero for circular corners (H206). Shadow:
  /// the same for its box, whose horizontal radius is each of `radii` (H212).
  float radiusY;
  float borderWidth;
  float fontSize;
  /// Text: CSS letter-spacing in the frame's untransformed CSS pixels.
  float letterSpacing;
  /// Text: CSS word-spacing in the frame's untransformed CSS pixels.
  float wordSpacing;
  /// Clip rectangle in canvas pixels (x, y, w, h), valid when `hasClip` is nonzero: an overflow
  /// clip sent with the item, or a child frame's box, intersected when frames are embedded.
  float clip[4];
  /// The clip's corner radii in canvas pixels (top left, top right, bottom right, bottom left);
  /// zero for a square clip.
  float clipRadii[4];
  /// Box: the radius of each corner in the frame's untransformed CSS pixels (top left, top
  /// right, bottom right, bottom left) when they differ; zero otherwise.
  float radii[4];
  /// Gradient: the gradient line's start and end in the frame's untransformed CSS pixels, or a
  /// radial one's center and horizontal and vertical radii. Tiled image: its first tile's rect,
  /// x, y, width and height (H200).
  float gradient[4];
  /// Shadow: its blur, x and y offsets and spread in the frame's untransformed CSS pixels.
  /// Text: a text shadow's blur in `shadow[0]`, zero for the text itself, and a stroked line's
  /// stroke width in `shadow[1]`, zero for a filled one.
  /// Blur: the filter's deviation in `shadow[0]`.
  /// Wave: its step in `shadow[0]` and its control points' distance in `shadow[1]`.
  float shadow[4];
  /// Box: background color. Text: text color. Shadow: its color. Blur: the box's color.
  uint32_t fill;
  /// Box: border color. Shadow: the box's background color.
  uint32_t border;
  /// Image: source URL. Text: the line's text. Gradient: its stops.
  uint32_t source;
  uint32_t fontFamily;
  uint32_t glyphStart;
  /// Text: the number of glyphs. Group: the number of items that follow in the group.
  uint32_t glyphCount;
  /// Box: when mitered, the right, bottom and left sides' border colors; `border` is the top
  /// side's.
  uint32_t sideColors[3];
  uint16_t fontWeight;
  uint8_t kind;
  uint8_t italic;
  uint8_t hasClip;
  /// Text: nonzero when the glyphs' x are not WebKit's positions, so LDTX lays the line out.
  uint8_t typeset;
  /// Box: nonzero when its border is painted as four sides meeting on their corners'
  /// diagonals, as WebKit paints a double border.
  uint8_t mitered;
  /// Box: nonzero when its translucent border is painted in a layer clipped to its path, as
  /// WebKit paints it over a background sent as another item.
  uint8_t layered;
  /// Gradient: nonzero when WebKit paints it through a pattern of its box as a tile, which
  /// along an axis is one CSS pixel deep, as under a border.
  uint8_t tiled;
  /// Gradient: nonzero when it is radial, its `gradient` its center and its horizontal and
  /// vertical radii.
  uint8_t radial;
  /// Gradient: nonzero when it is conic, its `gradient` its center and its starting angle in
  /// radians.
  uint8_t conic;
  /// Text: nonzero when its digits take the font's tabular figures.
  uint8_t tabular;
  /// Box: how its fill blends with what lies under it: 1 multiplying, 2 screening, 0 source over.
  /// Gradient: 3 when it is composited source in, into its group's layer (H196), 4 destination
  /// in, its alpha multiplying that layer (H199), 0 source over.
  uint8_t blend;
  /// Shadow: 1 when it is an inset shadow inside the item's box, 0 for an outer shadow.
  uint8_t inner;
  /// Text: nonzero when it is drawn without font smoothing, as WebKit fills stroked text.
  uint8_t unsmoothed;
  /// Box: nonzero when it is an underline that skips the next text item's ink (H156).
  uint8_t skipsInk;
  /// Box: nonzero when its mitered border's sides are painted apart, each antialiased along its
  /// corners' diagonals even where neighbors share a color, as WebKit paints each half of a
  /// groove or ridge border (H175).
  uint8_t seamed;
  /// Text: nonzero when it is one upright cluster of vertical text, drawn as WebKit draws one:
  /// from the item's horizontal center and top, moved by the glyph's vertical translation
  /// (H187).
  uint8_t upright;
  /// Text: nonzero when its lowercase letters take the font's small capitals, as WebKit draws
  /// `font-variant-caps: small-caps` (H189).
  uint8_t smallCaps;
  /// Text: nonzero when it is an emphasis mark: its one glyph is the mark, drawn in the item's
  /// font, and the rest of its source is the cluster it marks, the mark's glyph bounds centered
  /// over that cluster's glyph's in the font at twice the size, from the glyph's x, as WebKit
  /// centers emphasis marks (H195).
  uint8_t emphasis;
  /// Dashed border: nonzero when it is dotted, its dashes one width long (H209).
  uint8_t dotted;
} LDTXWebWidgetItem;

/// A glyph's left edge in the frame's untransformed CSS pixels, and how many UTF-16 code units
/// of its line's text it covers.
typedef struct {
  float x;
  uint8_t length;
  uint8_t reserved[3];
} LDTXWebWidgetGlyph;

/// Where a child frame (an iframe) sits in its parent: the parent's transform at the iframe,
/// and the iframe's content box in the parent's untransformed CSS pixels. Entries appear in
/// document order for every iframe element, including hidden ones, whose `visible` is zero.
typedef struct {
  float m[6];
  float x, y, w, h;
  float opacity;
  uint8_t visible;
  uint8_t reserved[3];
} LDTXWebWidgetFrameEmbedding;

typedef struct {
  uint32_t itemCount;
  uint32_t glyphCount;
  uint32_t frameCount;
  uint32_t canvasColor;
} LDTXWebWidgetWireHeader;

/// Reads and validates the header. Returns 0 on success and -1 if the data is too short, the
/// magic or version does not match, or the counts cannot fit in the data.
int ldtx_web_widget_wire_read_header(const uint8_t *data, size_t length, LDTXWebWidgetWireHeader *header);

/// Decodes the whole payload into caller-provided arrays sized from the header. String indices
/// are checked against `stringCount`. Glyph lengths are not checked against the line text,
/// which the caller holds.
/// Returns 0 on success and -1 on malformed input or arrays that are too small.
int ldtx_web_widget_wire_decode(const uint8_t *data, size_t length, uint32_t stringCount, LDTXWebWidgetItem *items,
                                size_t itemCapacity, LDTXWebWidgetGlyph *glyphs, size_t glyphCapacity,
                                LDTXWebWidgetFrameEmbedding *frames, size_t frameCapacity);

/// Returns nonzero if `data` starts with the delta magic.
int ldtx_web_widget_wire_is_delta(const uint8_t *data, size_t length);

/// Applies a delta to a list of `itemCount` items and `frameCount` frames. The whole delta is
/// validated before anything is written: the version, the counts of the list it was made for,
/// the length, every index and every number. Returns 0 on success and -1 on malformed input,
/// leaving the arrays unchanged.
int ldtx_web_widget_wire_apply_delta(const uint8_t *data, size_t length, LDTXWebWidgetItem *items, size_t itemCount,
                                     LDTXWebWidgetFrameEmbedding *frames, size_t frameCount);

/// Moves a child frame's items into its parent's space: prepends the embedding's transform and
/// content-box offset, multiplies the opacity of items outside groups, clips to the content box, and offsets string and glyph
/// indices by the bases at which the child's tables are appended to the parent's. Clips are
/// axis-aligned: under a rotated or skewed embedding they become the bounding box.
void ldtx_web_widget_items_embed(LDTXWebWidgetItem *items, size_t count, const LDTXWebWidgetFrameEmbedding *embedding,
                                 uint32_t stringBase, uint32_t glyphBase);

#ifdef __cplusplus
}
#endif

#endif
