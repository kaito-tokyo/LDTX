// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// The draw items that LDTX resolves a web widget's display list into. A frame's capture arrives
// as version 16 of the wire format (LDTXWebWidgetTables.h); `ldtx_web_widget_tables_flatten`
// resolves the records its Order draws into items in paint order, each with its transform,
// opacity and clip, and `ldtx_web_widget_items_embed` moves a child frame's items into its
// parent's space. The structures contain no pointers, so arrays of them can be copied into GPU
// buffers, and this header can be shared with Metal shaders.

#ifndef LDTX_WEB_WIDGET_WIRE_H
#define LDTX_WEB_WIDGET_WIRE_H

#include <stddef.h>
#include <stdint.h>

#include "LDTXWebWidgetTables.h"

#ifdef __cplusplus
extern "C" {
#endif

#define LDTX_WEB_WIDGET_NO_STRING UINT32_MAX

typedef enum {
  LDTXWebWidgetItemKindBox = 0,
  LDTXWebWidgetItemKindImage = 1,
  LDTXWebWidgetItemKindText = 2,
  /// An iframe element's content box, where its frame's items are embedded.
  LDTXWebWidgetItemKindFrame = 3,
  /// A record that LDTX paints with Core Graphics into a cached texture: a dashed, side or ring
  /// border, a gradient, a shadow, an inset shadow, a blurred fill, a wave, a polygon, an
  /// ink-skipping line, a stroked text line, a text shadow or an emphasis mark. `tag` is the
  /// record's tag and `source` its index in the table of that tag.
  LDTXWebWidgetItemKindPaint = 4,
} LDTXWebWidgetItemKind;

/// One drawable item. Geometry (x, y, w, h) is in the frame's untransformed CSS pixels; `m` is
/// the accumulated 2D affine transform (a, b, c, d, e, f) from those pixels to canvas pixels.
/// Colors are the wire's RGBA: red in the lowest byte, straight 8-bit sRGB.
typedef struct {
  float m[6];
  float x, y, w, h;
  float opacity;
  /// Box and image: the horizontal and vertical radius of the top left, top right, bottom right
  /// and bottom left corners, in the item's untransformed CSS pixels.
  float radii[8];
  float borderWidth;
  float fontSize;
  /// Text: CSS letter-spacing in the frame's untransformed CSS pixels.
  float letterSpacing;
  /// Text: CSS word-spacing in the frame's untransformed CSS pixels.
  float wordSpacing;
  /// Clip rectangle in canvas pixels (x, y, w, h), valid when `hasClip` is nonzero.
  float clip[4];
  /// The clip rectangle's corner radii in canvas pixels, in the order of `radii`.
  float clipRadii[8];
  /// Box: background color. Text: text color.
  uint32_t fill;
  /// Box: border color.
  uint32_t border;
  /// Image: source URL. Text: the line's text. Frame: the frame's index. Strings are indices
  /// into the list's string table. Paint: the record's index, which `ldtx_web_widget_items_embed`
  /// offsets by its paint base.
  uint32_t source;
  uint32_t fontFamily;
  uint32_t glyphStart;
  uint32_t glyphCount;
  uint16_t fontWeight;
  uint8_t kind;
  uint8_t italic;
  uint8_t hasClip;
  /// Text: nonzero when the glyphs' x are not WebKit's positions, so LDTX lays the line out.
  uint8_t typeset;
  /// Frame: nonzero when the iframe is visible.
  uint8_t visible;
  /// Paint: the record's tag.
  uint8_t tag;
} LDTXWebWidgetItem;

/// Resolves the records that the Order of `tables` draws into `items`, in paint order, and
/// returns how many there are; with `items` NULL, only counts them. Glyph and string indices are
/// those of `tables`. Records of types that LDTX does not draw yet, and records under projective
/// transforms, are left out, and groups are drawn as their records. A clip chain becomes the
/// intersection of its clips' bounding boxes in canvas pixels, keeping the rounded corners of
/// clips that are not rotated or skewed where they are corners of the intersection. Returns at
/// most `capacity` when `items` is not NULL.
size_t ldtx_web_widget_tables_flatten(const LDTXWebWidgetTables *tables, LDTXWebWidgetItem *items, size_t capacity);

/// Moves a child frame's items into its parent's space at `frame`, an item of kind frame:
/// prepends its transform and content-box offset, multiplies opacity, clips to the content box,
/// and offsets string, glyph and paint indices by the bases at which the child's tables are
/// appended to the parent's. Clips are axis-aligned: under a rotated or skewed embedding they become the
/// bounding box, without rounded corners.
void ldtx_web_widget_items_embed(LDTXWebWidgetItem *items, size_t count, const LDTXWebWidgetItem *frame,
                                 uint32_t stringBase, uint32_t glyphBase, uint32_t paintBase);

#ifdef __cplusplus
}
#endif

#endif
