<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Wire Requirements (Draft)

This draft collects what the Web Widget wire format has to carry, as the display list study
(H39 to H228, pull request 532) found it. That study grew the wire one change at a time to draw
what pages draw, and left a format that carries what is needed but in a prototype's shape. This
document separates the two: what must travel from the capture to the renderer, and what the
current encoding does with it. It is the starting point for designing the format of
[Web Widget Display List](../../LDTXWebWidget/docs/web-widget-display-list.md)'s tables, not that design.

The source is the study's last commit, `71d29a48`. It covers `LDTXWebWidgetWire.h` and
`LDTXWebWidgetWire.c`, `encode` in `capture.js`, and the renderer's use of each field. "H"
numbers refer to the iterations recorded in the display list draft on that branch.

## The current format in brief

Version 15 is one full message or one delta per frame, plus a table of strings that travels
beside it as a JavaScript array.

- **Header.** Magic, version, item count, glyph count, frame count, and the canvas color as a
  string index.
- **Frames.** One record per iframe element: a 2D affine matrix, the content box, opacity and
  whether it is visible.
- **Items.** One variable-length record per item, read in order:
  - a kind byte;
  - a 2D affine matrix, the box `x, y, w, h` and opacity, in 44 bytes;
  - a flags byte;
  - an optional clip in canvas pixels with optional radii;
  - optional per-corner radii;
  - fields that depend on the kind.

  There are 11 kinds: box, image, text, group, gradient, shadow, blur, wave, path, dashed border
  and ring.
- **Glyphs.** Inline after their text item, as `f32 x, u8 length`.
- **Delta.** New matrices and opacity for changed items and frames, by index.

The bytes travel as a string of UTF-16 code units returned by `callAsyncJavaScript`. The
decoder expands every item into one 46-field C struct of about 208 bytes, which holds the fields
of every kind.

| Since `main` | v4 (`main`) | v15 (study) |
| --- | --- | --- |
| Item kinds | 3 | 11 |
| Fields of the decoded item | 20 | 46 |
| Lines of `LDTXWebWidgetWire.c` and `.h` | 425 | 754 |
| Bytes of a plain untransformed box | 61 | 66 |

36 of the study's commits changed the wire, all of them by adding to it. The version rose from 4
to 15 over the first 13 of them and then stayed at 15 through the other 23.

## Requirements

### Frame

- **F1. Canvas color.** The page's background color, which the canvas is cleared to.
- **F2. Embedded frames.** For each iframe element in document order: its parent's transform at
  the element, its content box in the parent's CSS pixels, its opacity, and whether it is
  visible. The child's list is merged into the parent's under that placement, its clip being
  the content box.
- **F3. Updates.** A frame whose content and order are unchanged sends only the transforms and
  opacities that changed. On an animated overlay that is most frames (H7b, H7c). Today such a
  delta addresses items and frames by their index in the last full list.

### Placement of every drawn record

- **P1. Transform.** The accumulated 2D affine transform from the record's CSS pixels to canvas
  pixels. Most records are untransformed, or translated only.
- **P2. Geometry.** A rectangle `x, y, w, h` in those CSS pixels. Every content type uses it,
  as its box, its line or the bounds of its path.
- **P3. Opacity.** An opacity relative to the enclosing group. Opacity that covers more than one
  record is a group (E1), as WebKit composites it as one 8-bit layer (H54, H109).
- **P4. Clip.** An axis-aligned rectangle in canvas pixels, optionally with four corner radii,
  from overflow clips and iframe content boxes (H96, H108, H110). Clips are intersected when
  frames are embedded. Under a rotated or skewed embedding, they become the bounding box.

### Value types

- **V1. Color.** An sRGB color with alpha, in 8 bits per channel, which is what WebKit
  composites (H51). Today every color is a CSS string that the renderer parses.
- **V2. Corner radii.** Four corners, each with a horizontal and a vertical radius. Today the
  wire carries one radius, four horizontal radii when they differ, and one vertical radius shared
  by every corner when the corners are elliptical (H112, H206, H212).
- **V3. Font.** The family name, size, weight, italic, small capitals (H189) and tabular figures
  (H149). Letter and word spacing go with the text line.
- **V4. Text.** A line's text, with its glyphs: each glyph's left edge in CSS pixels and how
  many UTF-16 code units it covers. The text is also the cache key for the rasterized line.
- **V5. Image source.** A URL that LDTX fetches and caches.
- **V6. Gradient stops.** An ordered list of color and position pairs, with up to nine stops
  for each color hint (H214). Today they are one string of `color location;` pairs.
- **V7. Point list.** The vertices of a polygon in CSS pixels (H207). Today they are one string
  of decimal numbers.

### Content types

Each content type below needs P1 to P4 besides the fields listed. "Variants" are the ways of
painting that WebKit uses for the same data, which the renderer has to reproduce.

| Type | Fields | Variants | Iterations |
| --- | --- | --- | --- |
| Fill | color, corner radii | blend mode (multiply, screen); an underline that skips the next text's ink | H48, H49, H150, H156, H177 |
| Border, uniform | width, color, corner radii, background | layered (a translucent border in a layer clipped to its path); with a background in that layer | H50, H53, H91, H121 |
| Border, per side | four widths, four colors, corner radii, background | mitered (sides meeting on the corner diagonals); seamed (each side antialiased apart, for groove and ridge); a ring (solid, rounded, uneven widths) | H120, H140, H175, H217 |
| Border, dashed | width, color, corner radii, background | dashed or dotted; per side visibility and colors are lowered to rectangles and polygons | H92, H93, H208, H209, H220, H226 |
| Image | source, corner radii | tiled from a first tile's rect (H200) | H47, H55, H60, H67, H181, H200 |
| Text line | font, color, spacing, text and glyphs | typeset by LDTX; stroked with a width (H153); drawn unsmoothed, as stroked text is; a blurred text shadow (H139); upright vertical text (H187); an emphasis mark over its cluster (H195) | H70 to H76, H86, H139, H153, H187, H195 |
| Gradient | kind (linear, radial, conic), geometry, stops | tiled under a border (H123); composited source in or destination in, into its group (H196, H199) | H113, H123 to H133, H196, H199 |
| Shadow | color, blur, offset, spread, corner radii, the box's background | outer or inset (H152) | H114, H118, H119, H152, H212, H216 |
| Blurred fill | color, deviation | none | H145 |
| Wavy line | color, step, amplitude, thickness | none | H155 |
| Polygon | color, points | none | H207 |

### Effects

- **E1. Group.** Records drawn into a transparent layer that is composited once at the group's
  opacity. Today a group item counts the items after it, and groups nest.
- **E2. Group compositing.** Inside a group, a record may be composited source in or destination
  in instead of source over. That is how gradient text (H196) and gradient masks (H199) are
  drawn.
- **E3. Blend modes.** Multiply and screen, for now only on fills (H150, H177).

### Features that need no type of their own

The capture lowers these to the types above, so the format doesn't carry them:

- outlines, shadows without blur and inset shadows without blur, as fills (H78, H79, H89);
- double borders as two borders, and groove, ridge, inset and outset borders as per-side colors
  (H87, H147, H175);
- square dashed and dotted borders, and hard-stop gradients, as rectangles (H92, H93, H95);
- underlines, overlines and line-throughs as fills, and their dashed and dotted styles as
  rectangles (H98, H100 to H102);
- disc and square list markers as fills, and decimal and roman ones as text (H144, H149, H176,
  H192);
- generated `::before` and `::after` content as text or fills (H142, H143, H148);
- color filters and opacity filters, folded into colors and opacity (H178 to H180, H219);
- text shadows without blur as text, and ellipses as text (H86, H97);
- SVG circles, ellipses and rectangles as fills, and SVG strokes as borders (H184, H185, H191,
  H193);
- border image gradients as gradients (H194), and clip paths as rounded clips or polygons (H141,
  H207).

## Problems with the current encoding

1. **Every record repeats its transform and opacity.** A plain untransformed box spends 28 of
   its 66 bytes on an identity matrix and an opacity of 1. It spends another 12 on a vertical
   radius and border width of zero and an absent border color. The type and the clip are not shared
   either.
2. **Values travel as text.** Colors, gradient stops and polygon points are strings, so the
   capture formats numbers and the renderer parses them. The string table also carries the
   text lines and URLs, which do need to be strings.
3. **One record shape for every kind.** The decoded struct holds every kind's fields, so its
   size grows with each kind, and fields are reused across kinds under other meanings: `shadow`
   holds a ring's widths, a wave's step and a text shadow's blur. That is the opposite of the
   draft's principle that types are cheap and carry only what their shape needs.
4. **Flag bits mean different things for different kinds.** Bit 5 is tiled for a gradient and
   skips ink for a box. Bit 6 is radial, blends or inner, and bit 7 is conic or seamed. The
   meaning depends on the kind byte read before it.
5. **Records can only be read in order.** Their length varies with their flags and kind, so the
   decoder must walk the whole list to find any record, and a reader can't skip a kind it
   doesn't know.
6. **The version no longer names the format.** It stayed at 15 through 23 changes to the
   encoding.
7. **Records have no identity.** A delta addresses items by their index in the last full list,
   so any change to content or order sends the whole list again.

## Inputs to the design

These are not decisions. They follow from the requirements and the problems above, and from the
principles of the display list draft:

- One fixed-size table per content type, so each record carries only its fields. The types above
  number about ten, which the draft allows.
- Transforms, clips and effects in tables of their own, referenced by index, with the identity
  transform and "no clip" as index 0, so that the common record pays nothing for them.
- Colors as 32-bit RGBA values, and stops and points as numbers in a shared float pool, so that
  only text and URLs stay strings.
- Variants as type-specific fields or types of their own, never as bits whose meaning depends on
  another field.
- A version that changes with every change to the encoding.
- Records keyed by a stable identity, so that a frame can send only the records that changed.

## Open questions

- Whether variants with few users, such as seamed borders or emphasis marks, deserve their own
  types or should be lowered in the capture instead.
- Whether corner radii are always four horizontal and vertical pairs, or a smaller common record
  with the full one as a variant.
- Whether colors are sent premultiplied, and in which color space the renderer composites them.
- How glyphs and the text table fit the per-node text lines of [Web Widget Text](../../LDTXWebWidget/docs/web-widget-text.md).
- How to move the bytes: the UTF-16 string that `callAsyncJavaScript` returns today, or another
  channel.
