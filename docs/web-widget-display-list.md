<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Display List (Draft)

This draft describes the next form of the display list that a Web Widget's capture sends to
LDTX, and how the capture builds it. It replaces the single item array of
[Web Widget](web-widget.md), where every item repeats its own 2D affine matrix and opacity and
items are drawn in DOM order. Nothing here is implemented yet; the items under
[Open questions](#open-questions) are to be settled first. Text inside a line follows the draft
[Web Widget Text](web-widget-text.md).

## Goals

- Draw what pages do today that the current list cannot: 3D transforms and `perspective`,
  CSS paint order (stacking contexts and `z-index`), and group opacity.
- Cut the capture's cost. `Tools/WebWidgetCaptureBench` found two costs that dominate
  (see its README): reading a rect per text cluster, which grows with the square of a line's
  length (214 ms for one 1600-character line, 54 of 55 ms on a stream overlay), and taking
  transforms off with paused animations, about 15 µs per transformed element plus deferred
  work of about 9 µs that WebKit does afterwards.
- Let frames reuse what did not change. On a stream overlay, most frames change only
  transforms and opacity while content and order stay the same.

## Principles

- **Properties, content and order are separate.** Transforms, clips and effects are property
  records; boxes, borders, images and text lines are content records that point at their
  properties; the Ordering Array alone says in which order content is drawn. Each can be
  rebuilt, sent and reused on its own.
- **Types are cheap.** Each table has a fixed-size record type per common shape of data, up to
  about ten types per table, so records carry only what their shape needs. A translation is
  two floats, a 2D affine transform six, a 3D transform sixteen. Branching on a type costs
  little next to sending and reading fields that are not needed.
- **The Ordering Array is where computation is saved.** Order changes rarely, while transforms
  change every frame. Keeping order apart lets LDTX reuse it, batch consecutive records of one
  type into one draw, and change it (for 3D depth) without touching the tables.
- **WKWebView stays the only layout engine.** The capture reads layout; it never lays out.
  Positions it cannot read directly are rebuilt from what WebKit reports, and checked against
  it.

## Tables

All tables are flat arrays of fixed-size records, indexed from 0. Indices are stable across
frames for as long as the DOM node behind a record exists (see [Frame updates](#frame-updates)).

### Transforms

Each record is the accumulated transform from an element's local space (its border box, origin
at the top left, in CSS pixels) to the viewport, after flattening.

| Type | Fields | Used when |
| --- | --- | --- |
| Translate | `tx, ty` | The accumulated transform is a translation, the most common case |
| Affine | `a, b, c, d, e, f` | It is 2D but not a translation |
| Projective | 4 × 4 matrix | It has 3D or perspective terms after flattening |

The identity is index 0 of Translate. A transform whose 2D determinant is 0, or which maps the
element plane edge-on, draws nothing; the element and its subtree are dropped.

### Clips

| Type | Fields |
| --- | --- |
| Rect | transform index, `x, y, w, h` |
| RoundedRect | transform index, `x, y, w, h`, four corner radii |

A clip also names its parent clip, so content clips to the intersection of its chain.

### Effects

| Type | Fields |
| --- | --- |
| Opacity | `alpha`, parent effect |
| Blend | blend mode, parent effect (later) |

An effect is drawn as a group: content under it is composited into an intermediate texture
that is then blended once, instead of multiplying opacity into each record as today.

### Content

| Type | Fields |
| --- | --- |
| Box | transform, clip, effect, `x, y, w, h`, color, corner radius |
| Border | transform, clip, effect, `x, y, w, h`, widths, colors, radius |
| Image | transform, clip, effect, `x, y, w, h`, source string, radius |
| TextLine | transform, clip, effect, `x, y, w, h`, font, color, text range (see [Web Widget Text](web-widget-text.md)) |
| FrameEmbed | transform, clip, effect, `x, y, w, h`, child frame |

Coordinates are in the local space of the record's transform. Property indices carry their
table's type in their top bits.

## Ordering Array

The Ordering Array is a list of runs. A run names a content type and a range of consecutive
indices in that type's table; the renderer draws runs in order, each as one instanced draw
where its type allows. Group runs open and close effects and 3D contexts.

| Run | Fields |
| --- | --- |
| Draw | content type, first index, count |
| BeginEffect / EndEffect | effect index |
| Begin3D / End3D | 3D context |

- **CSS paint order.** The capture orders content as CSS 2.1 Appendix E paints it: stacking
  contexts, negative `z-index`, in-flow blocks, floats, inline content, positioned descendants
  by `z-index`. Today's list is in DOM order, which is wrong wherever `z-index` or stacking
  contexts reorder elements.
- **3D contexts.** Inside a `transform-style: preserve-3d` context, runs are sorted back to
  front by depth each frame, as a painter's algorithm. Planes that intersect are not split,
  which WebKit does with a BSP tree (see [Limitations](#limitations)).
- **Reuse.** The array is rebuilt only when the DOM or a style that affects order changes, and
  depth sorting reorders only the runs of a 3D context.

## Capture

### Untransformed positions without overrides

Every API that returns a position, `getBoundingClientRect()` and `Range.getClientRects()`
among them, returns the bounding box of the transformed geometry. WebKit has no
`getBoxQuads()` or `convertQuadFromNode()`, `offsetLeft` and `offsetTop` are rounded to whole
pixels, and inline style or style sheets cannot take transforms off without starting CSS
transitions, which win over `!important`. A survey on macOS 27.2 found that positions can
instead be rebuilt:

- **Elements.** An element's size comes from its computed style: `width` and `height` are used
  values in 1/64 pixels, padding is reported as specified and must be rounded to 1/64 as layout
  does (3.1px is laid out as 3.09375px), and border widths are rounded to device pixels (1.2px
  is reported as 1px at a scale of 1). Its position (x, y) is then the only unknown. With the
  transform known, assuming which corner gives the left and top edges of the bounding box makes
  both edges linear in (x, y); under perspective they become linear after clearing
  denominators, which is yet to be tried. The solution is kept if the assumed corners are the
  extreme ones, and the right and bottom edges, unused so far, check it. In the survey, for
  rotations, scales and nesting, the rebuilt positions were within 0.04 px of the layout
  positions read with transforms taken off. At 45° they differed by 0.09 px because WebKit
  draws the element that far from where the CSS matrix puts it: its bounding box matched
  WebKit's own point mapping (`webkitConvertPointFromNodeToPage`) exactly, so the rebuilt
  position reproduces where WebKit draws.
- **Text.** A collapsed range has a zero-width caret rect. Under a transform its bounding box
  is that of a segment whose direction the transform gives, so the caret's x, y and height are
  linear in the same way. In the survey they matched to 0.01 px and the height to 1e-5 px.
- **Matrices** come from `computedStyleMap().get('transform').toMatrix()`, in double precision,
  rather than the six-digit `matrix(...)` string.
- **Fallback.** A transformed element whose geometry reaches behind the viewer, or whose check
  fails, is measured with its transform taken off by a paused animation, as today. Its
  descendants' remaining transforms are rebuilt as above.

### Text lines

Reading a rect per cluster is replaced by one rect list per text node, which costs at most
0.1 ms in every benchmark case, and line boundaries found by binary search with carets, as
[Web Widget Text](web-widget-text.md) describes.

### Walk

The capture walks elements with a TreeWalker and does not enter `display: none` subtrees, as
it does since NodeLists were removed from it.

## Frame updates

Each record is keyed by its DOM node and role, and keeps its index while the node lives. A
frame sends:

1. Transform and effect records that changed, which on an animated overlay is most of what
   changes.
2. Content and clip records that changed.
3. The Ordering Array, when it changed.

LDTX keeps the tables and the textures made from them, such as text line textures, across
frames. The first step of the migration still sends everything every frame.

## Renderer

- Translate and Affine runs use today's 2D pipeline. Projective runs use a vertex shader that
  multiplies corners by the 4 × 4 matrix and lets the rasterizer divide by w, which gives
  perspective-correct texture coordinates and clips geometry behind the viewer.
- Effects draw into an intermediate texture of their bounds and blend it once.
- Runs of one content type and pipeline are one instanced draw, as consecutive boxes are now.

## Migration

1. New wire format with the tables and the Ordering Array, still in DOM order with only
   Translate and Affine transforms. The pixel comparison must not change.
2. Rebuilt positions instead of overrides for 2D transforms.
3. Text lines read per text node.
4. CSS paint order.
5. Projective transforms and 3D contexts in the capture and the renderer.
6. Group effects.
7. Reusing unchanged records across frames.

Each step is measured with `Tools/WebWidgetCaptureBench` and checked with the pixel
comparison in `LDTXAppHostedTests`.

## Limitations

- Intersecting planes in a 3D context are drawn whole in depth order, not split.
- `backface-visibility: hidden` is drawn by culling records whose plane faces away.
- Text inside a projective transform is rasterized in its local space and resampled, so it is
  not pixel-exact with WebKit, as rotated text is not today.

## Open questions

- Whether transforms are sent accumulated, as above, or as a tree that the renderer
  accumulates, which would make a parent's change one record instead of many.
- How the capture learns that order-affecting styles changed without reading every element's
  style each frame.
- The exact layout of record indices and type bits, and limits for hostile pages.
- How iframes, whose lists are merged into their parent's today, map onto the tables.
