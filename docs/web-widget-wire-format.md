<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Wire Format (Draft)

This draft specifies version 16 of the Web Widget wire format: the bytes that a widget frame's
capture sends to LDTX for one frame. It carries what
[Web Widget Wire Requirements](web-widget-wire-requirements.md) lists, in the tables of
[Web Widget Display List](web-widget-display-list.md), and fixes the seven problems that the
requirements found in version 15. Requirement and problem numbers (F1, P4, V6, problem 3) refer
to that document.

## Principles

- **Optimized for computation, not bandwidth.** Sending a frame is cheap: a round trip costs
  about 0.12 ms whatever the list's size (H7c, H8). What a frame costs is building the bytes in
  the capture and reading them in LDTX, so the format chooses fixed layouts, aligned records
  and few indirections over compactness.
- **A type per drawing path.** Records that the renderer draws the same way, with other
  parameters, are one type with fields. Records that take another path or pipeline are types of
  their own, however few pages use them, so that a run of one type is one way of drawing. No
  field changes meaning with another field (problems 3 and 4).
- **Shared things are referenced by index.** Transforms, clips, opacity, corner radii and fonts
  are records of their own. Index 0 of a referenced table is its default (the identity, no clip,
  opaque, square corners) and is never sent, so a record that needs none of them pays one
  4-byte index (problem 1).
- **Numbers travel as numbers.** Colors are 32-bit RGBA, and gradient stops, polygon points and
  glyphs live in pools of numbers. Strings are left only for text, font families and URLs
  (problem 2).
- **Records are found without reading what comes before them.** Each table is one section with
  its tag, record size and count, so a reader can find any record (problem 5).
- **The version names the encoding.** Every change to a tag, a record size or a field's meaning
  changes the version, and a test pairs the version with every record size (problem 6).
- **A record keeps its index while what it draws exists.** A frame update patches records by
  index instead of sending the list again (problem 7, F3).

## Message

A message is a header followed by sections. All numbers are little-endian, every record size
is a multiple of 4, and every section is 4-byte aligned, so records can be read in place as
the C structures in `LDTXWebWidgetTables.h`. Floats are packed: a reader on the GPU declares them
as `packed_float` types.

```
header    u32 magic        "LWW2" (0x3257574C)
          u16 version      16
          u16 flags        bit 0: delta (see Frame updates); other bits are 0
          u32 canvasColor  F1, an RGBA color (see Colors)
          u32 frameCount   iframe elements in document order (F2)
          u32 generation   this list's generation, not 0
          u32 base         a delta's base generation; 0 in a full message
          u32 sectionCount
section   u16 tag          the table (see Tables); bit 15 set for a patch section
          u16 recordSize   bytes per record, including a patch section's index
          u32 count        records that follow
          u32 length       the table's length after this section, counting index 0
          count × record
```

The header is 28 bytes and a section header 12. Sections may come in any order, and each table
appears at most once. A tag the version does not define is an error: the capture and LDTX ship
together, so there is no reader that skips what it does not know.

A full message holds the whole list, and a table it does not send is empty. Its sections are
plain, their records sent from index 1, and `length` is `count + 1`.

### Index 0

Index 0 of every table is reserved and never sent.

- In Translate, it is the identity transform; in Clip, no clip; in Placement, the identity
  transform, no clip and opacity 1; in Radii, square corners. These four tables are the ones
  whose index 0 a record may name. LDTX holds each table's default as its record 0, except that
  clip 0 is held as zeros and is tested by its index, never read as a rectangle.
- In every other table, a reference to index 0 is an error. A pool run of no records is
  `first = 0, count = 0`.

### Colors

A color is a `u32` whose bytes in memory are red, green, blue and alpha, 8 bits each, sRGB, not
premultiplied (V1). That is the 8-bit straight color that CSS computes and WebKit composites
(H51); the renderer premultiplies it. The capture parses computed colors once per distinct
string and converts other color spaces to sRGB. Where a color is optional (a border's
background), `0`, transparent black, means none.

### Strings

Strings travel beside the bytes as a JavaScript array of strings, as today, and a record names
one by its index in it. Only text lines, text shadows, emphasis marks, font families and image
URLs are strings.

## Tables

A field written `ref` is a `u32` index into the named table.

### Properties

| Tag | Table | Size | Fields |
| --- | --- | --- | --- |
| `0x01` | Translate | 8 | `f32 tx, ty` |
| `0x02` | Affine | 24 | `f32 a, b, c, d, e, f` |
| `0x03` | Projective | 64 | `f32 m[16]`, column-major |
| `0x04` | Clip | 28 | `u32 transform`, `ref parent` (Clip), `f32 x, y, w, h`, `ref radii` (Radii) |
| `0x05` | Radii | 32 | `f32` horizontal and vertical radius of the top left, top right, bottom right and bottom left corners |
| `0x06` | Placement | 12 | `u32 transform`, `ref clip` (Clip), `f32 opacity` |
| `0x07` | Font | 12 | `u32 family` (string), `f32 size`, `u16 weight`, `u8 style`, `u8 0` |

- **Transforms (P1).** A transform reference is `type << 28 | index`, with type 0 Translate,
  1 Affine and 2 Projective; reference `0` is the identity. Each transform is accumulated, from
  the record's CSS pixels to canvas pixels, as in version 15. Sending a tree instead is H2's
  question. Until the renderer has 3D (the display list draft's migration step 5), the capture
  sends no Projective transform, and the renderer does not draw a record placed under one.
- **Clips (P4).** A clip is a rectangle in the space of its transform, rounded by its radii,
  intersected with its parent's. A chain of parents is at most 32 deep. Version 15's clips in
  canvas pixels are clips with the identity transform; an iframe's content box under a rotated
  embedding becomes exact instead of a bounding box.
- **Radii (V2).** Every corner has a horizontal and a vertical radius, so the circular,
  per-corner and elliptical cases that version 15 sends three ways are one record.
- **Placement (P1, P3, P4).** What a content record needs to be placed: its transform, its clip
  and its opacity relative to its group. Most content of a page is untransformed, unclipped and
  opaque, and uses placement 0. Records of one element share its placement, so an animated
  transform or opacity changes one record. The renderer can resolve placements into one small
  buffer per frame that its shaders index.
- **Font (V3).** `style` bit 0 is italic, bit 1 small capitals (H189), bit 2 tabular figures
  (H149), and the other bits are 0. Letter and word spacing stay with the text line.

### Pools

| Tag | Table | Size | Fields |
| --- | --- | --- | --- |
| `0x08` | Stops | 8 | `u32 color`, `f32 offset` (V6) |
| `0x09` | Points | 8 | `f32 x, y` (V7) |
| `0x0A` | Glyphs | 8 | `f32 x`, a glyph's left edge, `u8 length`, the UTF-16 code units of the line's text it covers, `u8 0[3]` (V4) |

A record names a run of a pool by its first index and count. A glyph is the record that LDTX
already keeps (`LDTXWebWidgetGlyph`), so the host uses it as it arrives.

### Content

Every content record begins with the same 20 bytes:

```
ref placement  (Placement)
f32 x, y, w, h (P2) in the CSS pixels of the placement's transform
```

| Tag | Type | Size | Fields after the first 20 bytes | Requirements |
| --- | --- | --- | --- | --- |
| `0x10` | Fill | 28 | `u32 color`, `ref radii` | H48, H49 |
| `0x11` | Ink-skipping line | 28 | `u32 color`, `ref textLine` (Text line) | H156, H159 |
| `0x12` | Border | 40 | `ref radii`, `f32 width`, `u32 color`, `u32 background`, `u8 layered`, `u8 0[3]` | H50, H53, H91, H121 |
| `0x13` | Dashed border | 40 | `ref radii`, `f32 width`, `u32 color`, `u32 background`, `u8 dotted`, `u8 0[3]` | H92, H208, H209 |
| `0x14` | Side border | 64 | `ref radii`, `f32 widths[4]`, `u32 colors[4]`, `u32 background`, `u8 seamed`, `u8 0[3]` | H120, H140, H175 |
| `0x15` | Ring | 48 | `ref radii`, `f32 widths[4]`, `u32 color`, `u32 background` | H217 |
| `0x16` | Image | 44 | `u32 source` (string), `ref radii`, `f32 tile[4]` | H47, H200 |
| `0x17` | Text line | 56 | `ref font`, `u32 color`, `u32 text` (string), `u32 glyphFirst`, `u32 glyphCount`, `f32 letterSpacing, wordSpacing, stroke`, `u8 mode`, `u8 0[3]` | H70 to H76, H153, H187 |
| `0x18` | Text shadow | 56 | `ref font`, `u32 color`, `u32 text` (string), `u32 glyphFirst`, `u32 glyphCount`, `f32 letterSpacing, wordSpacing, blur`, `u8 mode`, `u8 0[3]` | H139 |
| `0x19` | Emphasis mark | 36 | `ref font`, `u32 color`, `u32 mark` (string), `u32 cluster` (string) | H195 |
| `0x1A` | Gradient | 48 | `f32 geometry[4]`, `u32 stopFirst`, `u32 stopCount`, `u8 shape`, `u8 tiled`, `u8 0[2]` | H113, H123 to H133 |
| `0x1B` | Shadow | 48 | `u32 color`, `u32 background`, `f32 blur, dx, dy, spread`, `ref radii` | H114, H118, H119, H212 |
| `0x1C` | Inset shadow | 44 | `u32 color`, `f32 blur, dx, dy, spread`, `ref radii` | H152 |
| `0x1D` | Blurred fill | 28 | `u32 color`, `f32 deviation` | H145 |
| `0x1E` | Wave | 32 | `u32 color`, `f32 step, amplitude` | H155 |
| `0x1F` | Polygon | 32 | `u32 color`, `u32 pointFirst`, `u32 pointCount` | H207 |
| `0x20` | Frame embed | 28 | `u32 frame`, `u8 visible`, `u8 0[3]` | F2, H4 |

- **Fill.** A rectangle of one color with its corners: backgrounds, and what the capture lowers
  to fills (outlines, decorations, markers).
- **Ink-skipping line.** An underline cut where the glyphs of `textLine` cross it, each
  crossing widened by the line's thickness on either side, as WebKit skips ink. Both lines of a
  double underline name the same text line, each cut where the glyphs cross it. Version 15
  finds the line as the next text item, which tables in an Order no longer have.
- **Border.** A solid border of one width and color on every side, in the box's corners, over
  `background` when it is not 0. `layered` 1: a translucent border painted in a layer clipped to
  its path (H53, H121). A box with a background and a uniform border is one Border record.
- **Dashed border.** A border dashed, or dotted when `dotted` is 1, stroked as WebKit strokes
  a rounded dashed border's outer path in each side's quad (H208), in a layer with its
  background (H209).
- **Side border.** Four widths and colors, top, right, bottom and left, the sides meeting on
  their corners' diagonals (H140). `seamed` 1: each side antialiased apart, for groove and ridge
  (H175).
- **Ring.** A rounded solid border of one color and uneven widths, clipped out of the inner
  rounded box, as WebKit paints one (H217).
- **Image.** The image at `source`, filling the box in tiles, the first at `tile` (H200). An
  image that is not tiled sends its box as its tile, which draws the same.
- **Text line.** `mode` bit 0 typeset (LDTX lays the line out; the glyph positions are not
  WebKit's), bit 1 unsmoothed, bit 2 upright (one upright cluster of vertical text, H187); the
  other bits are 0. `stroke` is a stroke width, 0 for filled text (H153).
- **Text shadow.** A text line's blurred shadow: its glyphs in the shadow's color, blurred by
  `blur` CSS pixels, under a translation only (H139). Its fields are a text line's, with `blur`
  for `stroke`, and its box and glyphs are moved by the shadow's offset. A shadow that is not
  blurred is a text line.
- **Emphasis mark.** The mark's one glyph in `font`, centered over the first glyph of `cluster`
  in the font at twice the size, from the record's `x`, its baseline the font's descent above
  the record's bottom (H195).
- **Gradient.** `shape` 0 linear (`geometry` the line's start and end), 1 radial (center,
  horizontal and vertical radius), 2 conic (center, starting angle in radians, 0). `tiled` 1:
  painted through a pattern of the box, as under a border (H123). At least one stop, their
  offsets not decreasing.
- **Shadow.** The outer shadow of the box with its radii and its background, blurred, moved by
  `dx, dy` and grown by `spread`, not painted inside the box.
- **Inset shadow.** A shadow inside the box, its padding box, drawn through a mask (H152).
- **Blurred fill, wave and polygon** carry what version 15 carries. A wave is `h` thick. A
  polygon has at least 3 points and is filled under the nonzero rule.
- **Frame embed (F2).** The iframe element at index `frame` (below the header's `frameCount`),
  its content box the record's box, `visible` 0 when it is hidden. Its child's list is drawn
  where the record is in the order, clipped to the box (H4).

### Order

| Tag | Table | Size | Fields |
| --- | --- | --- | --- |
| `0x30` | Order | 12 | `u8 op`, `u8 tag`, `u8 composite`, `u8 0`, `u32 first`, `u32 count` |

The Ordering Array: runs, drawn in sequence.

| `op` | Run | `tag` | `composite` | `first` | `count` |
| --- | --- | --- | --- | --- | --- |
| 0 | Draw | content tag | see below | first index | records, at least 1 |
| 1 | Begin group (E1) | 0 | 0 | placement | 0 |
| 2 | End group | 0 | 0 | 0 | 0 |

A Draw run draws `count` consecutive records of one type in one way of compositing, which the
renderer can draw as one instanced draw with one pipeline. `composite` says how they are drawn
over what lies under them:

| `composite` | Meaning | Requirement |
| --- | --- | --- |
| 0 | Source over | |
| 1 | Source in, into the layer of the group it is drawn in | E2 (H196) |
| 2 | Destination in, its alpha multiplying that layer | E2 (H199) |
| 3 | Multiply | E3 (H150) |
| 4 | Screen | E3 (H177) |

Values 1 and 2 are valid only inside a group. Any value is valid on any type; the renderer draws
the combinations that pages use today and lowers the rest to source over.

A group is drawn into a transparent layer composited once at its placement's opacity, clipped
to its placement's clip; its placement's transform is ignored, so that a patched placement
never invalidates a held Order. Records inside it take
their opacity relative to it. Groups nest at most 64 deep. A record may appear in any number of
runs, and a record in no run is not drawn.

## Frame updates

A message with flag bit 0 is a delta. It applies to the list of generation `base`, which the
host holds; the host and the capture already agree on that list by its generation (H7c), and
the header now names it too. A delta has the `frameCount` of its base; its `canvasColor`
replaces the base's.

- **Records.** Every table but the Order is sent as a patch section (tag bit 15): records each
  preceded by its `u32 index`, in increasing order of index, with `recordSize` the record's
  plus 4. A record replaces the one at its index, or is appended when its index is the table's
  length at that point. `length` is the table's length after the section.
- **Pools are appended to.** A patch of a pool only appends: a line whose glyphs changed gets
  a new run. The capture sends a full message when a pool would pass its limit.
- **The Order is replaced.** When order changed, a delta sends the whole Order as a plain
  section.
- **Tables never shrink.** Within the generations that follow one full message, every table's
  length only grows, so every reference that was valid stays in range.
- **Strings are appended.** The strings that come with a delta are appended to the held
  string table, and its string indices count from the start of the held table. The capture
  keeps the strings it sent, and sends a full message when the table would pass its limit.

A frame that animates only transforms and opacity (H7b) is a delta of Translate, Affine and
Placement patches. A frame that changes one element's content patches its records and, if it
added or removed any, sends the Order.

### Identity

Indices are the capture's. It keys each record by its DOM node and role (the display list
draft's Frame updates), and keeps its index while the node lives:

- transforms, clips, placements and radii by the element they belong to;
- content records by their element or text node and their role in it;
- fonts by value, as they are few and long-lived;
- pool runs by the record that names them.

When a node goes away, its records leave the Order, and the capture may give their indices to
new records, since nothing it sends names them any more. A full message starts over.

## Validation

The decoder validates a message before the host uses any of it, and rejects the whole message on
any failure. For a delta, it first computes every table's length after the delta from the
section headers, then validates every record of the delta against those lengths, and only then
applies it. It checks:

- the magic, version, flags and `generation`; for a delta, `base` against the held generation,
  `generation` other than `base`, and `frameCount` against the held one;
- every tag known and its table at most once; every `recordSize` the version's; every `count`
  and `length` consistent with the bytes, with the section's kind, and for a delta with the held
  lengths; patch indices increasing, and in a pool not below the held length;
- every float finite; opacities in 0 to 1; sizes, widths, radii, blur, deviation, stroke and
  font size not negative;
- every enumeration and flag in range, and every padding byte 0;
- every reference in its table and not 0 where 0 is not a default; a transform's type known;
  every pool run inside its pool; every string below the string count; every frame below
  `frameCount`;
- clip chains no deeper than 32, walked again after a delta that patches the Clip table;
- gradients with at least one stop and offsets that do not decrease, radial gradients with radii
  that are not negative, and polygons with at least 3 points;
- every text shadow placed under a Translate transform, checked again after a delta that patches
  placements;
- the Order: ops and content tags known, Draw runs inside their tables, groups balanced and
  nested at most 64 deep, `composite` 1 and 2 only inside a group;
- the limits: content records against `maximumItemCount`, glyphs against `maximumGlyphCount`,
  every other table and pool against `maximumItemCount`, and the Order against three times it.

The caller, which holds the strings, checks them against `maximumStringTableByteCount` and glyph
lengths against each line's text.

## Decoder

`LDTXWebWidgetTables.h` declares the records and the decoder. LDTX holds a list as one array
per table, record 0 of each holding its default. `ldtx_web_widget_tables_measure` reads the
headers and gives every table's length after a message, so that the host can grow its arrays;
`ldtx_web_widget_tables_apply` validates the message as above and then copies its records in.
Records are checked by a string per type that says how each of its 4-byte words is checked, so
adding a type is a structure and a string.

The renderer does not read the tables yet. `ldtx_web_widget_tables_flatten` resolves the records
that a frame's Order draws into the draw items of `LDTXWebWidgetWire.h`, each with its transform,
opacity and its clip chain as the intersection of the clips' bounding boxes, with the rounded
corners that survive it, and the host puts each child frame's items where its Frame embed record
is. Fills, borders, images, text lines and frame embeds become items of their own kinds, with
every corner's radii, and clips. Dashed, side and ring borders, gradients, shadows, inset
shadows, blurred fills, waves, polygons, ink-skipping lines, stroked text lines, text shadows
and emphasis marks become items of kind paint that name their record, which the host reads
into a painting, with its stops, points, text and glyphs, for Core Graphics to paint.
`capture.js` sends all of these but rings, blurred fills and polygons.

## Transport

The bytes travel as a string of UTF-16 code units that `callAsyncJavaScript` returns, two per
4-byte word, with the string array beside it. The host copies the code units into a buffer and
validates them in place, but it still resolves every drawn record into a draw item. Whether an
`ArrayBuffer` or another channel is cheaper is to be measured, and not part of this version.

## Size

Bytes per record, against version 15, for reference; the format is not designed for them. A
run of the Order adds 12 bytes, shared by consecutive records of one type. Version 15's colors
are 4-byte string indices, and the strings they name are counted once per distinct color.

| Record | v15 | v16 |
| --- | --- | --- |
| Plain untransformed box | 66 | 28 |
| Box with a background and a 1px border | 66 | 40 |
| The same box with per-corner radii | 82 | 40, and 32 for its radii |
| Translated box | 66 | 28, and 20 shared by the element's records |
| Text line of n glyphs | 78 + 5n | 56 + 8n, and 12 per distinct font |
| Two-stop linear gradient | 68, and about 70 of stop string | 48 + 16 |
| Polygon of n points | 55, and about 14n of point string | 32 + 8n |
| Delta, one translated element of k records | 32k | 12, and 12 per section |
| Header | 24 | 28, and 12 per section |

## To measure

- What the capture's parsing of computed colors costs, cached per string.
- How much of the host's decoding time (0.6 ms on `overlay:100`, 1.7 ms on `boxes:4000`, H7c)
  in-place validation removes.
- How many Order runs real pages produce in DOM order, and so how much instancing survives.
