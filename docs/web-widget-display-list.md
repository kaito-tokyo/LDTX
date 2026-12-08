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
  values in 1/64 pixels, padding is reported as specified and must be truncated to 1/64 as layout
  does (3.1px is laid out as 3.09375px and 1.7px as 1.6875px, see H2d), and border widths are rounded to device pixels (1.2px
  is reported as 1px at a scale of 1). Its position (x, y) is then the only unknown. With the
  transform known, assuming which corner gives the left and top edges of the bounding box makes
  both edges linear in (x, y); under perspective they become linear after clearing
  denominators, which is yet to be tried. The solution is kept if the assumed corners are the
  extreme ones, and the right and bottom edges, unused so far, check it. In the survey, for
  rotations, scales and nesting, the rebuilt positions were within 0.04 px of the layout
  positions read with transforms taken off. At 45° they differed by 0.09 px. H2f found why:
  WebKit resolves percentages in `transform-origin` and `translate()` against the border box
  snapped to device pixels, and with that reference box the rebuilt positions are the layout
  positions to 1e-4 px. Where WebKit then paints is a renderer matter (H2e).
- **Text.** A collapsed range has a zero-width caret rect. Under a transform its bounding box
  is that of a segment whose direction the transform gives, so the caret's x, y and height are
  linear in the same way. In the survey they matched to 0.01 px and the height to 1e-5 px.
- **Matrices** are composed from `translate`, `rotate`, `scale` and `transform`, read through
  `computedStyleMap()` in double precision with percentages kept (H2g), rather than from the
  six-digit `matrix(...)` string, which is the fallback for `calc()` with percentages.
- **Fallback.** A transformed element whose geometry reaches behind the viewer, or whose check
  fails, is measured with its transform taken off by a paused animation, as today. Its
  descendants' remaining transforms are rebuilt as above.

### Text lines

Reading a rect per cluster is replaced by one rect list per text node and line starts found by
binary search over single-cluster rects (H6). LDTX lays the line out with CoreText, as
[Web Widget Text](web-widget-text.md) describes. CJK text takes the per-cluster path only
where `text-autospace` is set (H6b).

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
frames. Today's list already sends a frame where only transforms and opacity animated as a
delta of maps and opacity (H7b, H7c); other frames are sent whole.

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

The questions below are settled by iterations: a hypothesis is checked formally against the
specifications and the existing code; if nothing contradicts it, it is measured in WKWebView
with `Tools/WebWidgetCaptureBench` and the result is recorded under
[Iterations](#iterations); a concern found on the way becomes the next hypothesis. WebKit's
performance cannot be predicted without measuring, so no question is settled by argument alone.

- Whether transforms are sent accumulated, as above, or as a tree that the renderer
  accumulates, which would make a parent's change one record instead of many (H2).
- How the capture learns that order-affecting styles changed without reading every element's
  style each frame (H1).
- The exact layout of record indices and type bits, and limits for hostile pages (H3).
- How iframes, whose lists are merged into their parent's today, map onto the tables (H4).

## Iterations

Measured on macOS 27.2, Apple silicon, 2026-12-07. Times are per capture.

### H1: a per-frame order signature is cheap

**Hypothesis.** Each frame, the capture reads every property that decides paint order from
the computed styles it already reads, joins them into a signature and rebuilds the Ordering
Array only when the signature changes. The extra reads cost about 1 µs per element.

**Formal check.** The property set needed to find every stacking context and paint phase is
larger than first assumed. Besides `position`, `z-index`, `opacity`, `transform`, `display`,
`float`, `isolation`, `mix-blend-mode`, `filter`, `contain`, `will-change` and
`transform-style`, it needs `translate`, `rotate` and `scale`, `perspective`,
`backdrop-filter`, `clip-path`, `mask-image`, `container-type`, `view-transition-name`,
`offset-path` and, for flex and grid items, `order` and `z-index` without positioning. A probe
confirmed that WebKit reports `rotate: 30deg` and `translate` as their own properties while the
computed `transform` stays `none`, and that a flex item's `order` and `z-index` are reported as
set. Top-layer elements (dialogs, popovers) are ordered by the top layer, not by these
properties, and are left out.

Watching for changes instead of reading cannot be complete: style sheet rules edited through
CSSOM (`insertRule`, `rule.style.zIndex = ...`) change no DOM node, so a MutationObserver does
not see them, and CSS animations of `z-index` or `opacity` change order without any mutation.

**Measurement.** `orderStyleMs` reads the same styles as `styleMs` plus the 20 order
properties and builds the signature string.

| Case | Elements | styleMs | orderStyleMs | Extra per element |
| --- | ---: | ---: | ---: | ---: |
| boxes:1000 | 1002 | 1.01 | 2.33 | 1.3 µs |
| boxes:1000:dirty | 1002 | 3.26 | 4.51 | 1.3 µs |
| boxes:4000 | 4002 | 4.12 | 9.27 | 1.3 µs |
| transforms:1000 | 1002 | 1.52 | 2.85 | 1.3 µs |
| overlay:100 | 205 | 0.20 | 0.47 | 1.3 µs |
| spans:1600 | 163 | 0.16 | 0.36 | 1.2 µs |

A run without the string build took the same time, and reading through `getPropertyValue`
took 8–21 % longer: the cost is the property reads themselves, about 65 ns each.

**Result.** The hypothesis holds: 0.26 ms per frame on the overlay. On a page of 4000 elements
it is 5 ms, a third of a 60 fps frame; no sound way was found to skip the reads, so such pages
pay it. If they matter, the next hypothesis is to read the order properties only on frames
where a MutationObserver fired, an animation is running (`document.getAnimations()`) or a style
sheet's rule count changed, accepting that in-place CSSOM rule edits are missed.

**Found on the way.** capture.js reads only `transform`, so elements moved by `translate`,
`rotate`, `scale` or `offset-path` are drawn untransformed today. The transform of a record is
`translate · rotate · scale · transform`, then `offset-path`, each about its transform origin.

### H2: transforms as a tree, rebuilt without overrides

**Hypothesis.** Transforms are sent as a tree: only elements with a transform or a
perspective have a node, holding its parent's index and `T(origin) · M · T(-origin)` in layout
coordinates. Other elements use their nearest ancestor's node. The renderer accumulates the
tree in one pass, as parents come before children. The capture rebuilds positions from
bounding boxes and matrices instead of taking transforms off, at a fraction of the cost.

**Formal check.** The rebuild of [Capture](#capture) composes each element's map from its
parent's map and its own `T(origin) · M · T(-origin)`, which is exactly the tree's node, so the
tree costs the capture nothing extra. A TreeWalker visits parents first, so assigning node
indices in visit order gives every parent a smaller index than its children, which the decoder
can check to rule out cycles. A child frame's root is its FrameEmbed's node (see H4).

A probe found that Typed OM's `toMatrix()` throws for percentages (`translate(50%)`), and
`computedStyleMap().get('transform')` is not a transform value at all for `calc()` with a
percentage. Its double precision is then unavailable, so the capture falls back to parsing the
computed `matrix(...)` string, whose six significant digits are within 0.005 px for
translations under 10000 px and 5e-7 in rotation and scale terms.

**Measurement.** Per transformed element, against today's override:

| Case | Transformed | overridesMs | matrixStringMs | matrixTypedMs |
| --- | ---: | ---: | ---: | ---: |
| transforms:250 | 250 | 3.28 | 0.34 | 0.25 |
| transforms:1000 | 1000 | 15.07 | 1.42 | 0.91 |
| transforms:1000:dirty | 1000 | 15.14 | 4.08 | 3.56 |

`overridesMs` does not include the about 9 µs per element that WebKit defers to after the
capture. The dirty rows include the style recalculation the first read forces, which the
capture pays once whichever way it reads.

**Result.** The hypothesis holds. A rebuilt position costs about 0.9 µs for the matrix plus
the bounding box (0.3 µs) and sizes from styles the capture already reads, against about 24 µs
for an override with its deferred work. Typed OM is used first and the string is the fallback.
The next hypothesis to measure is that the rebuild stays within 0.05 px of override positions
across the benchmark's transform cases, including percentages and individual transform
properties, before overrides are removed from capture.js.

### H2b: rebuilt positions match the override positions within 0.05 px

**Hypothesis.** Over many transform shapes, positions rebuilt as in H2 stay within 0.05 px of
the layout positions read with every transform taken off.

**Formal check.** The rebuild must compose `translate`, `rotate`, `scale` and `transform` in
that order (H1), resolve percentages in `translate` against the border box, and bring padding
to 1/64 as layout does. No contradiction was found.

**Measurement.** A probe page of 60 absolutely positioned boxes, each holding nested
transformed boxes and a transformed flex row (360 elements), mixes fractional positions,
padding and borders, percentage and `calc()` translations, skew, negative scale, rotations,
individual transform properties and transform origins. Each element's rebuilt position was
compared with its position under a paused animation that takes all four transform properties
off, and each rebuilt map with WebKit's own mapping (`webkitConvertPointFromNodeToPage`) at the
top-left and bottom-right corners.

| Compared with | Within 0.001 px | Within 0.05 px | Worst |
| --- | ---: | ---: | ---: |
| Layout positions with transforms off | — | 63 of 360 | 0.39 px |
| WebKit's point mapping | 684 of 720 | 708 of 720 | 0.0625 px |

The right and bottom edges, unused by the rebuild, agreed with the bounding boxes within
1e-4 px. Typed OM and the computed string gave the same positions to 1e-5 px.

**Result.** The hypothesis is refuted, but in the rebuild's favor. The positions disagree
with layout positions by up to 0.39 px, growing with nesting, and an untransformed child
inherits its transformed parent's difference. Yet the rebuilt maps reproduce WebKit's own
mapping to 0.001 px at 95 % of corners. So WebKit does not map an element by its layout
position and CSS matrix alone, and today's capture, which does exactly that, misplaces nested
transformed content by up to that much. The worst WebKit mismatches, 0.0625 px, are at
bottom-right corners and match the 1/32 px size errors of a few elements under a scale of 2,
so they come from the sizes taken from computed styles, not from the positions.

**Next hypotheses.**

- H2c: content drawn with rebuilt maps is closer to WebKit's pixels than content drawn with
  override positions and CSS matrices. To be checked with the pixel comparison in
  `LDTXAppHostedTests` on nested rotated boxes.
- H2d: the 1/32 px size errors come from how padding is brought to 1/64 (below).

### H2d: layout truncates padding to 1/64

**Hypothesis.** The size errors of H2b come from rounding padding to the nearest 1/64 px,
where layout truncates it.

**Formal check.** All 60 elements with a size error were the outer boxes with `padding: 3.1px
1.7px`. Their laid-out widths imply 1.6875 px of padding per side: 1.7 × 64 = 108.8, truncated
to 108, where rounding gives 109. 3.1 px gives 198/64 either way, which is why the survey did
not see it.

**Measurement.** The probe of H2b with padding truncated instead of rounded:

| Compared with | Within 0.001 px | Worst |
| --- | ---: | ---: |
| Sizes with transforms off | 360 of 360 | 0 |
| WebKit's point mapping | 720 of 720 | 0.00012 px |

**Result.** The hypothesis holds. With truncated padding, the rebuild reproduces WebKit's own
mapping at every corner of the probe page to float32 precision. H2c, whether that mapping is
what WebKit paints, is next.

### H2c: rebuilt maps are closer to WebKit's pixels than override positions

**Hypothesis.** Since rebuilt maps reproduce WebKit's point mapping (H2d), content drawn with
them lands closer to WebKit's pixels than content drawn with override positions and CSS
matrices, as today.

**Formal check.** For an affine map, the centroid of a painted parallelogram is the image of
the box's center, so comparing the coverage-weighted centroid of a solid box in a WKWebView
snapshot with each model's mapped center needs no rasterizer.

**Measurement.** A page of 24 three-level nests of transformed boxes (rotations, scale, skew,
percentages, a raw matrix), the innermost solid red, and four controls, snapshotted at a device
scale of 2.

| Boxes | Rebuilt: mean / max | Override: mean / max |
| --- | ---: | ---: |
| 24 nested | 0.36 / 1.50 px | 0.38 / 1.46 px |
| Untransformed control | 0.09 px | 0.09 px |
| Rotated control | 0.11 px | 0.17 px |
| Rotated parent control | 0.05 px | 0.09 px |
| Nested translations control | 0.08 px | 0.08 px |

The 1.5 px case is clipped by the viewport's top edge; without it both models are within
1 px. Rounding each layer's offset from its parent to device pixels, to the nearest or down,
or to whole pixels, made the override model worse, not better.

**Result.** Partly holds: rebuilt maps are never worse than override positions and better on
rotated controls, but both are 0.05–1 px from the painted centroids. The untransformed control
shows why: its box from 105.6 to 136.3 px was painted from 105.5 to 136.5 px, so WebKit snaps
painted rects to device pixels, and under transforms it does so in the transformed space,
where the error grows with nesting and scale. That is where WebKit paints, not where it lays
out, so it belongs to the renderer, as text placement on device pixels already does. H2e
models it and H2f corrects the rebuild.

**Next hypothesis.** H2e: WebKit snaps a box's rect to device pixels in the local space of
its nearest transformed ancestor, scaled by that space's device scale, before applying the
transform. To be checked by reproducing the 24 painted centroids from rebuilt maps within
0.05 px, then built into the renderer's box pipeline with the pixel comparison.

### H2e: WebKit paints transformed layers at device-pixel offsets

**Hypothesis.** WebKit paints as `RenderLayer::paintLayerByApplyingTransform` reads: a
transformed layer's layout offset from its painting root, plus the subpixel remainder carried
from that root, is rounded to device pixels and becomes a translation before the layer's
transform. The remainder is carried into the layer's contents and its nested transformed
layers. The transform's reference box, which percentages in `transform-origin` and
`translate()` resolve against, is the border box snapped to device pixels. Boxes are painted
as rects snapped to device pixels in the space of their layer.

**Formal check.** The model reproduces the untransformed control of H2c exactly: 105.6 px
becomes 105.5 px and 136.3 px becomes 136.5 px. Nothing in it contradicts H2b to H2d, since
`getBoundingClientRect()` maps geometry without the paint-time rounding of offsets.

**Measurement.** The page of H2c, moved off the viewport's top edge, at a device scale of 2.
The model was built step by step:

| Model | Mean | Worst |
| --- | ---: | ---: |
| Layout positions and CSS matrices (today) | 0.30 px | 0.96 px |
| Layer offsets rounded, remainders carried, rects snapped | 0.16 px | 0.36 px |
| … and `transform-origin` percentages on the snapped box | — | 0.11 px |
| … and `translate()` percentages on the snapped box | 0.002 px | 0.003 px |

**Result.** The hypothesis holds: all 28 painted centroids, nested and controls, are reproduced
within 0.003 px. The renderer can place boxes as WebKit paints them from layout positions,
transforms with percentages and the device scale. The model used layout positions read with
overrides; H2f removes them.

### H2f: the snapped reference box makes rebuilt positions exact

**Hypothesis.** The 0.39 px by which rebuilt positions missed layout positions in H2b comes from
resolving percentages against the unsnapped border box. With the reference box of H2e, rebuilt
positions equal layout positions.

**Formal check.** `getBoundingClientRect()` maps through the layer's transform, which WebKit
builds on the snapped reference box (H2e). The rebuild of H2b used the computed
`transform-origin` and matrix, which `getComputedStyle()` resolves against the unsnapped box,
and absorbed the difference into the position, which also explains why its maps still matched
WebKit's mapping exactly. A percentage that is not resolved against the snapped box shifts
the origin by up to the percentage of 1/4 px at a device scale of 2.

**Measurement.** The 360-element probe of H2b, with percentages of `transform-origin`,
`translate()` and the `translate` property resolved against the snapped border box:

| Compared with | Worst |
| --- | ---: |
| Layout positions with transforms off | 0.000065 px |
| WebKit's point mapping | 0.00012 px |

**Result.** The hypothesis holds: rebuilt positions are layout positions, so the capture can
send exact layout positions and transforms without any override, and the renderer applies
H2e's paint snapping.

### H2g: the capture can read percentages before they are resolved

**Hypothesis.** H2f needs each percentage as written, but `getComputedStyle()` resolves them
against the unsnapped box: `transform-origin: 12.5px 30%` is reported as `12.5px 6.20625px`.
Typed OM keeps them.

**Formal check.** A probe of `computedStyleMap()`:

| Property | Typed OM gives |
| --- | --- |
| `transform: translate(50%, 10%) rotate(10deg)` | A `CSSTransformValue` whose `CSSTranslate` holds `50%` as a `CSSUnitValue` in `percent` |
| `transform-origin: 12.5px 30%` | A `CSSStyleValue` reading `12.5px 30%` |
| `translate: 20% 5px` | A `CSSStyleValue` reading `20% 5px` |
| `transform: translateX(calc(10% + 3px))` | `undefined` |

**Result.** The hypothesis holds except for `calc()` mixing percentages with lengths in
`transform`. There the capture parses the computed matrix and the origin may be off by the
percentage of the snapping difference, at most 1/4 px at a device scale of 2. Reading the
percentage components costs no extra Typed OM calls beyond those H2 measured; it is timed
together with the rebuild once capture.js uses it.

### H5: capture.js without overrides keeps today's output and is faster

**Hypothesis.** capture.js can rebuild every position as in H2f and H2g instead of taking 2D
transforms off, keeping today's wire format and pixels, at a lower cost on transformed pages.

**Formal check.** Three kinds of rect need inverting, with different knowns:

- Boxes with a size in their computed style: the size is known, so only the position is
  solved (H2).
- A rect whose map has no rotation or skew maps to a rect, so it inverts exactly with nothing
  known. Untransformed elements under such maps take this path and read no extra styles.
- Text clusters and non-replaced inline boxes under rotation or skew: from the extents alone,
  width and height are singular at 45°. A collapsed range's caret is a zero-width rect of the
  text's height, whose extents give that height at any angle (`(width + height) / (|c| + |d|)`).
  With the height known, the width comes from the better-conditioned extent. An inline box
  broken over lines inverts each line's rect with its text's height plus vertical padding and
  borders.

Transforms with depth (`matrix3d`, 3D rotations, `z` translations and scales) cannot be undone
from 2D boxes, so those elements alone are still taken off by paused animations, now of all
four transform properties. Their descendants are inverted through the remaining 2D maps. The
individual transform properties are composed into each item's matrix, which fixes their being
ignored (H1).

**Measurement.** Positions against today's capture changed to take all four transform
properties off, on the 360-element page of H2b and a text page of wrapped paragraphs at 0°, 17°,
45°, 90° with a percentage, a scale, `rotate: -123deg`, skew with Japanese and emoji, nested
rotations, a `rotateY` with a rotated inline block, and a translation:

| Page | Items | Worst position or size | Worst glyph x |
| --- | ---: | ---: | ---: |
| Boxes | 360 | 0.035 px | — |
| Boxes without `calc()` | 360 | 0.0001 px | — |
| Text | 38 | 0.00004 px | 0.00003 px |

The 0.035 px is the `calc()` mixing a percentage and a length, as H2g predicted. The hosted
tests, the pixel comparison included, pass unchanged. A new hosted test checks a `rotate: 90deg`
box and nested rotated text, and fails on today's capture. In the benchmark, per capture:

| Case | Transformed | Today: extract / round trip | Prototype: extract / round trip |
| --- | ---: | ---: | ---: |
| boxes:1000 | 0 | 2.96 / 3.53 ms | 2.96 / 3.66 ms |
| transforms:250 | 250 | 3.94 / 4.48 ms | 2.27 / 3.00 ms |
| transforms:1000 | 1000 | 19.0 / 17.6 ms | 9.09 / 10.4 ms |
| transforms:1000:dirty | 1000 | 20.8 / 16.3 ms | 11.8 / 9.95 ms |
| spans:1600 | 0 | 6.73 / 7.69 ms | 7.10 / 7.77 ms |
| overlay:100 | 1 | 55.3 / 58.0 ms | 56.0 / 58.6 ms |

Today's round trips do not include the about 9 µs per element that WebKit defers to after an
override. The first version read every element's size from its style and made untransformed
boxes 60 % slower; the exact path for maps without rotation or skew removed that.

**Result.** The hypothesis holds: positions are those of today's capture to 1e-4 px except
under `calc()`, and transformed elements cost half as much. Text-heavy pages are unchanged, as
their time is the cluster rects (Text lines). Each transformed element still costs about 6 µs
more than an untransformed one.

**Next hypothesis.** H5b: most of those 6 µs are `computedStyleMap()` and its Typed OM reads,
not the size reads or the matrix arithmetic. To be split in the benchmark before choosing a
cheaper path.

### H5b: Typed OM is most of a transformed element's extra cost

**Hypothesis.** Of the about 6 µs that a transformed element adds in H5, most is
`computedStyleMap()` and its reads.

**Formal check.** The steps are independent DOM calls, so each can be repeated on its own in
the benchmark, as the stage columns already are.

**Measurement.** New stage columns, per capture of `transforms:1000` (1000 transformed boxes,
extract 9.2 ms against 3.0 ms for 1000 untransformed ones):

| Step | Clean | Dirty |
| --- | ---: | ---: |
| Size from computed style (`sizeMs`) | 1.73 ms | 4.76 ms |
| `computedStyleMap()` alone (`typedMapMs`) | 0.01 ms | 0.01 ms |
| Its `transform-origin` (`typedOriginMs`) | 0.62 ms | 3.39 ms |
| Its `transform` (`typedTransformMs`) | 0.67 ms | 3.51 ms |
| The whole own matrix (`ownMatrixMs`) | 3.36 ms | 6.12 ms |

The dirty rows include the style recalculation the first read pays, which the capture pays
once whichever way it reads.

**Result.** Refuted. Creating the Typed OM map is free, and its two reads with `toMatrix()` are
about 1.6 µs. The rest is spread: 1.7 µs reading the size, 1.1 µs composing the own matrix with
DOMMatrix methods, and about 1 µs solving the position and accumulating matrices. No single
step dominates.

### H5c: composing 2D transforms in script is cheaper than DOMMatrix

**Hypothesis.** Each DOMMatrix method is a call into WebKit, and a rotation given by the
`rotate` property was parsed from a string into a DOMMatrix. Composing transforms without
depth as affine arrays in script saves most of the 1.1 µs.

**Formal check.** The composition is translate, rotate, scale, then transform, about the
origin; without depth the rotation axis is z or (0, 0, ±1), whose sign flips the angle. The
computed rotation angle can be in any angle unit. Transforms with depth keep DOMMatrix.

**Measurement.** The captures of both prototype versions on the pages of H5 were identical in
every item, matrix and glyph to five decimals. `ownMatrixMs` on `transforms:1000` fell from
3.36 to 2.63 ms and extract from 9.23 to 8.70 ms, about the run-to-run spread of 0.4 ms. On
the 360-element page of H2b, where many boxes use the individual properties, extract fell from
4.9 to 3.4 ms.

**Result.** Holds: 0.7 µs less per transformed element, and 30 % less on pages using the
individual transform properties. The remaining 5.5 µs is spread over steps that each read
WebKit state the rebuild needs, so further cuts would have to read less state, for example by
reusing an element's size and transform across frames while its style is unchanged, which
belongs to frame updates.

### H6: text lines per node keep the pixels and remove the quadratic cost

**Hypothesis.** The rasterizer already prefers CoreText's offsets wherever they fall in the
pixel WebKit reports, so per-cluster positions add nothing it needs. A line's extent comes from
one rect list per text node, the cluster each later line starts at from a binary search over
single-cluster rects, and the line's top and height from its first cluster. The capture then
costs O(L log L) per node instead of a rect query per cluster, each O(L) in WebKit.

**Formal check.** A rect of a whole node unions the fonts of every run on the line, so a
fallback font such as Tifinagh's makes it taller than the line's first run: top and height are
taken from the first cluster. Fragment rects are quantized to 1/64 px, so under rotation a
line's x comes from its first cluster too, except where a kept leading space starts it. White
space is collapsed as CSS does: a run becomes one space, none at a line's end, and a node's
leading space only if WebKit gave it a rect. The fast path is taken only where CoreText's
layout matches WebKit's: no letter- or word-spacing, justification, font features, variants,
`text-transform` or preserved white space, left-to-right direction, and no right-to-left or
CJK characters. Lines from it are marked typeset in the wire's text style byte (bit 1, wire
version 2), and the rasterizer ignores the glyph positions of such lines. An element's own text
still comes before its children's, as before.

**Measurement.** Every hosted test passed, including the comparison with WebKit's pixels.
Item counts are unchanged in every benchmark case.

| Case | Before (ms) | After (ms) |
|---|---|---|
| line:1600 | 216 | 0.28 |
| line:400 | 14.9 | 0.08 |
| wrap:1600 | 11.7 | 2.4 |
| spans:1600 | 7.1 | 2.2 |
| overlay:100 | 58.3 | 9.4 |
| line-ja:1600 | 422 | 416 |

The first version read the style checks for every element and made `boxes:4000` 30 % slower
(12.0 to 15.9 ms); reading them only for elements with text restored it to 12.1 ms.

**Result.** Holds for the pages it covers: text-heavy captures are 5 to 700 times faster.

**Concern for the next iteration (H6b).** CJK text, excluded because `text-autospace` adds
space between CJK and other scripts that CoreText does not, still costs O(L²): 416 ms for a
1600-character line. Whether a CJK-only line, or a line with its autospace read from the
rects at script boundaries, can be typeset is the next hypothesis.

### H6b: CJK lines can be typeset unless text-autospace is set

**Hypothesis.** H6 excluded CJK because `text-autospace` adds space between CJK and other
scripts and `text-spacing-trim` trims CJK punctuation, neither of which CoreText applies. If
WebKit applies neither by default, CJK lines can take the line path wherever
`text-autospace` keeps its initial value.

**Formal check.** In WKWebView on macOS 27.2, the computed `text-autospace` is
`no-autospace` by default, with or without `lang="ja"`. Pairs of CJK, Latin, digits and CJK
punctuation such as 「 」 （ ） 。 、 measured as wide as their two characters apart, and
「（漢 as wide as three ideographs: no space is added and none trimmed. `text-spacing-trim`
is not supported. Setting `text-autospace: normal` adds 2.5 px (1/8 em at 20 px) between "a"
and "漢", so text with CJK keeps the per-cluster path wherever the computed value is not
`no-autospace`. Vertical writing modes are excluded from the line path too, since its lines are
horizontal. Line breaks between ideographs need no change: line starts are found by binary
search over any non-space cluster.

**Measurement.** Every hosted test passed, including the comparison with WebKit's pixels, whose
rows include "文字漢字永東京 あいう" in Hiragino Sans and Chalkduster and "Illuminate 123 文字"
in fifteen fonts; those rows are now typeset and still match WebKit exactly. A hosted test
checks that ideographs wrap into typeset lines and that `text-autospace: normal` falls back.
Item counts and sizes are unchanged in every benchmark case.

| Case | Before (ms) | After (ms) |
|---|---|---|
| line-ja:100 | 1.91 | 0.04 |
| line-ja:400 | 27.4 | 0.12 |
| line-ja:1600 | 416 | 0.42 |

**Result.** Holds: Japanese lines cost what Latin ones do. The per-cluster path remains for
text WebKit spaces on its own: letter- and word-spacing, justification, font features,
`text-transform`, preserved white space, right-to-left text and `text-autospace`.

**Concern for the next iteration (H7).** The H6 table's remaining large costs are box-heavy
and transformed pages (`boxes:4000` 12 ms, `transforms:1000` 9 ms). Cutting them belongs to
frame updates, which reuse what did not change.

### H7: a frame where nothing changed can be detected for less than it costs to capture

**Hypothesis.** The capture world can tell, for much less than a capture, that nothing that
affects the list changed since the last frame, and then reuse the last list whole: DOM
changes from a MutationObserver, running animations from `document.getAnimations()`, and
scrolling, loads and font loads from events.

**Formal check.** By specification a MutationObserver sees DOM, attribute (inline style
included) and text changes but not CSSOM: `insertRule`, a rule's declarations, constructed
and adopted style sheets, `disabled` sheets and `selectorText`. Rendering also depends on
scroll offsets, image and font loads, media queries such as `prefers-color-scheme`, and
animations. A probe in a windowless WKWebView confirmed each of these:

- Mutation records reach an observer in the capture world: `style`, `class`, text data and
  `src` changes each produced one.
- `scroll` events fire on documents and on scrolled elements without a window.
- A running script animation is listed by `getAnimations()` with `playState` `running`.
- `insertRule`, a rule's `style.width`, and `adoptedStyleSheets` produced nothing, as the
  specification says.

Wrapping CSSOM writers in the page world, as `clock.js` wraps timers, and dispatching an event
to the capture world caught `insertRule`, `replaceSync`, the `adoptedStyleSheets` setter, and a
rule's `style` setters (1466 setters on the declaration prototype). It missed
`adoptedStyleSheets.push`, which mutates an observable array without a setter, `disabled`,
`selectorText`, and by extension every other CSSOM writer not listed, such as `MediaList`
and keyframe rules. The list is open-ended, so the check cannot be proved complete.

**Measurement.** The check (draining the observer and filtering `getAnimations()`) cost
0.2 µs on every benchmark page, including `boxes:4000` with 4007 elements, against 2 to 12 ms
for a capture. An attribute write observed each frame added 0.7 µs. The page-world wrapper made
inline style writes four times slower: 1000 `style.transform` writes took 0.55 ms instead of
0.14 ms, because inline declarations share the wrapped prototype.

**Result.** Holds for cost, but not for correctness: the check is free, but a CSSOM change can
escape it and leave a stale frame, and wrapping CSSOM taxes pages that animate inline styles.
It also saves nothing where it matters most: the `overlay` case runs one infinite
`transform: scale()` animation, so no frame of it is unchanged, and stream overlays usually
animate something. Reusing whole frames would need a periodic full capture to bound staleness.

**Concern for the next iteration (H7b).** Animations of `transform` and `opacity` alone do not
change layout. When the observer saw no change and every running animation animates only those
properties, the last list is still right except for the animated elements' maps and opacity,
and their descendants'. Recomputing only those, from the animated elements' computed
transforms, would make an animated overlay's frame cost about what its animated elements
cost. Whether that holds, and how it bounds the CSSOM gap, is the next hypothesis. On
`boxes:4000`, reading the ten benchmarked styles takes 4.4 ms and reading boxes 1.2 ms of the
12.5 ms capture; where the rest goes is unmeasured.

### H7b: frames that only animate transform and opacity need no layout reads

**Hypothesis.** When the observer of H7 saw no change and every running animation animates
only `transform`, `translate`, `rotate`, `scale` or `opacity`, layout is unchanged. The last
list is then right except for the animated elements' maps and opacity and their descendants',
which can be recomposed from each element's own transform without reading layout.

**Formal check.** Each item keeps its geometry in the space of its nearest transformed ancestor
and carries the accumulated map, and H2e and H2f found that space independent of the layer's
own transform: offsets snap in the parent layer, and percentages resolve against the snapped
border box. So a full capture records, per element, its parent, its own factor
`placed(own, x, y)` (or none), its size and position, its own opacity, and the range of its
items; items of one element are contiguous in DOM order. A partial frame reads only the
animated elements' computed styles, rebuilds their own factors from the recorded size and
position, and recomposes maps and opacity down the recorded tree. A full capture is taken
instead when:

- the observer saw a DOM change, a scroll, a load or a font load;
- a running animation animates any other property, or targets a pseudo-element;
- an animation that is not layout-free appeared or went away, since a filled one still affects
  layout;
- the last capture or an animated element has a transform with depth, whose map is not 2D.

An animation that appears or ends on a layout-free property marks its target as animated, so
its element returns to its base transform. Animations whose targets were not captured (in
`display: none` subtrees) are ignored. The gaps are H7's: CSSOM writes, and `setKeyframes` or
`updateTiming` on a paused or filled animation, are invisible, so the capture still has to
take a full frame periodically.

**Measurement.** A prototype captured each page in two content worlds for 24 frames 77 ms
apart: one always in full, one partially after the first frame. Animations were driven by
their start times, as `clock.js` drives them.

| Page | Items | Partial frames | Largest difference | Full (ms) | Partial (ms) |
|---|---|---|---|---|---|
| Rotating text, nested transform, opacity and `translate` animations | 17 | 23 of 24 | 1.9e-5 px | 0.22 | 0.010 |
| `overlay:20` | 105 | 23 of 24 | 3.5e-5 px | 2.05 | 0.006 |
| `overlay:100` | 505 | 23 of 24 | 3.5e-5 px | 9.70 | 0.006 |
| `transforms:1000` (no animation) | 1000 | 23 of 24 | 0 | 9.30 | 0.004 |
| A `width` animation | 4 | 0 of 24 | 0 | 0.05 | 0.05 |
| The rotating page with an attribute written every frame | 17 | 0 of 24 | 0 | 0.22 | 0.22 |

Every frame of the animated pages differed from the one before, and the lists matched in
structure; the differences are in sizes that the full capture solves again at each angle. The
partial time includes reading the animations and the animated elements' styles.

**Result.** Holds: on an overlay that only animates transforms and opacity, extraction falls
from 9.7 ms to 6 µs, and pages with layout animations or DOM changes fall back to full
captures with nothing lost.

**Concern for the next iteration (H7c).** A partial frame still encodes and sends the whole
list: on `overlay:100` the round trip of a capture was 11.1 ms against 9.8 ms of extraction,
so about 1.3 ms of encoding, transfer and decoding remains per frame and grows with the list.
Sending only the changed maps and opacity, as [Frame updates](#frame-updates) plans, is the
next hypothesis. How often to take a periodic full frame, against how long a CSSOM change may
stay unseen, is to be decided with it.

### H7c: a partial frame sent as a delta costs about two round trips

**Hypothesis.** After H7b, a frame's cost is the transfer and decoding of the whole list. A
partial frame sent as the indices of changed items and frames with their new maps and
opacity costs little more than the round trips each frame already makes.

**Formal check.** A partial frame keeps the item and frame counts, the order, the strings and
the glyphs, so a delta of 32 bytes per changed item or frame (u32 index, f32 m[6], f32 opacity)
describes it fully, and the limits checked on the last full list still hold. Two parts of the
host constrain it:

- `WebWidgetDisplayList.embed` writes the iframe's map into the child's items, so the host
  has to keep each frame's own list and embed it again after applying a delta, instead of
  keeping only the merged list.
- `withFrameTimeout` discards the result of a capture that took too long, while the page
  already counts it as sent. A delta must therefore name the list it applies to: the host
  passes the generation of the list it holds, and the capture sends a full list when it does
  not match its own.

**Measurement.** A test in the package timed each step of 60 frames from Swift on a
`WebWidgetHost` with the prototype in a second content world: the tick, the capture call, and
decoding (`WebWidgetFrameCapture`) or patching the kept items. `renderFrame` is the host as it
is, for reference.

| Page | `renderFrame` (ms) | Full: call + decode (ms) | Partial, full list: call + decode (ms) | Partial, delta: call + patch (ms) | Bytes full / delta |
|---|---|---|---|---|---|
| `overlay:100` | 11.7 | 10.6 + 0.61 | 0.56 + 0.59 | 0.14 + 0.002 | 56953 / 76 |
| `overlay:20` | 3.3 | 2.5 + 0.14 | 0.30 + 0.13 | 0.14 + 0.002 | 12193 / 76 |
| Rotating page of H7b | 1.0 | 0.56 + 0.02 | 0.19 + 0.02 | 0.18 + 0.003 | 1509 / 492 |
| `transforms:1000` (no animation) | 10.5 | 10.0 + 0.47 | 0.58 + 0.46 | 0.17 + 0.002 | 61024 / 12 |
| `boxes:4000` (no animation) | 15.3 | 14.0 + 1.72 | 0.95 + 1.73 | 0.16 + 0.002 | 244024 / 12 |

The tick took 0.13 to 0.26 ms in every case. 129 of 130 captures on each page were partial.

**Result.** Holds: with deltas a frame costs the tick and one capture call, about 0.3 ms,
whatever the list's size. Decoding a full list cost as much as encoding and sending it
(0.6 ms on `overlay:100`, 1.7 ms on `boxes:4000`), so the delta also removes host work that the
capture benchmark does not show. Upload to the GPU, which copies the whole item array each
frame, was not measured and is the renderer's share of the same saving.

**Implementation.** `capture.js` and `WebWidgetHost` now make partial frames and send them as
deltas, with the generation protocol above and a full capture every 60th frame. With the host's
generation, a capture round trip on `overlay:100` fell from 11.2 to 0.28 ms and on `boxes:4000`
from 14.4 to 0.40 ms (`ipcWholeMs` against `ipcCaptureMs`); full captures cost what they did.

**Concern for the next iteration.** About 0.3 ms per frame is now two round trips: the tick
runs in the page world and the capture in the isolated one, and each iframe adds both again.
Whether one call can do both, and how often a periodic full capture must run to bound a missed
CSSOM change, are the next questions; the generation protocol above is a precondition for
any of them.

### H8: one call can tick and capture a frame

**Hypothesis.** The capture world can run the page world's tick itself, so a frame costs one
`callAsyncJavaScript` call instead of two, in `renderFrame` and in `advance` alike.

**Formal check.** The capture world cannot see the page world's functions, but both see the
same DOM, and an event dispatched in one world reaches listeners in every world
synchronously. A probe in WKWebView confirmed it: the capture world dispatched an event on the
document with the time, a page-world listener ran an asynchronous tick whose rAF callback
changed the DOM and queued a microtask, and an event back resolved the capture world's
promise. Both details crossed worlds (a number one way, an array of strings the other), and
the rAF change and its microtask were visible to the capture world when it went on. The
microtask queue is shared, so the clock's checkpoints between callbacks behave as before.

The clock accepts a tick by cancelling the event, so a frame without the clock is detected at
once and skipped, as a failing tick call was before, instead of waiting for the frame timeout.
A page can listen to, block or fake these events, but it can already call the clock's tick, and
each of those changes only its own frames, as a busy page does.

**Measurement.** A package test timed the median of 200 calls each of `renderFrame` and
`advance` on a `WebWidgetHost`, with the scripts and host of `main` and with one call per
frame.

| Page | `renderFrame` before (ms) | after (ms) | `advance` before (ms) | after (ms) |
|---|---|---|---|---|
| `overlay:100` (delta frames) | 0.333 | 0.210 | 0.293 | 0.177 |
| `overlay:20` | 0.336 | 0.215 | 0.298 | 0.182 |
| `transforms:0` (empty) | 0.319 | 0.197 | 0.299 | 0.182 |
| `boxes:4000` (delta frames) | 0.377 | 0.241 | 0.353 | 0.208 |

Every hosted test passed, including the comparison with WebKit's pixels and the animated
iframe; iframes cannot be timed in the package tests, whose JS handles fail outside the app
host, but each saves one call per frame in the same way.

**Result.** Holds: a frame costs 37 to 40 % less, and what remains is about one round trip
(0.12 ms, H7c's `ipcEmptyMs`) plus the tick and the capture.

**Concern for the next iteration.** At 60 fps a frame now costs about 1.3 % of its 16.7 ms
in capture and transfer, so the capture is no longer where frame time goes. The renderer still
copies the whole item array to the GPU every frame, even after a delta, which is the next
place to measure.

### H9: the renderer's per-frame GPU copy is worth removing

**Hypothesis.** After H8, the renderer's copy of the whole item array into a new GPU buffer on
every frame is a large part of what a frame costs, so a persistent buffer updated only where a
delta changed items would save time.

**Formal check.** Nothing contradicted it before measuring: `render` makes two buffers per
frame, one for the items and one for their colors. Reading the
rest of the frame showed two more per-item costs worth timing. Every text line is looked up
in the text cache, whose least-recently-used `touch` searched and removed the key from an
array, so a frame of n cached lines did O(n²) work. The cache key also holds the line's
sub-pixel phase, so text moved by a fraction of a pixel is rasterized again.

**Measurement.** A module test built with `-O` rendered synthetic lists into a 1280 × 720
canvas and timed the median of 30 frames of each stage. Lines were cached before timing,
except in the animated rows, which move every line by 0.37 px per frame. The lines had no
glyphs, so the animated rows measure blank lines; H10b measures moving lines with glyphs.

| List | `render` (ms) | empty list (ms) | colors (ms) | item copy (ms) | text lookups (ms) |
|---|---|---|---|---|---|
| 1000 boxes | 0.62 | 0.46 | 0.05 | 0.02 | — |
| 4000 boxes | 1.12 | 0.50 | 0.25 | 0.05 | — |
| 100 lines | 1.04 | 0.50 | 0.005 | 0.003 | 0.37 |
| 400 lines | 3.18 | 0.31 | 0.014 | 0.009 | 1.90 |
| 1600 lines | 22.45 | 0.71 | 0.056 | 0.020 | 19.23 |
| 100 lines, animated | 5.44 | | | | |
| 400 lines, animated | 20.48 | | | | |

With `touch` replaced by stamped uses (each use appends the key with a counter, and eviction
skips entries whose stamp is no longer the line's latest), the lookups became linear:

| List | `render` before (ms) | after (ms) | text lookups before (ms) | after (ms) |
|---|---|---|---|---|
| 400 lines | 3.18 | 2.30 | 1.90 | 1.07 |
| 1600 lines | 22.45 | 6.71 | 19.23 | 4.32 |

The six Web Widget suites of the module tests passed, with a new test that checks the cache
still evicts the least recently used line.

**Result.** Refuted for the copy: copying 4000 items takes 0.05 ms, a twentieth of the frame.
The fixed cost of an empty frame (the canvas pass, the split into RGB565 and R8, and waiting
for the GPU) is 0.3 to 0.7 ms, and text dominates everything else. The O(n²) lookup was real
and is now linear, about 2.7 µs per cached line.

**Concern for the next iteration.** Text moved by sub-pixel amounts is rasterized again on
every frame: 400 animated lines take 20 ms and fill the 64 MB cache with phases that never
come back. The phase is in the key so that static text lands on WebKit's device pixels
(H2e). Whether WebKit itself rasterizes a composited, transform-animated text layer again on
every frame, or rasterizes it once and moves the bitmap, decides whether the renderer can
reuse a line's raster while it moves.

### H10: Core Graphics draws a glyph from a few bitmaps per pixel

**Hypothesis.** The text cache keys a line by its sub-pixel phase in 1/64 pixel, so text that
moves is rasterized again on almost every frame (H9). Core Graphics, which draws each glyph
and synthetic bold impression on its own into the line (`Layers`), quantizes glyph positions
(docs/web-widget.md), so a line has far fewer distinct rasters than phases, and a glyph's raster
depends only on a small sub-pixel bin and moves by whole pixels.

**Formal check.** Nothing in the line rasterizer contradicts it: every impression is drawn
by `CTFontDrawGlyphs` at its own origin, coverage is kept per impression in `Layers`, and the
baseline is rounded to a whole raster pixel, so the vertical phase only decides which pixel
the baseline rounds to.

**Measurement.** Module tests drew lines through `WebWidgetTextRasterizer` at a target scale
of 2 and every phase k / 64, and single glyphs straight into a Core Graphics context with
the rasterizer's settings, comparing bitmaps byte for byte.

- A line had 2 to 36 distinct rasters over the 64 horizontal phases (Hiragino Sans 14px
  "東京都の天気は晴れ": 2; Helvetica 16px "The quick brown fox jumps": 36), and exactly 2 over
  the 64 vertical phases: one per row the baseline rounds to.
- A glyph moved by whole device pixels is the same bitmap shifted, for every size from 4 to
  72 px at scales 0.5, 1, 2 and 4 in SF, Helvetica and Hiragino Sans.
- Within a pixel, a glyph at device position x is drawn from bin ⌊(x + 1/1024) · n⌋ of n,
  moved by ⌊x + 1/1024⌋ pixels. Every boundary found at 1/4096 pixel (sizes 6, 14, 20 and
  40) falls on this formula.
- n depends only on the font size in device pixels, s: n = min(5, ⌈(100/3) / s⌉). The
  changes at s = 8.34375, 11.125, 16.671875 and 33.34375, found in 1/64 steps, are the first
  steps past 100 / 3m, and are the same in Helvetica, SF and Hiragino Sans W6. Below about 1.5
  px glyphs are too small for every bin to differ.

So at a target scale of 2, text up to 8 CSS px has 3 to 5 bins, text up to 16.6 px has 2,
and larger text has 1: it only moves by whole device pixels.

**Result.** Holds. A glyph impression's raster is a function of its font, glyph, device
size, color and bin, drawn at a whole-pixel offset. The 1/64 phase in the line key is finer
than anything Core Graphics draws, and a line is a composition of glyph rasters that a
moving line could reuse.

**Concern for the next iteration.** Two ways to use it remain to be measured: keying lines by
each impression's bin and pixel offset instead of the phase (exact, but a moving line of many
glyphs still changes its key on most frames), or caching glyph rasters and compositing the
impressions of a line in order on the GPU, which `webWidgetTextFragment` already does per
slice. The second would rasterize a moving line no more than once per glyph and bin, if
compositing glyph by glyph matches the `Layers` slices exactly, and it has to be checked
against the WebKit pixel comparison. The bin formula is Core Graphics' behavior on this
macOS release, which the pixel comparison would also catch if it changed.

### H10b: lines can be assembled from cached glyph rasters

**Hypothesis.** `Layers` already draws every glyph impression on its own and composites
impressions in draw order per pixel (slice k is the k-th glyph over a pixel), so a glyph
raster drawn once per font, glyph, color, transform and bin (H10), moved by whole pixels, can
stand in for drawing the glyph again. Lines assembled that way are the same bytes, and a moving
line costs much less.

**Formal check.** A raster is a function of what the key holds: the font, glyph, scale, text
matrix (skew), fill color, horizontal bin and the exact vertical fraction. The glyph's device
origin is its position under the text matrix and the scale, as the run is drawn. The vertical
fraction is kept exactly rather than binned, since H10 measured only horizontal bins. A
raster is stored relative to the whole-pixel shift it was drawn at, so placing it at another
shift is the move H10 measured. Slices are filled as before, so the GPU path is unchanged.

**Measurement.** A rasterizer with the glyph cache and one drawing every glyph rendered 1452
lines: SF, Helvetica, Hiragino Sans oblique, Times italic, synthetic bold Chalkduster, emoji
and a translucent color, from 7 px to 40 px, at target scales 1 and 2, at 22 horizontal and 3
vertical phases each. Every line's coverage, color texture and rectangle were byte for byte
equal, and the cached side drew 740 glyph rasters in all. The WebKit pixel comparison passed
with its baseline unchanged.

Moving lines (system-ui 14 px, 37 glyphs, moved by 0.37 CSS px per frame at a target scale of
2), median of 30 frames after the first, with real glyphs. H9's animated rows had lines
without glyphs, so they measured blank lines.

| Moving lines | without glyph cache (ms) | with (ms) |
|---|---|---|
| 100 | 41.7 | 29.1 |
| 400 | 172.3 | 118.2 |

The cache held 62 glyph rasters. Timing the stages of each moving line with the cache: 155 µs
lays the line out (cluster offsets, one `CTLine` per cluster, the draw list), 50 µs assembles
the coverage (187 µs when drawing every glyph), and 65 µs makes and fills a new texture.

**Result.** Holds: assembling lines from glyph rasters is exact and cuts a moving line by 30
%, but drawing glyphs was the smaller part. Moving text still costs about 0.29 ms per line
per frame, because everything about the line is redone at every phase.

**Concern for the next iteration.** None of the layout depends on the phase: the cluster
offsets, the glyphs and their positions only move with it. Caching the layout per line without
its phase would leave about 0.12 ms of assembly and texture upload per line. Compositing glyph
rasters on the GPU from an atlas, in draw order as `webWidgetTextFragment` composites slices,
would leave neither.

### H11: a line's layout does not depend on its phase

**Hypothesis.** A line's phase moves its x origin and decides which pixel its baseline rounds
to, and nothing else. The cluster offsets, laid out with CoreText, and each cluster's `CTLine`
can be made once per line and reused at every phase, removing most of the 155 µs of layout
H10b measured per moving line.

**Formal check.** In `rasterize`, the phase enters only the line's rectangle, its baseline
and the x at which each cluster is drawn. `clusterOffsets` and the cluster lines read the
text, font, color, synthesis and captured offsets, which the line key holds, and a `CTLine` is
immutable. The layouts are kept under the line key with its phase set to zero.

**Measurement.** H10b's moving lines, median of 30 frames after the first:

| Moving lines | neither cache (ms) | layout cache (ms) | glyph cache (ms) | both (ms) |
|---|---|---|---|---|
| 100 | 41.7 | 29.6 | 29.1 | 16.2 |
| 400 | 172.3 | 118.9 | 118.2 | 65.5 |

The renderer, text placement, font synthesis and font resolution suites passed, including the
comparison of a rasterizer that keeps glyph rasters and layouts across phases with fresh ones.

**Result.** Holds: with both caches a moving line costs about 0.16 ms per frame, 38 % of what
it did. What remains is assembling the coverage from glyph rasters and making a texture for
the line at each phase, which the 64 MB line cache then evicts.

**Concern for the next iteration.** Both remaining costs come from making a texture per line
and phase. Compositing glyph rasters on the GPU from one atlas, in draw order as
`webWidgetTextFragment` composites slices, would make a moving line cost only its draws. The
order of overlapping glyphs within one instanced draw, which the slices keep today, has to
hold there too.

### H12: lines drawn pixel for pixel can be composited glyph by glyph on the GPU

**Hypothesis.** A line drawn pixel for pixel needs no texture of its own. Its glyph rasters
(H10b) can sit in one atlas, and the line can be one instanced draw of its glyphs in the order
the coverage slices keep, each composited as one slice is. The canvas stays the same, and a
moving line costs only its draws.

**Formal check.** Slice k of a pixel holds the k-th glyph drawn over it, and
`webWidgetTextFragment` composites the slices in order, skipping zero coverage. Compositing
each glyph's raster over the pixel in the same order does the same, as long as fragments that
read the color attachment run in primitive order. Apple GPUs keep that order for overlapping
primitives, and the measurement checks it within one draw. Each composite rounds to 8 bits, so writing the canvas between glyphs loses
nothing. Past eight glyphs on a pixel the slices merge, which glyph by glyph compositing does
not; it is what Core Graphics does. Lines with color glyphs, and lines not drawn pixel for
pixel, keep their textures.

**Measurement.** A renderer drawing from the atlas and one drawing line textures rendered the
same lists at target scales 1 and 2 over 24 frames. The lists covered system-ui, Helvetica,
Hiragino Sans oblique and translucent, Times italic at opacity 0.5, Chalkduster synthetic bold
and bold oblique, a clip, an emoji line and two overlapping lines.

- With item offsets on the 1/64 target pixel grid, every canvas was byte for byte equal,
  including one draw per line against one draw per glyph.
- Off the grid, the line textures differ by a level or so: the texture is placed at the phase
  rounded down to 1/64 pixel, up to 1/64 pixel off a whole pixel, and sampled linearly
  (`abs(a - rint(a)) < 0.01` does not catch it). The atlas reads whole texels, so it draws what
  Core Graphics would at any phase.
- Glyphs past a line's box, as in a typeset line wider than WebKit's, are clipped by the line
  texture and drawn by the atlas.
- One pixel of translucent Chalkduster at opacity 0.5 kept an opaque page at alpha 255 from
  the textures and 254 from the atlas. `webWidgetCompositeText` computed the alpha term
  rint(alpha · a / 255) apart from e = rint(a · alpha / 255), and under opacity 0.5, where a is
  a half step, the two rounded apart in one of the two shaders. The alpha term is now e itself,
  which leaves an opaque page opaque; with it both paths are equal, and the comparison of text
  composited with Core Graphics' passed unchanged.

The WebKit pixel comparison passed with its baseline unchanged, as did the renderer, text,
font and overlay suites of the module tests.

Whole frames of `render`, 14 px system-ui lines of 37 glyphs into a 1280 × 720 viewport at a
target scale of 2, median of 30 frames, moving by 0.37 CSS px per frame or standing still:

| Lines | moving, textures (ms) | moving, atlas (ms) | still, textures (ms) | still, atlas (ms) |
|---|---|---|---|---|
| 100 | 20.2 | 6.2 | 1.45 | 1.17 |
| 400 | 76.4 | 22.7 | 75.4 | 2.3 |
| 1600 | 293.7 | 89.1 | 291.9 | 6.6 |

**Result.** Holds. The atlas makes moving text 3.3 times cheaper and lands glyphs exactly at
any phase. It also uncovered that still text past about 300 lines at a target scale of 2 was
rasterized again on every frame: their line textures exceed the 64 MB line cache, which then
evicts lines before they come round again. From the atlas, 400 still lines cost 2.3 ms instead
of 75 ms.

**Concern for the next iteration.** A moving line still costs about 57 µs per frame, 1.5 µs per
glyph. Its glyphs are placed again at every phase, building a glyph raster key with arrays and
a font hash for each one. Placing a line's glyphs from its layout, with only the bin and the
whole-pixel shift computed per phase, or computing them in the vertex shader, would leave
little more than the draw.

### H13: a moving line's cost is its glyph runs, read again at every phase

**Hypothesis.** H12 guessed that placing glyphs in the atlas is most of a moving line's 57 µs.
A profile of 400 moving lines over 62 frames, with clocks around each step, said otherwise:
laying out and drawing the clusters took 72% of the time spent getting lines, and placing
their glyphs 23%. The layout (H11) keeps a CTLine for each cluster, so at every phase each
cluster's glyph runs were read out again: their font and color from the run's attributes,
their glyphs and positions into new arrays, and the synthesis decided by the font's traits and
PostScript name. Keeping those runs in the layout leaves a phase only the origin to add.

**Formal check.** A run's font, glyphs, positions, color, oblique skew and bold impression
offsets depend only on the cluster's CTLine and the synthesis. Both come from the layout key,
which has every field of the line's key except its phase. The origin, which carries the phase,
is still added when the line is drawn, so every glyph is drawn at the same position as before.

**Measurement.** The renderer, text, font and overlay suites of the module tests passed, and
so did the atlas comparison of H12, byte for byte on the 1/64 grid at target scales 1 and 2.
The WebKit pixel comparison passed with its baseline unchanged.

Whole frames, measured as in H12:

| Lines | moving, textures (ms) | moving, atlas (ms) | still, textures (ms) | still, atlas (ms) |
|---|---|---|---|---|
| 100 | 16.9 | 3.3 | 1.45 | 0.85 |
| 400 | 63.9 | 12.0 | 63.0 | 2.3 |
| 1600 | 242.1 | 43.8 | 242.3 | 6.7 |

**Result.** Holds. Moving text from the atlas costs half what it did in H12, about 30 µs per
line, and the line textures also gain about a sixth.

**Concern for the next iteration.** Placing glyphs is now most of what is left. Each glyph
builds a glyph raster key with three arrays and hashes its font, and each impression maps its
positions into a new array. A key of fixed-size fields with an interned font, and looking up the
raster and its atlas slot together, should halve it again.

### H14: a glyph's raster is found by a key of a few integers

**Hypothesis.** H13 named building glyph raster keys as most of what is left. Clocks around
placing 400 moving lines' glyphs put building the keys at about 60 ns a glyph, and looking them
up at about 275 ns: finding the raster and then the atlas slot each hashed the key's three arrays
of transform, text matrix and fill color, and its font. Those depend only on the run, so
interning them once into a style id, and keying a glyph by its style id, glyph, bin and
vertical fraction, should halve placing a line's glyphs.

**Formal check.** Two old keys are equal when their font, transform, text matrix, fill, glyph,
bin and vertical fraction are equal. A style id stands for one font, transform, text matrix
and fill, so two new keys are equal in the same cases, as long as an id never comes to stand for
another style. Ids are counted up and never reused, also when the style table is cleared, so a
raster or atlas slot cached under an old id is never found for a new style. The bins depend
only on the font size and the transform, so they move into the style too. Each cluster is a
line of its own, so a run is mostly one glyph; consecutive runs with the same font and text
matrix reuse the previous style without a lookup.

**Measurement.** The renderer, text, font and overlay suites of the module tests passed, the
atlas comparison of H12 stayed byte for byte equal at target scales 1 and 2, and the WebKit pixel
comparison passed with its baseline unchanged.

Whole frames, measured as in H12:

| Lines | moving, textures (ms) | moving, atlas (ms) | still, textures (ms) | still, atlas (ms) |
|---|---|---|---|---|
| 100 | 16.5 | 2.5 | 1.38 | 0.80 |
| 400 | 62.2 | 7.9 | 62.4 | 2.3 |
| 1600 | 236.6 | 31.9 | 237.6 | 6.7 |

**Result.** Holds. Moving text from the atlas costs a third less than in H13, about 20 µs per
line, which is about 10 µs less spent placing glyphs. Line textures barely change, as most of
their time goes to compositing slices.

**Concern for the next iteration.** Outside placing glyphs, a moving line still costs about as
much again: its key, with its text, is hashed for the line cache and again for the layout, and
each phase collects its runs into layers and sorts them by impression before placing them. The
order and styles of a line's glyphs do not depend on its phase, so the layout could keep them
ready, leaving a phase only the bins, shifts and slots of its glyphs.

### H15: a line's glyphs can be planned once and placed per phase

**Hypothesis.** H14 named hashing a line's key twice, and collecting its runs at every phase,
as what is left outside placing glyphs. Clocks over the steady moving frames of 400 lines, per
line: building the key took 1.7 µs, finding the layout 0.3 µs, drawing the clusters' runs into
layers 3.6 µs, and placing the glyphs 6.9 µs. So the second hash costs little; collecting the
runs and placing the glyphs cost most. The order glyphs are composited in, and each glyph's
font, style, skew, cluster offset and impression offset, do not depend on the phase, so the
layout can keep them as a plan. A phase then computes only each glyph's position, bin and
shift. If the atlas slot also keeps the raster's offset, a glyph already in the atlas is found
with one lookup instead of two.

**Formal check.** The plan is built from the same draws `Layers` collects: each cluster's runs
in order, each run's impressions in order, ordered by one function both paths share, which
groups draws of one font and orders each group by impression. Each glyph's position is computed
with the same operations in the same order as drawing the runs into layers and reading them
back, so its key, bin and shift are the same. The style comes from the run's font, skew, scale
and fill, all of which the layout key fixes. A line with a color glyph gets an empty plan and
keeps its textures, as before. A slot is found by the same key as the raster it holds, and the
raster's offset does not depend on the shift, so the slot's copy of it is the raster's.

**Measurement.** The renderer, text, font and overlay suites of the module tests passed, the
atlas comparison of H12 stayed byte for byte equal at target scales 1 and 2, and the WebKit pixel
comparison passed with its baseline unchanged.

Whole frames, measured as in H12:

| Lines | moving, textures (ms) | moving, atlas (ms) | still, textures (ms) | still, atlas (ms) |
|---|---|---|---|---|
| 100 | 16.9 | 1.2 | 1.42 | 0.79 |
| 400 | 65.4 | 4.0 | 64.8 | 2.3 |
| 1600 | 249.3 | 13.8 | 249.2 | 6.6 |

**Result.** Holds. Moving text from the atlas costs half what it did in H14, about 10 µs a line,
and 400 moving lines cost less than twice as much as 400 still ones. Line textures are
unchanged, within run-to-run noise.

**Concern for the next iteration.** Before this change, about 6 µs of a moving line's 22 µs
went outside the rasterizer, and none of it changed here, so the renderer may now be most of
what is left. Each line still gets its own draw, its glyph quads are copied to move them by the
item's offset, and its key is rebuilt every frame, including when it stands still. Timing the
renderer's encoding apart from the rasterizer would show which of these to remove first.

### H16: what is left of a frame is the text lines' bookkeeping, not their draws

**Hypothesis.** H15 guessed that the renderer's work per line, one draw and a copy of its glyph
quads, is most of what is left. Clocks in a frame of 400 lines drawn from the atlas said
otherwise. Encoding the lines' draws took 0.2 ms; getting the lines took 2.8 ms moving and
0.9 ms still; committing and waiting for the GPU took 1.3 to 1.7 ms, of which 0.9 ms is spent
without any items, about half of it running the clear and the split into color and alpha. Per
line, reading its strings and parsing its CSS color took 1.5 to 1.7 µs, moving or still, which
is two thirds of a still line. The renderer keeps parsed colors, but the rasterizer parsed a
line's color again every frame. Keeping them should take about 0.6 ms off 400 lines.

**Formal check.** `WebWidgetColor(css:)` depends only on its string, so a parsed color, or nil
for unsupported syntax, can be kept by string and used again. The table is cleared past 4096
colors, as the renderer's is.

**Measurement.** The renderer, text, font and overlay suites of the module tests passed, the
atlas comparison of H12 stayed byte for byte equal at target scales 1 and 2, and the WebKit pixel
comparison passed with its baseline unchanged.

Whole frames, measured as in H12:

| Lines | moving, textures (ms) | moving, atlas (ms) | still, textures (ms) | still, atlas (ms) |
|---|---|---|---|---|
| 100 | 17.5 | 1.09 | 1.68 | 0.65 |
| 400 | 68.0 | 3.5 | 67.7 | 1.43 |
| 1600 | 257.3 | 12.0 | 257.0 | 4.4 |

**Result.** Holds. 400 still lines cost 1.4 ms instead of 2.3, and moving ones 3.5 ms instead of
4.0. Line textures did not gain, within run-to-run noise, as their frames are spent drawing
coverage.

**Concern for the next iteration.** A moving line still costs about 5 µs: about 1.7 µs to look
it up, insert it into the line cache and evict another, although a phase rarely comes back;
about 1 µs to prepare it, which resolves its font, makes a CGColor, and copies the font's
MATH table to find its descent; and about 2.2 µs to place its glyphs. The font, color and
descent do not depend on the phase, so the layout could keep them too. Of a still frame, about
0.9 ms does not depend on the items at all.

### H17: a line's layout can keep its preparation and its last placement

**Hypothesis.** H16 left a moving line with about 1.7 µs of line cache bookkeeping and about
1 µs of preparation. Every phase of a line placed in the atlas was looked up in the line cache,
missed, was inserted, and could evict another line, although a moving line's phase rarely comes
back. Its preparation resolved the font, made a CGColor and copied the font's MATH table to
find its descent, though none of these depends on the phase. If the layout keeps the font,
the opaque fill and the descent, and the line last placed in the atlas with its phase, a still
line is found with one lookup and a moving one skips the line cache.

**Formal check.** The layout key is the line key without its phase. The font is resolved from
the family, size, weight and style, the fill from the color, and the descent from the font, all
of which the layout key fixes, so they are the values the preparation computed. A kept
placement is used only at the phase it was placed at and only while its atlas texture is the
current one, which is the check the line cache made for lines in the atlas. A line placed in
the atlas is no longer inserted into the line cache, so the cache holds only line textures.
Its bytes now bound only those, and placements are bounded by the layout table's 4096 entries.

**Measurement.** The renderer, text, font and overlay suites of the module tests passed, the
atlas comparison of H12 stayed byte for byte equal at target scales 1 and 2, and the WebKit pixel
comparison passed with its baseline unchanged.

Whole frames swing by about 0.15 ms between runs, as most of a still frame is the fixed GPU work
that H16 found, so the lines alone were also timed: every item's `line(for:)` over the same
frames, median of 30 frames, H16 and H17 built and run back to back.

| Lines | moving, H16 (ms) | moving, H17 (ms) | still, H16 (ms) | still, H17 (ms) |
|---|---|---|---|---|
| 100 | 0.46 | 0.29 | 0.06 | 0.04 |
| 400 | 1.69 | 1.04 | 0.24 | 0.15 |
| 1600 | 7.00 | 4.31 | 0.96 | 0.59 |

Whole frames from the atlas, measured as in H12, H16 and H17 run back to back, three or four runs
each:

| Lines | moving, H16 (ms) | moving, H17 (ms) | still, H16 (ms) | still, H17 (ms) |
|---|---|---|---|---|
| 100 | 1.05 to 1.61 | 1.20 to 1.39 | 0.64 to 1.22 | 0.62 to 1.17 |
| 400 | 3.2 to 3.7 | 2.5 to 2.7 | 1.32 to 1.67 | 1.17 to 1.56 |
| 1600 | 10.9 to 11.4 | 7.6 to 9.9 | 4.3 | 3.9 |

**Result.** Holds. Getting a moving line costs about 2.6 µs instead of 4.2, and a still one
0.4 µs instead of 0.6. With 100 lines the whole frame is mostly fixed GPU work and the gain is
within its noise.

**Concern for the next iteration.** A still frame of 400 lines spends 0.15 ms on its lines and
over 1 ms waiting for the GPU, about 0.9 ms of which is spent without any items: a clear of
the canvas, the split into color and alpha, and a commit followed by a wait. Whether the split
can be folded into the canvas pass, and how much of the wait is scheduling rather than work,
is to be measured with GPU timestamps.

### H18: the split into color and alpha can be the last draw of the canvas pass

**Hypothesis.** H17 left about 0.9 ms of every frame that does not depend on the items. With
no items at 1280 × 720 and a target scale of 2, committing an empty command buffer and waiting
for it took 0.02 ms, so submission alone is cheap. A frame took 0.7 ms: about 0.13 ms from
commit to the GPU starting, 0.32 ms on the GPU, and 0.24 ms from the GPU finishing to the
waiting thread waking. Without the pass that splits the canvas into RGB565 color and R8 alpha,
the GPU took 0.03 ms, so the split was nearly all of the GPU's fixed work: it stored the RGBA8
canvas, read it back, and wrote the outputs. Drawn as the last draw of the canvas pass, reading
each pixel from the tile as text already does, the split would leave the canvas memoryless and
take most of the 0.3 ms away.

**Formal check.** Each draw in a pass that reads its color attachment sees every earlier draw
over the pixel, so the last draw reads the finished canvas. It reads the RGBA8 attachment as the
old pass read the stored texture, as unorm values converted to float, and computes the outputs
with the same operations. Every pipeline of the pass declares the two output attachments with
nothing written to them, and the split writes nothing to the canvas. The outputs are written
whole, so they need no load. A renderer that tests read the canvas from keeps it stored.

**Measurement.** The old split pass, run over the kept canvas, and the new last draw gave byte
for byte equal outputs at target scales 1 and 2, over an opaque, a translucent and a
transparent page with all 256 alpha values. The renderer, text, font and overlay suites of the
module tests passed, the atlas comparison of H12 stayed byte for byte equal, and the WebKit pixel
comparison passed with its baseline unchanged.

Empty frames, median of 60, each probe run on its own (Swift Testing runs tests in parallel, and
two probes sharing the GPU inflate each other's GPU time):

| Size | wall, before (ms) | wall, H18 (ms) | GPU, before (ms) | GPU, H18 (ms) |
|---|---|---|---|---|
| 1280 × 720 at 1 | 0.45 | 0.35 to 0.44 | 0.10 | 0.04 to 0.09 |
| 1280 × 720 at 2 | 0.68 to 0.69 | 0.46 to 0.67 | 0.32 | 0.14 to 0.30 |
| 1920 × 1080 at 2 | 1.08 to 1.09 | 0.66 to 1.04 | 0.68 | 0.30 to 0.64 |

Whole frames of the lines from the atlas, measured as in H12 without a stored canvas, two runs
each, before and after run back to back:

| Lines | moving, before (ms) | moving, H18 (ms) | still, before (ms) | still, H18 (ms) | GPU still, before (ms) | GPU still, H18 (ms) |
|---|---|---|---|---|---|---|
| 100 | 1.41 to 1.42 | 0.92 to 1.27 | 1.18 to 1.19 | 0.68 to 1.04 | 0.71 | 0.28 to 0.59 |
| 400 | 2.57 to 3.34 | 2.48 to 2.56 | 1.19 | 1.11 to 1.13 | 0.57 to 0.58 | 0.53 |
| 1600 | 7.76 to 7.95 | 7.52 to 7.80 | 3.92 | 3.83 to 3.84 | 2.01 | 1.96 |

**Result.** Holds for the work: the GPU does less in every run, and the canvas, 14.7 MB at
2560 × 1440, is neither written nor read back on any frame. How much less time that takes is
not predictable. The same frame's GPU time differed by a factor of two between runs, and 100
lines took more GPU time than 400, which fits the GPU clocking down under light work. Runs
with the canvas stored gave 100 still lines 0.76 ms before the change and 1.1 ms after, though
the GPU did less. So a light frame's time follows the GPU's clock more than its work.

**Concern for the next iteration.** The frame still waits for the GPU synchronously, and about
0.37 ms of an empty frame is the commit reaching the GPU and the waiting thread waking. Handing
the output on before the GPU finishes, ordered for the compositor by a shared event, would take
that off the render queue, but it changes when a texture may be reused and read. Whether the
GPU's clock state can be held steady enough to measure light frames needs settling first.

### H19: under the app's pacing, the wait for the GPU does not bound the frame rate

**Hypothesis.** H18 left the renderer waiting for the GPU on every frame, about 0.37 ms of an
empty frame, and found that back-to-back frames run at clocks that follow their own load. The
app does not render back to back: a Web Widget renders one frame at a time, at its frame rate,
and the render queue is idle between frames. Under that pacing the wait should cost the same
fraction of a frame, and handing the output on before the GPU finishes should be worth doing
only if a frame's capture and render come close to its interval.

**Formal check.** `WebWidgetOverlayRuntime.runFrames` starts a frame at the pacer's deadline,
captures it on the main actor, awaits the render on the worker's serial queue, publishes the
texture, and only then waits for the next deadline. One frame is in flight, so the render's
wait delays the publication of its own frame and never the start of the next, as long as
capture and render fit in the interval. Not waiting would take that delay off each frame's
latency but would not raise the frame rate. Nothing here can change a pixel, so there is
nothing to check for exactness.

**Measurement.** The 1280 × 720 frames of H12 at a target scale of 2, rendered on a
user-initiated thread as the worker's queue is, back to back or each at the next deadline of a
30 or 60 fps clock; medians of 30 frames. The phases are from the command buffer's GPU start
and end times around its commit and wait.

| Lines | still, back to back (ms) | still, 30 fps (ms) | still, 60 fps (ms) | moving, 60 fps (ms) |
|---|---|---|---|---|
| 0 | 0.64 | 1.35 | 1.24 | 1.25 |
| 100 | 1.35 | 2.09 | 2.07 | 3.47 |
| 400 | 1.29 | 4.66 | 4.65 | 5.19 |
| 1600 | 3.86 | 10.0 | 10.5 | 7.7 |

Still frames at 60 fps, split by phase:

| Lines | commit to GPU start (ms) | GPU (ms) | GPU end to wake (ms) | the rest, on the CPU (ms) |
|---|---|---|---|---|
| 0 | 0.59 | 0.30 | 0.27 | 0.08 |
| 100 | 0.60 | 0.59 | 0.27 | 0.61 |
| 400 | 0.64 | 1.65 | 0.28 | 2.09 |
| 1600 | 0.71 | 6.12 | 0.30 | 3.31 |

Back to back, 400 still lines spent 0.13 ms reaching the GPU, 0.60 ms on it, and 0.35 ms on the
CPU. A thread at the test's default priority gave paced still frames within 0.4 ms of these. The
renderer before H18, run under the same pacing right before H18's, took 1.35 to 1.39 ms for an
empty frame against 1.23 to 1.34 ms, 2.25 to 2.33 ms for 100 still lines against 2.15 to 2.23
ms, and was within run-to-run noise of it at 400 and 1600 lines.

**Result.** Holds. Under the app's pacing, waiting costs about 0.9 ms of each frame, 0.6 ms to
reach the GPU and 0.3 ms to wake, and delays only that frame's publication: 400 lines take
4.7 ms of a 16.7 ms interval at 60 fps. The pacing matters more than the wait. Paced frames cost
two to three times the back-to-back ones, on the CPU as much as on the GPU, which fits both
clocking down between frames, and the GPU's time varied from 1.96 to 6.1 ms for the same 1600
lines. So back-to-back measurements, used since H9, rank changes correctly but understate what
a frame costs in the app, and H18's gain is about 0.1 ms per frame there.

**Concern for the next iteration.** Since every paced frame pays clock ramp-up on both
processors, the cheapest frame is one not rendered. A still overlay, such as a chat that has not
moved, sends the same list frame after frame, and comparing a list's items, glyphs and strings
with the last one costs microseconds where rendering costs milliseconds. An equal list could
publish the last texture again, as long as nothing else that the frame draws has changed: an
image that has loaded since the last frame draws differently from the same list.

### H20: an unchanged list can publish the last frame again

**Hypothesis.** A frame's output depends only on its list, its size and scale, and the images
the list names. If the list, size and scale equal the last frame's, and the last frame drew every
image, the renderer can return the last output texture without encoding anything, and still
frames under the app's pacing then cost microseconds instead of milliseconds.

**Formal check.** The renderer reads nothing else that changes between frames: fonts, glyph
rasters and the atlas are caches whose contents do not change what is drawn, and the canvas is
cleared to the list's color every frame. Images are the exception, because a source not yet
loaded is skipped and drawn once it arrives, so a frame that skipped one is never kept. Lists
are compared by the bytes of their items and glyphs and by their strings and canvas color.
Padding bytes or a negative zero that differ only make an equal list render again; they never
make different lists compare equal. The kept output holds a reference, so the output pool cannot
hand it to a later frame and overwrite it while it may still be returned. A list that changes
pays one comparison, which stops at the first differing byte or at a different item count.

**Measurement.** The paced frames of H19 at 60 fps and back to back, renderers before and after,
each run alone; medians of 30 frames.

| Lines | still, back to back, before (ms) | after (ms) | still, 60 fps, before (ms) | after (ms) | moving, 60 fps, before (ms) | after (ms) |
|---|---|---|---|---|---|---|
| 0 | 0.85 | 0.000 | 1.25 | 0.007 | 1.08 | 0.01 |
| 100 | 1.10 | 0.003 | 2.11 | 0.018 | 2.71 | 2.36 |
| 400 | 1.39 | 0.010 | 4.33 | 0.051 | 4.67 | 4.69 |
| 1600 | 3.88 | 0.030 | 10.1 | 0.131 | 7.90 | 7.99 |

The slowest still frame at 60 fps after the change took 0.21 ms at 1600 lines. Moving frames
stayed within run-to-run noise. The renderer tests and the hosted pixel comparison with WebKit
pass, and a new test checks that an equal list returns the same texture, that a different list
or scale does not, and that a list whose image is still loading renders again.

**Result.** Holds. A still overlay now costs 0.1 ms or less per frame at up to 1600 lines,
instead of 1.2 to 10 ms, and frees the GPU of the canvas pass entirely. Moving lists pay nothing
measurable for the comparison.

**Concern for the next iteration.** The gain needs the whole list to be equal. A chat that
receives one message, or a clock whose seconds tick, changes the list in a few items while most
of the canvas stays as it was, and such a frame still renders every line and pays H19's paced
cost in full. Whether the unchanged part of a canvas can be kept between frames, and whether
drawing only what changed costs less than drawing everything once the clocks have ramped down,
needs measuring: the pass's fixed costs may dominate a frame that changes a little.

### H21: a frame that changes a few items can draw only where they are

**Hypothesis.** When a list differs from the last frame's in a few items, such as a clock's
text, the frame's pixels differ only where those items were drawn or are drawn now. Copying the
last output and drawing only the items that touch that rectangle gives the same pixels as drawing
everything, and under the app's pacing it costs much less than a full frame.

**Formal check.** Every draw composites into the canvas pixel by pixel, in paint order, from the
pixel below it and the item's own data, and the split converts each pixel by itself. So a pixel
outside every changed item's old and new extent is drawn by the same unchanged items in the same
order as last frame, and the copy of the last output is already its value. Inside the rectangle,
every item that can touch it is drawn, in order, from a canvas cleared to the same color, which
is what a full frame does there. An item's extent is conservative: a box or image is the quad its
shader draws, grown by the same margin; a text line is its texture's rectangle joined with its
glyph quads; either is transformed by the item's matrix, scaled, and grown by a pixel more. A
non-finite transform gives an unbounded extent and a full frame. Items are matched by index, so
the comparison ignores string and glyph indices, which shift as other items change, and compares
the strings and glyphs they name instead. Lists with different item counts, canvas colors, sizes
or scales are drawn in full, as are frames after one that skipped an image still loading. The
scissor applies to the split too, so the output outside the rectangle keeps the copied pixels.

**Measurement.** The paced probe of H19 at 1280 × 720 and a target scale of 2, with one change:
a 20 px clock text in the top right corner. In frames 1 to 30 every line moves by 0.37 CSS px
and the clock ticks. In frames 33 to 61 only the clock ticks. Medians of each range, two runs,
partial frames off and on.

| Lines | ticking, 60 fps, full (ms) | ticking, 60 fps, partial (ms) | ticking, back to back, full (ms) | partial (ms) |
|---|---|---|---|---|
| 0 | 1.98, 2.20 | 2.08, 2.06 | 0.59, 0.81 | 0.69, 0.88 |
| 100 | 2.76, 2.62 | 2.10, 2.10 | 1.53, 1.37 | 0.68, 0.68 |
| 400 | 4.72, 4.84 | 2.50, 2.79 | 1.80, 2.08 | 0.59, 0.59 |
| 1600 | 7.62, 11.2 | 3.11, 2.34 | 4.15, 4.24 | 1.16, 1.16 |

The rectangle around the clock was 22,074 target pixels, 0.6% of the target. Moving frames were
drawn in full and took 7.91 and 8.04 ms without partial frames and 7.88 and 8.33 ms with them
at 1600 lines back to back, and 7.89 and 8.25 ms against 7.89 and 8.21 ms at 60 fps. Fewer lines
differed by up to 1.4 ms in either direction, more than the comparison could cost or save, so
run order rather than the change. A first version took the extent of every glyph quad separately
and cost moving frames 1.4 ms at 1600 lines; taking the glyphs' bounds first and transforming
them once, and stopping the comparison once the changes cover half the target, removed that.
A new renderer test draws a ticking clock, a moving box and still lines at scales 1 and 2 with
and without partial frames and finds the outputs byte for byte equal, and the frame that adds a
line drawn in full. The renderer tests and the hosted pixel comparison with WebKit pass.

**Result.** Holds. A frame in which a clock ticks over 400 still lines now takes about 2.5 ms at
60 fps instead of 4.8, and over 1600 lines about 2.3 to 3.1 ms instead of 7.6 to 11. With no
lines, the copy of the output costs about 0.1 ms. What remains, about 2 ms at 60 fps, is what
the clock alone costs drawn in full, 2.0 to 2.2 ms: submitting and waiting for the GPU at lowered
clocks. Back to back, 1600 lines add about 0.5 ms over none, most of it the comparison.

**Concern for the next iteration.** Items are matched by index, so a chat that appends a message
changes the item count and is drawn in full, and one that scrolls moves every line. Both are
common in overlays. Matching items by content where the counts differ, for example by the
longest common prefix and suffix, would keep a new message at the bottom of a chat to its own
rectangle, but a scroll still moves everything. Whether a chat's update is usually an append, a
scroll, or both, needs a look at real pages before it is worth building.

### H22: a chat's updates fit partial frames once they need no copy

**Hypothesis.** H21 left chats that append or scroll drawn in full. Matching items by content
would help only if those updates are a real share of a chat's frames, so the first question is
what a chat's list does when a message arrives. Measured on captured lists, it turned into a
second question: whether H21's partial frames help a chat at all, since a chat's list is light
and every partial frame copies the whole output first.

**Formal check.** Four chat pages in common layouts, captured by `WebWidgetHost` at 60 fps for
200 frames, with a new message every second and a clock beside the chat: a list anchored to the
bottom (`position: absolute; bottom`), the same with a 0.3 s slide-in animation on each message,
a fixed box with `display: flex; justify-content: flex-end`, and a list anchored to the top. The
frames' lists were compared with the previous frame's, and items were matched by content in
order.

| Page | frames unchanged | frames changed, same count | frames that add a message |
|---|---|---|---|
| bottom | 197 | 0 | 3 |
| bottom, animated | 125 | 72 | 3 |
| flex | 197 | 0 | 3 |
| top | 197 | 0 | 3 |

A new message moved every older item of the bottom and flex chats by one offset, a whole number
of CSS pixels (30 and 48 px, 34 and 52 px), and moved none of the top chat's. The animation
changed only the new message's items. So the frames H21 draws in full are the three arrivals,
1.5% of frames, and matching by content could save under a millisecond on each: not worth
building. The frames that matter are the animation's, which H21 already draws in part.

**Measurement.** The captured lists replayed through the renderer at 1280 × 720 and a target
scale of 2, paced at 60 fps, with the last output held as the compositor holds it. Runs of the
same renderer varied by up to 70%, so each run alternated blocks of 200 frames between a
renderer drawing in full and one drawing in part, four blocks each, and summed all but each
renderer's first. In two runs of the animated chat, H21's partial frames, which copy the last
output, took 359 and 476 ms against 341 and 433 ms drawn in full: 5 and 10% slower. The copy
and the load of the output cost more than drawing 50 items.

So the copy was removed. Each pooled output now remembers the frame it holds, and a frame
compares its list with the frame held by the output it reuses, an older one than the last
frame, then draws only the changed rectangle over the pixels the output keeps. No copy is made;
the pass loads the output instead of discarding it. The same two-run comparison then gave 297
and 342 ms against 368 and 428 ms in full: 19 and 20% faster. The other chats drew no partial
frames and stayed within noise. H21's ticking clock, with the output held, took 1.16 to 1.47 ms
at 60 fps at every line count up to 1600, against 1.43 to 9.9 ms in full and 2.1 to 3.1 ms with
the copy.

**Formal check of the change.** An output that a store, snapshot or compositor command still
references is never reused, so the pixels of a reused output are those of the frame it records.
The record is cleared when the output is taken and set only after its render completes with
every image drawn, so a failed render, or one that skipped an image, leaves none. Outputs of
another size are dropped from the pool with their records. The comparison is the one of H21,
against the held frame instead of the last. The renderer test now also holds the last two
outputs, so each frame reuses the output three frames back and draws the union of three frames'
changes, and still matches drawing in full byte for byte. The renderer tests and the hosted
pixel comparison with WebKit pass.

**Result.** Holds, after the change. Chats change little: whole frames are unchanged most of the
time, and animations change a few items, which now cost less in part than in full even for a
light list. Arrivals that move the whole chat are rare enough to draw in full.

**Concern for the next iteration.** Each partial frame still loads and stores the whole output,
about 11 MB at 2560 × 1440, and the clock-only frame's 1.2 ms is mostly the paced submission.
Whether the GPU skips tiles that no draw touches, or whether a smaller pass over just the
rectangle would cost less, is unknown. Every other part of a still frame is now gone, so the
remaining cost of a frame is the round trip to the GPU itself.

### H23: a partial frame does not pay for the whole output

**Hypothesis.** H22's partial frames load and store the whole output, because Metal's load and
store actions apply to a whole attachment and a scissor limits only what draws touch. If the GPU
moves every tile, a partial frame costs the output's size in memory traffic, 11 MB at 2560 ×
1440 and 25 MB at 3840 × 2160, and a pass the size of the damage, copied into the output by a
blit, would cost less.

**Formal check.** Metal documents load and store actions per attachment and promises nothing
about tiles that no draw reaches, so the code cannot settle it; only a measurement can. Nothing
in the renderer contradicts the hypothesis: the output attachments load and store, and the
split's full-screen triangle is clipped by the scissor like every item.

**Measurement.** A probe of Metal alone, with the renderer's three attachments (a memoryless
`rgba8Unorm` canvas cleared and discarded, a `b5g6r5Unorm` color and an `r8Unorm` alpha output
that store), drew one full-screen triangle paced at 60 fps. It compared four passes: a full frame
that does not load, a partial frame that loads under a 280 × 80 px scissor (a clock's damage at
scale 2), the same under a 1 px scissor, and a 280 × 80 px pass followed by a blit of both
outputs into place. Eight blocks of 60 frames per pass were interleaved and the first block
dropped. The median GPU times (`gpuEndTime − gpuStartTime`) of two runs agreed within 0.003 ms:

| Output | full | partial, 280 × 80 | partial, 1 px | small pass and blit |
|---|---|---|---|---|
| 1280 × 720 | 0.091 ms | 0.030 ms | 0.026 ms | 0.044 ms |
| 2560 × 1440 | 0.295 ms | 0.033 ms | 0.033 ms | 0.042 ms |
| 3840 × 2160 | 0.643 ms | 0.056 ms | 0.055 ms | 0.045 ms |

The full frame grows with the area, as storing every tile must. The partial frame does not: at
2560 × 1440 it is a ninth of the full frame and no slower than a 1 px scissor, so the GPU skips
the load and store of tiles that no fragment reaches. What remains grows by 0.02 ms from 1280 ×
720 to 3840 × 2160, a per-tile walk rather than memory traffic. The small pass with a blit saves
0.01 ms of GPU time at 3840 × 2160 and loses it at smaller sizes, and with its second encoder it
took 0.1 ms longer from encoding to completion at every size. The wall time from encoding to completion was 1.07 to 1.11
ms for every partial pass, against 0.03 to 0.06 ms of it on the GPU.

**Result.** Refuted. A partial frame pays for the tiles it touches, not for the whole output, so
the renderer stays as it is.

**Concern for the next iteration.** About 1 ms of a still frame's 1.1 ms is neither the CPU's
encoding nor the GPU's work: it is the time between committing a command buffer and
`waitUntilCompleted` returning on the calling thread. Whether the renderer needs to block on that
at all, or could hand the compositor an output whose work is still in flight and let the GPU
order it, is the next question.

### H24: the wait for the GPU is not worth removing

**Hypothesis.** The renderer commits each frame and blocks in `waitUntilCompleted`, and on a
still frame that wait is about 1 ms of the frame's 1.1 ms. Returning the output while its work
is in flight would cut that from every frame.

**Formal check.** The wait buys three things. The compositor samples the published output from
its own command queue, and nothing orders that queue after the renderer's, so an output returned
early would need an `MTLSharedEvent` that the renderer signals and the compositor encodes a wait
for. The renderer reads the command buffer's status to drop a failed frame and to record the
frame an output holds (H22), so both would move into a completion handler, after the output is
already published. And the pool reuses an output once nothing references it, which would no
longer mean its last render has finished. The wait does not cost a frame: `runFrames` is one
frame at a time, a capture with deltas is about 0.3 ms (H7c), and with the render about 1.3 ms
of a 16.7 ms period. It blocks the render queue's thread without using the CPU. So removing it
can only make a frame's output appear sooner, and it is worth the changes above only if most of
the wait is something the compositor would not pay anyway.

**Measurement.** A probe of Metal alone ran H23's partial pass at 2560 × 1440 and took the
command buffer's host-time stamps against the time of `commit` and the time the wait returned,
at 60 fps and back to back, waiting with `waitUntilCompleted` or with a completed handler and a
semaphore. A second command queue optionally stood in for the compositor, drawing five 3840 ×
2160 passes every 16.7 ms (6 to 9 ms of GPU time). Medians of 240 frames:

| Pacing | other queue | commit to GPU start | GPU | GPU end to return | total |
|---|---|---|---|---|---|
| back to back | idle | 0.11 ms | 0.03 ms | 0.21 to 0.24 ms | 0.35 to 0.38 ms |
| 60 fps | idle | 0.56 to 0.64 ms | 0.04 ms | 0.28 to 0.31 ms | 0.88 to 0.96 ms |
| 60 fps | busy | 0.29 to 0.62 ms | 0.03 to 1.18 ms | 0.29 to 0.34 ms | 0.79 to 1.95 ms |

At 60 fps, two thirds of the wait is before the GPU starts, as the GPU wakes from idle between
frames, and a third is the notice of completion reaching the thread; the GPU's work is 0.04 ms.
A completed handler is notified no sooner than `waitUntilCompleted`. A busy GPU removes neither:
the start is still 0.3 to 0.6 ms away, and a pass that lands behind the other queue's waits for
it.

**Result.** Refuted. The wait is the GPU's latency, which the compositor's own sampling would
then wait for in turn, plus a 0.3 ms notice. Returning early could publish an output up to 1 ms
sooner, which at 60 fps shows it a compositor frame earlier about one time in 17, and needs a
cross-queue event, failures handled after publication, and a pool that tracks completion. The
renderer keeps waiting.

**Concern for the next iteration.** Each part of the renderer has now been measured on its own
with synthetic or replayed lists. What a real page costs from tick to published output, with the
capture, the render worker hop and the publication together, is unmeasured, so the next
iteration should time the whole frame loop on real pages and find its largest part.

### H25: the page tick, not the renderer, breaks the frame budget of animated pages

**Hypothesis.** On real pages every frame of the loop fits its 16.7 ms period at 60 fps, and its
largest part is the capture, not the render.

**Formal check.** `runFrames` does one frame at a time: it sleeps to the frame's deadline,
awaits `renderFrame` (the tick and the capture), hops to the render worker, and publishes. Each
part can be timed from the main actor in the same order, with the production
`WebWidgetHost`, `WebWidgetRenderWorker` and `WebWidgetPublicationBoard`. WebKit runs only in
the app host, so the probe ran as a hosted test, in the Debug build that the hosted tests use.

**Measurement.** Four pages at 1280 × 720 and scale 2, paced at 60 fps for 6 s, the first
second dropped: H22's bottom-anchored chat with and without its slide-in, 300 boxes each
rotating by a CSS animation, and a 32 px counter rewritten by requestAnimationFrame over 100
static lines. Medians, with frames whose late start plus work exceeded 16.7 ms out of 300:

| Page | items | capture | render | publish | whole | over budget |
|---|---|---|---|---|---|---|
| chat | 66 | 1.69 ms | 0.11 ms | 0.02 ms | 1.83 ms | 1 |
| chat, animated | 66 | 1.80 ms | 0.13 ms | 0.02 ms | 2.11 ms | 3 |
| 300 boxes | 300 | 100.9 ms | 2.64 ms | 0.00 ms | 103.6 ms | 300 |
| counter | 203 | 5.89 ms | 2.59 ms | 0.00 ms | 8.47 ms | 0 |

The boxes broke the budget on every frame, and `advance(to:)` alone, which ticks without
capturing, took as long as `renderFrame`: 4.0, 13.3, 46.0 and 177 ms for 50, 100, 200 and 400
boxes. The tick was quadratic in the number of animations. `clock.js` set each animation's start
time and then read its play state and computed timing before moving to the next, so every read
after a write updated every animation again.

So the tick now reads every animation's play state, then writes every start time, then reads the
results and sends events, rechecking the play state in case an earlier event's handler cancelled
the animation. It is also what the HTML rendering update does: it updates every animation, then
dispatches their events, so a handler now sees all animations at the new time instead of the
ones before its own. `advance(to:)` then took 0.49, 0.84, 1.46 and 3.10 ms for 50 to 400 boxes,
linear, and the frame loop again:

| Page | capture | render | whole | over budget |
|---|---|---|---|---|
| chat | 1.46 ms | 0.11 ms | 1.58 ms | 3 |
| chat, animated | 1.51 ms | 0.13 ms | 1.71 ms | 1 |
| 300 boxes | 5.01 ms | 3.06 ms | 8.07 ms | 2 |
| counter | 5.78 ms | 2.64 ms | 8.44 ms | 0 |

The few frames still over budget start about 2 ms late, as every frame does from the sleep, and
then pay a full capture of 10 to 11 ms where a chat message arrives, or a late start of up to 20
ms.

**Formal check of the change.** No script runs between the first two passes, so the play states
read first are those the old loop read before each write, and writes go only to animations that
were not idle or paused. Events are sent in the same order, and an animation cancelled by an
earlier handler is dropped as before. `WebWidgetHostTests.pageTimeAdvancesOnlyThroughTheHost`,
whose sandboxed iframe chains a timer, a transition's end, an animation and its end, fails under
`swift test` in this environment with WKErrorDomain 5 before and after the change; ported to the
app host it passed with the change. The other package tests and the hosted tests, with the pixel
comparison, pass.

**Result.** Partly refuted. On chats the hypothesis holds: the capture is the largest part, at
about 1.5 ms, and the render a tenth of it. On animated pages the largest part was the tick,
quadratic in the number of animations, until the change made it linear. The renderer is the
second part on every page.

**Concern for the next iteration.** The counter page captures 5.8 ms on every frame, because
text that changes every frame defeats partial captures, and a chat's arrival pays a full capture
of 10 to 11 ms. Both are in the Debug build, where the Swift side of the capture is not
optimized, so the next iteration should split a full capture into its script and Swift parts in
an optimized build before choosing what to cut.

### H26: a full capture is the script's text measurement, which can be kept between captures

**Hypothesis.** A full capture's cost is in the script that extracts the list, not in the
transfer or the Swift decode, once Swift is optimized.

**Formal check.** A full capture is one `callAsyncJavaScript` call that ticks the page, extracts
the list, encodes and packs it, and returns it, then a decode in Swift. The parts can be timed
in the capture world's script and around the call. The probe ran under `swift test` in release
with testing enabled, on pages without iframes, which `swift test` can capture here. The capture
world's `performance.now()` counts whole milliseconds, so script parts were timed as averages
over repeated calls.

**Measurement.** Full captures at 1280 × 720, medians of 120 frames in release:

| Page | items | whole | extract | encode | transfer | decode (Debug) |
|---|---|---|---|---|---|---|
| chat | 64 | 1.17 ms | 1 ms | under 1 ms | 0.14 ms | 0.005 ms (0.05 ms) |
| counter over 100 lines | 203 | 4.29 ms | 3 ms | under 1 ms | 0.44 ms | 0.04 ms (0.35 ms) |
| 400 one-line paragraphs | 803 | 15.6 ms | 14 ms | 1 ms | 0.97 ms | 0.09 ms (1.48 ms) |

The extraction is the capture. Running it 40 times in one call with parts switched off, on the
400 paragraphs: 13.3 ms whole, 1.9 ms after each text node's own rect list, 1.25 ms with no text
read at all, and 1.2 ms of grapheme segmentation. A one-line node runs no binary search, so the
rest, 8.6 ms, was one read: the rect of its first cluster, which gives the line's top, height
and start. A rect of part of a node cost 19 µs on these 60-character lines whether the part was
1 or 10 characters, 6 to 8 µs on the chat's shorter lines, and the node's own rect list 0.6 µs:
WebKit measures the whole run for any part of it.

The row's rect from the node's list cannot stand in for the cluster's. Over 789 lines in 16
fonts, with fallback, emoji, CJK, mixed sizes and wrapping, 150 lines without a leading space
started about 1 px away from the row's rect, and most differed in top or height by up to 0.014
px.

But the full captures that matter repeat that read for text that has not changed: a counter's
page captures in full every frame, and each capture reads every static line again. So a text
node's lines are now kept and reused while its text, the style properties that place text
(`font` and the font, spacing, alignment, transform, direction and white-space properties), its
map, and every rect of its node's list are unchanged; only that list is read again. A font load
drops them all. The same holds for text read a cluster at a time.

| Page | before | after |
|---|---|---|
| chat, message every 0.5 s, p90 | 2.14 ms | 1.12 to 1.36 ms |
| counter over 100 lines | 4.20 ms | 1.60 ms |
| counter over 100 lines, whole frames | 4.19 ms | 1.60 ms |
| 400 one-line paragraphs, whole frames | 15.6 ms | 5.29 ms |
| 16-font corpus with a mutating line, p90 | 19.1 ms | 6.8 to 7.0 ms |

Medians of two runs each, alternated.

**Formal check of the change.** Within a node's line boxes, a cluster's rect follows from the
node's text, the font it is shaped with and the properties that space it; the line boxes' rects
fix where the runs start, and the map is applied after. A line box that moves, wraps or changes
width changes the node's list, so its lines are read again. Fonts that load under the same
family name are the one change to shaping that none of the keys sees, and they drop the cache.
Every frame of the five pages above, 121 per page, was byte for byte the same list with and
without the change. A new test, `reusedTextLinesMatchAFreshCapture`, changes text, color, letter
spacing, position, font, width and rotation one at a time and requires each capture to match a
fresh host's exactly; with the rects left out of the key it fails. The package tests, except
the two iframe tests that fail under `swift test` here before and after (H25), and the hosted
tests with the pixel comparison pass.

**Result.** Holds: a full capture is the script, and in it the measure of text. Swift's decode
is under 0.1 ms in release. Keeping text lines between captures cuts full captures of mostly
unchanged text by 60 to 66%.

**Concern for the next iteration.** A chat's full capture in release is about 1.2 ms, so the 10
to 11 ms frames H25 saw when a message arrived are not the extraction of 66 items: whether they
are WebKit's own style and layout after the insertion, which the first read pays, or the Debug
build, is unknown. The 400 paragraphs still cost 5.3 ms in full, now spread over computed style,
boxes, encoding and transfer.

### H27: a chat's arrival frame is text read again because every line moved

**Hypothesis.** A chat's slow frame when a message arrives is WebKit's style and layout after
the insertion, which the capture's first read pays, not the capture's own work.

**Formal check.** The arrival runs in the tick, as the page's timer, and the capture follows.
Forcing layout between them, with `document.body.offsetHeight` in a separate call, puts WebKit's
layout outside the capture, so the capture's time on an arrival frame is then its own. The probe
ran in release under `swift test`, paced by 16 ms sleeps, on H25's chat with a message every
second.

**Measurement.** On six arrivals per chat, with and without the slide-in, the tick took 0.7 to
3.6 ms, the forced layout 0.3 to 2.0 ms, and the capture after it 3.9 to 8.4 ms, against a
median of 0.8 ms on other frames. Counters in the script showed every text node missing H26's
line cache on an arrival (17 to 29 nodes) and the misses alone taking 2 to 4 ms, far more per
character than the 0.3 µs of H26: the first rect of part of a node read after layout changed
costs much more than later ones. They missed because the new message moved every older line up
by the same offset, which changes every rect of their line boxes.

**Result.** Refuted: layout is the smaller part, and the capture pays for reading again lines
that only moved.

**Change.** When a node's rects all moved by the same offset, unchanged in size, and its map is
the identity or a translation by whole layout units (1/64 px), its lines are reused moved by that
offset. Under such a map a line's coordinates are its rects' coordinates less a whole number of
layout units, and rects are in layout units, so the moved lines are exactly the ones a fresh read
gives; under other maps the lines are read again, as before.

Arrival frames on a chat with CJK, emoji and letter-spaced messages, paced, six arrivals each,
two runs alternated (medians):

| Chat | before | after |
|---|---|---|
| plain | 14.2 to 14.3 ms | 8.1 to 8.4 ms |
| with slide-in | 14.3 to 14.4 ms | 11.2 ms |
| in a box at a fractional position | 14.2 ms | 8.2 to 8.7 ms |
| translated 10.5 px | 14.9 to 15.4 ms | 8.9 to 9.7 ms |
| translated 10.3 px, not reused | 14.6 to 15.2 ms | 14.2 to 15.4 ms |

Other frames stayed at 1.05 to 1.12 ms, and every one of the 361 lists per chat was byte for
byte the same with and without the change. One arrival per run took 25 to 36 ms in both.

**Formal check of the change.** `reusedTextLinesMatchAFreshCapture` now also moves the text at a
fractional percentage, under a translation of 10.5 px and of 10.3 px, and under a rotation, and
still requires each capture to match a fresh host's exactly. Lines shifted by a wrong offset fail
it. With the restriction to whole layout units removed it still passed, so the test cannot show
the restriction is needed; it stays because without it the sums are not exact in general. The
package tests, except the two iframe tests that fail under `swift test` here (H25), and the
hosted tests with the pixel comparison pass.

**Concern for the next iteration.** An arrival still costs about 8 ms, of which the new message's
own text is two nodes. Where the rest goes is unmeasured; computed style and boxes read again for
every element after the insertion are the likely part. And one arrival in each run takes 25 to
36 ms whichever version runs, which the medians hide.

### H28: what an arrival still costs is idleness, not the capture's work

**Hypothesis.** An arrival's remaining 8 ms is the capture reading computed style and boxes
again for every element after the insertion invalidated them.

**Formal check.** A second `extract()` right after the capture's own, in the same call, pays no
invalidation, so the difference between the two is what the first reads pay. Splitting a frame
from Swift into the tick, a forced layout, a forced style read of every element and the capture
separates WebKit's work from the capture's.

**Measurement.** In release, H27's chat paced by 16 ms sleeps, arrivals in order over 10 s, two
runs. The capture's own extraction took 2 to 5 ms of a 7 ms arrival and the second one under 1
ms, with three text nodes read (the name, the message and the clock). Two kinds stood apart:

- The arrival at 2 s took 25 to 32 ms in both runs, nearly all in extraction. It was the first
  message with both 文字 and 😀. Variants with only one of them did not have it, and in a page
  that showed 文字, 😀 and 文字😀 from the start the same message arrived in 7 to 9 ms like any
  other: it is WebKit's first use of that fallback, paid once per page by whichever read comes
  first.
- Letter-spaced messages, read a cluster at a time, took 2 to 3 ms more.

On a page of three short lines, any change made a frame slow: an inserted line 5.3 ms, new text
4.2 ms, a color 3.1 ms, and a data attribute, which changes neither style nor layout, 2.6 ms,
against 1.1 ms for frames without a change. With the tick, layout and style forced first (1.0
to 1.5, about 0.5 and about 0.5 ms), the capture still took 1.8 to 3.2 ms. But the cost depended
on how often changes came, not on what they were. For the data attribute, median of frames that
changed:

| Change | paced by 16 ms sleeps | back to back |
|---|---|---|
| every frame | 1.76 ms | 0.23 ms |
| every 15th frame | 2.30 ms (others 1.08 ms) | 0.27 ms (others 0.16 ms) |
| every 60th frame | 3.19 ms (others 1.07 ms) | — |

Back to back, a full capture of the page costs 0.23 ms and a frame without a change 0.16 ms.
Paced, every frame pays about 0.9 ms more, and a full capture more the rarer it is: the
processes and caches waking from idle, as the GPU does in H24, not the script's work.

**Result.** Refuted. Of an arrival's cost in these paced probes, the capture's own work is a
small part, and the rest is waking from idle, plus a once-per-page cost of WebKit's font
fallback. Nothing was changed. Paced probe timings on an otherwise idle machine overstate what
the capture costs in the app, where compositing keeps the machine busy, and the 1.1 ms of a
frame without a change in H25 and later is mostly that wake.

**Concern for the next iteration.** Text read a cluster at a time is the one cost found here
that is work: each cluster's rect costs a measure of its whole run, so a line costs time
quadratic in its length. Letter-spaced or justified text of any length pays it whenever its
line boxes change.

### H29: letter-spaced text can be typeset with CoreText's kern

**Hypothesis.** Text read a cluster at a time costs time quadratic in its line's length (H28's
concern). Letter-spacing is its most common cause, and CoreText's kern attribute set to the
letter-spacing places every cluster where WebKit does. Typeset like other text, a letter-spaced
line then costs what an unspaced one does.

**Formal check.** WebKit adds the letter-spacing to every cluster's advance, spaces included,
and gives a space the font's own width (`ComplexTextController::adjustGlyphsAndAdvances`).
CoreText's kern adds the same amount after every glyph. `clusterOffsets` already resets a
space's advance to the font's width, so it has to keep the kern on that space. WebKit also
forms no optional ligatures in spaced text. Ligatures need `kCTLigatureAttributeName` 0, which
keeps only essential ones. The value 1 means standard ligatures, CoreText's default.

**Measurement.**

- **Quadratic cost.** A nowrap line read a cluster at a time took 99 ms at 640 characters and
  1509 ms at 2560, past the 500 ms frame timeout. Wrapped text grew linearly with its lines.
- **Placement probe.** The probe used twelve fonts, six spacings (1px, 2.5px, −0.5px, 0.1em,
  0.33px and 3px) and Latin, CJK and emoji text. It compared 216 lines of 4264 clusters. Laid
  out with kern, and with the kern kept on spaces, every cluster fell in the pixel WebKit
  reported, under the criterion `clusterOffsets` uses. Without kern only 300 did.
- **Ligatures.** In the pixel comparison, Helvetica "fluffy fi ffl" with spacing first lost its
  "l" and "i". CoreText had joined them to the "f" with ligature value 1. Drawn per cluster,
  they had no origin of their own and landed on the f. With value 0 the row matches.
- **Capture time.** In release, a 14px system-ui line with 1px spacing took 4.6 ms for the first
  capture at 2560 characters nowrap and 13.3 ms wrapped to 69 lines. Unspaced text took 4.2 and
  12.1 ms. A later capture after a color change took about 0.5 ms either way.

**Change.**

- **Wire.** Text items carry an f32 letter-spacing (wire version 3), and `LDTXWebWidgetItem`
  and its Metal mirror gain `letterSpacing`.
- **Capture.** It treats spacing in pixels as typesettable. Any other computed value is still
  read a cluster at a time.
- **Rasterizer.** It keys lines by the spacing. It lays them out with kern and essential
  ligatures only, keeps the kern on spaces, and draws each cluster without kern.
- **Tests.** Five pixel comparison rows match WebKit exactly: 2px system-ui with CJK, 1.3px
  Helvetica with fi and ffl, −0.7px Times, 4px bold Hiragino Sans and 0.15em bold oblique
  Chalkduster.

**Result.** Confirmed. Letter-spaced text no longer pays a cost quadratic in its length, and it
draws as WebKit does.

**Concern for the next iteration.** Without spacing, Helvetica's "fi" and "fl" differ from
WebKit (460 pixels on "fluffy fi ffl" at 16px). WebKit draws the ligature. LDTX draws each
cluster alone at an origin found by string index, and an index inside a ligature has none, so
the "i" or "l" falls on the "f". The fault is in typeset text, independent of spacing.

### H30: a typeset line draws a ligature with the clusters it joins

**Hypothesis.** H29 left a concern: in typeset text without spacing, Helvetica's "fi" and "fl"
differ from WebKit. Each cluster is drawn on its own at an origin that CoreText's layout of the
whole line gives by string index. An index inside a ligature has no glyph, so the cluster falls
back to the previous origin, and the "i" or "l" is drawn on the "f" instead of the ligature.
Drawing such a cluster together with the cluster before it lets CoreText form the same
ligature, at the first cluster's origin.

**Formal check.**

- **When a cluster has no glyph.** In a left-to-right typeset line, a cluster has no glyph
  origin of its own only when a glyph before it covers its indices, that is, a ligature.
- **What the joined clusters draw.** CoreText lays out the joined string alone with the line's
  attributes. It forms the ligature the whole line formed, since the shaping is the same within
  the word.
- **Lines left alone.** Lines with WebKit's reported positions, and spaced lines, which allow
  only essential ligatures (H29), keep drawing one cluster at a time.

**Measurement.** "fluffy fi ffl office waffle" was compared at 16px Helvetica, 22px Times and
18px system-ui. Before the change, Helvetica differed from WebKit in 788 pixels and Times in
1506, with 255 the largest difference. After it, all three rows match WebKit exactly.

**Change.** `clusterLayout` returns the offsets of `clusterOffsets` and, for a typeset line,
which clusters a ligature joins to the one before. `layout` draws each run of joined clusters
as one string at the first cluster's offset. Three ligature rows join the pixel comparison.

**Result.** Confirmed. Typeset text draws ligatures as WebKit does.

### H31: the capture sends text in the case WebKit draws it

**Hypothesis.** `text-transform` text is read a cluster at a time, and its glyphs carry the
node's own characters, so LDTX draws them untransformed. Mapping case in the capture as WebKit
does would draw it right and let it be typeset.

**Formal check.**

- **Upper- and lowercase.** WebKit maps the whole text by the element's language. Mapping the
  whole node keeps context such as a final sigma. Where that changes the length (ß becomes SS,
  ﬁ becomes FI), each cluster is mapped on its own instead, and its glyph's length follows its
  new text.
- **Capitalize.** Capitalize uppercases the first cluster of each word, and the word can carry
  on from text before the node. Which text WebKit takes was not known, so it was probed through
  `innerText`, which WebKit builds from the text it draws, over 23 arrangements:
  - **New word:** WebKit starts a new word at an in-flow block, an inline-block, a blockified
    flex item and an image.
  - **Carried on:** it carries on the previous text's last character through inline elements,
    out-of-flow boxes and collapsed white space. Out-of-flow boxes are absolute, fixed and
    floating elements, even empty ones.
  - **The quirk:** an absolutely positioned "hello" after a block ending in "waffle" stays
    lowercase. The pixel comparison's rows are laid out this way.

**Measurement.**

- **Before.** Pixel rows of 18px system-ui text differed from WebKit in 7807 pixels uppercase
  ("Breaking news: straße 123 ﬁ"), 5518 lowercase ("HELLO WORLD ΟΔΥΣΣΕΥΣ") and 2663 capitalized
  ("hello wide-world o'neil 3rd").
- **Word starts only.** With word starts alone, the capitalized row got worse (7848), as
  "hello" was capitalized where WebKit continued "waffle" from the row above.
- **After.** With the context rule, all three rows match exactly.

**Change.**

- **Case mapping.** `caseMapping` reads the transform and the element's language.
  `textClusters` gives each cluster the text WebKit shows. `capitalizeContext` walks back from
  the node by the rule above. The context is part of the line cache's key.
- **Typesetting.** Upper-, lower- and capitalized text is typeset. Full-width and
  full-size-kana are still read a cluster at a time and sent untransformed.
- **Tests.** A package test requires the captured text to equal `innerText` in 16 of the
  probed arrangements, and three rows join the pixel comparison.

**Result.** Confirmed. Transformed text is drawn in the case WebKit draws it.

### H32: word-spaced text can be typeset by widening its spaces

**Hypothesis.** Word-spacing is the other spacing property that still sent text a cluster at a
time, with the cost H29 measured: time quadratic in the line's length. WebKit adds the
word-spacing to the advance of each word separator. `clusterOffsets` already sets each space's
advance itself (H29), so adding the word-spacing there should place every cluster as WebKit
does.

**Formal check.**

- **Which characters.** The word separators that occur in collapsed text are the space and the
  no-break space. Tab and line feed are treated as spaces but are not separators, and collapsed
  text has neither.
- **What changes.** No ligature or kerning changes come with word-spacing, so the CoreText
  attributes stay as they are.
- **Units.** Computed word-spacing is in pixels, em values included.

**Measurement.** Four pixel rows were added, and all four match WebKit exactly:

- 6px on system-ui with CJK.
- 1.3px on Helvetica with a no-break space and ligatures.
- −2px on Times.
- 0.5em together with 1px letter-spacing, over collapsed double spaces.

The capture test requires word-spaced text to be typeset and to carry its spacing. The pixel
state of these rows before the change was not measured: read a cluster at a time, they were
placed by WebKit's own positions.

**Change.**

- **Wire.** Text items carry an f32 word-spacing (wire version 4), and `LDTXWebWidgetItem` and
  its Metal mirror gain `wordSpacing`.
- **Capture.** It sends the spacing and treats any pixel value as typesettable.
- **Rasterizer.** It keys lines by the spacing and adds it to spaces and no-break spaces in
  `clusterOffsets`.

**Result.** Confirmed. Word-spaced text is typeset and draws as WebKit does.

### H33: a new typeset line costs the rasterizer a CTLine per cluster

**Hypothesis.** With the capture's costs cut, a new line's cost on the host is the rasterizer's
layout. `layout` lays out the whole line to place its clusters, then builds a CTLine of each
cluster alone to get the cluster's glyphs. That second step is most of a new line's cost, and
the whole line's layout already holds the same glyphs.

**Formal check.**

- **Same glyphs.** A typeset line's clusters fall where the whole line's layout puts them, and
  within a cluster that layout positions its glyphs as a layout of the cluster alone does.
  Kerning and shaping act across clusters only through where each cluster starts. Ligatures that
  join clusters are drawn joined since H30.
- **Exception.** Under letter-spacing the line's layout carries kern after every glyph, inside
  clusters too, while clusters are drawn without it (H29), so spaced lines keep a CTLine per
  cluster.
- **Unchanged lines.** Lines with WebKit's positions keep them too, so this change does not
  touch them.

**Measurement.** In the module tests, built with -O at 2x, there were 280 new lines of about 40
characters in 14px system-ui after a warm-up:

| | median per line | p90 |
|---|---|---|
| before, with the glyph atlas | 208 µs | 250 µs |
| before, without it | 300 µs | 324 µs |
| after, with the glyph atlas | 76 µs | 87 µs |
| after, without it | 164 µs | 177 µs |

The whole line's layout cost 20 µs per line and the per-cluster CTLines 102 µs. A page of 300
new lines took about 62 ms in one frame, and now takes about 23 ms. The pixel comparison is
unchanged: every row still matches exactly or within its baseline, including emoji sequences,
flags, CJK fallback, synthetic bold and oblique, and ligatures.

**Change.**

- **Rasterizer.** `clusterLayout` also returns the line it laid out. For a typeset line
  without letter-spacing, `clusterRuns` splits that line's runs into each cluster's glyphs,
  positioned from the cluster's first glyph.
- **Tests.** A module test requires those runs to equal a layout of each cluster alone, for
  emoji, combining marks, CJK and Hangul.

**Result.** Confirmed. A new typeset line costs the rasterizer about a third of what it did.

### H34: what a new typeset line still costs the rasterizer is spread over its steps

**Hypothesis.** After H33 a new line still costs the rasterizer 76 µs. One step, looking up the
glyph style for each of its runs (`GlyphRasters.style` hashes a CTFont and allocates the fill's
components each time), is most of that.

**Formal check.**

- **Splitting the cost.** The same line placed again at another phase reuses its layout and
  plan, and pays only placement.
- **The memo test.** Within a line, a run's style depends only on its font and skew, so it can
  be looked up once per font. If the lookup is the cost, a per-line memo removes it.

**Measurement.** The setup was H33's: 280 new 40-character lines in 14px system-ui at 2x.

- **Placement.** With the glyph atlas, a line placed at a new phase cost 3.4 µs and one from
  the cache 0.4 µs. A new line's cost is its layout and plan.
- **Memo.** The memo changed nothing (76.5 µs), so the hypothesis is refuted.
- **Steps.** Timed with temporary timers, a new line spent:

| Step | per line |
|---|---|
| the whole line's layout and cluster offsets (`clusterLayout`) | 25 µs |
| of which CoreText's layout of the line | 12.5 µs |
| splitting runs into clusters (`clusterRuns`) | 16 µs |
| the rest of `layout`: cluster ranges, strings, attributes | 13 µs |
| the plan: paint order and planned glyphs | 22 µs |
| placement in the atlas | 3 µs |
| font descent | 0.2 µs |

**Result.** Refuted. No step dominates, and nothing was changed. The floor is CoreText's own
layout at 12.5 µs.

**Concern for the next iteration.** Most of the rest is building intermediate structures
between steps. A typeset line splits its runs into clusters (16 µs) only for the plan to put
them back in paint order (22 µs). A plan built from the whole line's runs, with each glyph's
cluster offset taken from its string index, could remove a large part of both.

### H35: a typeset line is planned straight from its whole layout

**Hypothesis.** H34 found that a new typeset line splits its runs into clusters (16 µs), only
for the plan to gather them back in paint order (22 µs). Building the plan straight from the
whole line's runs, finding each glyph's cluster by its string index, removes the split and most
of the gathering.

**Formal check.**

- **Same order.** In a left-to-right typeset line, the whole line's runs list glyphs in cluster
  order, so they come in the order of the clusters' runs. The plan groups consecutive runs of
  one font and lays down each impression over the group's glyphs before the next. Doing that
  over the line's own runs gives the same sequence.
- **Same glyphs.** Positions are taken from each cluster's first glyph and offsets from
  `clusterOffsets`, as in H33.
- **Same fallback.** A color glyph still empties the plan, so the line is drawn into its own
  texture, and only that path needs clusters. They are now built when first drawn.

**Measurement.** The setup was H33's, 280 new lines at 2x, median per new line:

- With the glyph atlas, 76 µs went to 46 µs. A page of 300 new lines now takes about 14 ms.
- Without the atlas, the cost was unchanged (about 170 µs), as that path still builds clusters.
- Placing a line again at another phase was unchanged at 3.5 µs.
- The pixel comparison, which draws through the atlas, is unchanged on every row.

**Change.**

- **Layout.** `Layout` keeps a typeset line's whole layout with its cluster ranges and offsets,
  and builds `clusters` lazily.
- **Plan.** `plan(whole:rasters:transform:fill:)` plans from that layout directly.

**Result.** Confirmed. A new typeset line drawn through the atlas costs 40% less.

### H36: a new line's bookkeeping around CoreText is dictionaries and string decoding

**Hypothesis.** Of a new typeset line's 46 µs after H35, CoreText's own layout is 12.8 µs. Most
of the rest is bookkeeping, and two parts of it are slow for what they do:

- `clusterOffsets` keeps each UTF-16 index's leftmost glyph origin in a dictionary.
- `layout` decodes every cluster into a String only to ask whether it is white space.

An array indexed by UTF-16 offset, and a check on the UTF-16 units, do the same work.

**Formal check.**

- **Origins.** The dictionary's keys are string indices below the text's UTF-16 length, so an
  array of that length holds them. Infinity stands for an index with no glyph, which no glyph
  position reaches.
- **White space.** For ASCII units, `Character.isWhitespace` holds for exactly the space and
  U+0009 through U+000D. Other clusters still go through `Character`. A module test checks
  every ASCII character and several non-ASCII clusters against `Character`.
- **Smaller change.** The list of space characters, an array literal tested per glyph, became a
  comparison.

**Measurement.** H33's setup, median per new line with the glyph atlas: 46 µs went to 30 µs. A
page of 300 new lines now takes about 9 ms, against 62 ms before H33. Without the atlas the
cost stayed at about 165 µs, dominated by drawing each line into its own texture. The pixel
comparison is unchanged on every row.

**Change.** `clusterLayout` keeps origins in an array, and `isWhitespace(_:)` checks clusters by
their UTF-16 units.

**Result.** Confirmed. A new typeset line costs the rasterizer 30 µs through the atlas. That is
2.3 times CoreText's own layout of it, against 16 times at the start of H33.

### H37: a line drawn into its own texture composites coverage through nested arrays

**Hypothesis.** Lines the atlas cannot hold are drawn into their own texture each time they are
placed. That covers lines with a color glyph, such as an emoji, and lines not drawn pixel for
pixel. Placed again at another phase they cost far more than a line in the atlas. The largest
part is compositing glyph coverage into slices, and it writes every pixel through nested
`[[UInt8]]` subscripts. One flat buffer written through unsafe pointers would make it several
times cheaper, with the same bytes out.

**Formal check.**

- **Same writes.** The new loop visits the same rows and columns in the same order, writes the
  same values to the same slice and pixel, and blends into the last slice past
  `maximumSlices`, as before.
- **Same slices.** A glyph deepens each pixel by at most one slice, so allocating one slice past
  those used before each glyph is enough. Only the slices written are returned, so the line's
  texture has the slices it had before.

**Measurement.** H33's setup with " 😀" appended to every line, median per line:

| | new line | placed again at another phase |
|---|---|---|
| without an emoji, through the atlas | 30 µs | 3.5 µs |
| with an emoji, before | 192 µs | 144 µs |
| with an emoji, after | 168 µs | 118 µs |

A re-placed emoji line, timed with temporary timers, spent:

- **Before:** 58 µs compositing coverage, 31 µs creating and filling its textures, 17 µs drawing
  glyph runs into the layers, and the rest around them.
- **After:** compositing fell to about 40 µs. Of that, 20 µs is the pixel loop, about 0.8 ns a
  pixel, and 6 µs is raster lookups.

The pixel comparison, whose emoji row takes this path, is unchanged.

**Change.** `Layers.coverage()` keeps its slices in one buffer and composites each glyph through
unsafe buffer pointers.

**Result.** Confirmed in part. Compositing costs a third less, and a re-placed emoji line costs
18% less. Most of its cost is still drawing a whole line's texture per phase.

**Concern for the next iteration.** An emoji line moving at fractional positions still pays
about 120 µs every frame, against 3.5 µs for a line in the atlas. Holding color glyphs in the
atlas, in an RGBA page of their own, would let such lines be placed like any other.

### H38: Core Graphics moves a color glyph by whole pixels, not resampling it

**Hypothesis.** Color glyphs can go into an atlas as outline glyphs do: a raster drawn once and
reused wherever the glyph lands. That holds if Core Graphics draws a color bitmap glyph at a
fractional position by resampling it to a few distinct rasters, as it bins outline glyphs.

**Formal check.** The answer decides how such an atlas is keyed:

- **Resampled.** Rasters would be keyed by a position bin, as for outline glyphs.
- **Snapped.** One raster per glyph would do, at a whole-pixel shift that depends on where the
  glyph lands.

**Measurement.** 😀 in Apple Color Emoji at 14 and 24pt was drawn into an RGBA context set up
as the color layer is, at 2x. It was placed at 32 positions a sixty-fourth of a CSS pixel
apart, horizontally and vertically.

- **Same bitmap.** Up to a shift by whole device pixels, every position gave the same bitmap at
  both sizes.
- **Vertical jump.** The bitmap moved down a row once the vertical position passed half a
  device pixel. H39 found that this is a resampling, not a shift: in between, the raster's
  size changes.
- **Horizontal jump.** At 14pt the bitmap moved right one column between device x 20.625 and
  20.75. At 24pt it did not move within the pixel at all. Where it jumps depends on the glyph
  and size, not just on rounding the position.

**Result.** Confirmed, though not as hypothesized: color glyphs are not resampled but snapped,
so an atlas needs one raster per glyph and style, not per position bin. Placing that raster
exactly needs each glyph's jump points, which a few draws of the glyph alone can find once by
bisection. Nothing was changed.

**Concern for the next iteration.** Hold color glyph rasters in an RGBA atlas page keyed by
style and glyph, find each glyph's jump points once, and draw a line's color glyphs from it
before its outline glyphs, the order the line's texture composites them in now. A moving
emoji line would then cost what other lines do.

### H39: color glyphs fit an RGBA atlas once each glyph's jump is known

**Hypothesis.** Following H38, a line with a color glyph can be placed through the atlas like
any other line:

- each color glyph is drawn once, at a whole-pixel origin, into an RGBA atlas page keyed by
  style and glyph;
- the fraction of a device pixel past which it lands one pixel to the right is found once by
  bisection;
- a line's color glyphs are drawn from that page before its outline glyphs.

A moving emoji line would then cost about what other lines do, with the same pixels.

**Formal check.**

- **Same raster.** H38 found that a horizontal fraction only shifts a color glyph by whole
  pixels. The bisection checks this for each glyph: every fraction it draws must give the
  reference bitmap at the same height, shifted by 0 or 1 pixel, or the glyph is marked as not
  snapped and its lines keep their textures. It samples 16 fractions, not all of them, so a
  glyph that jumps twice within a pixel could be missed. The pixel comparison covers the emoji
  used here.
- **Vertical positions.** H38 is corrected here. Measured per glyph, a vertical fraction does
  not just shift the bitmap: a half-pixel offset gave 😀 a 35×36 raster instead of 35×35, so it
  is resampled. Color glyphs are therefore taken from the atlas only when the line's baseline
  falls within 1e-3 of a whole device pixel. Other lines with a color glyph keep their texture.
- **Same order.** The line's texture composites its color layer first and its coverage over
  it. The renderer draws a line's color quads, then its outline glyphs, in that order.
- **Same blending.** The color quads blend premultiplied color over the canvas, as the line's
  texture does, scaled by the item's coverage (opacity and clip).
- **Fallbacks.** A color run with a synthetic oblique or more than one impression falls back to
  the line's texture. When the color atlas page fills, it is replaced, and lines placed in the
  old page are placed again.

**Measurement.** H37's setup, median per line with " 😀" appended:

| | new line | placed again at another phase |
|---|---|---|
| with an emoji, before | 166 µs | 117 µs |
| with an emoji, after | 44 µs | 4.0 µs |

A line placed again costs about what a line without an emoji does (3.5 µs in H37). The first
run of the pixel comparison drew the emoji at the canvas origin, because the item's offset was
added to outline quads only. With that fixed, every row matches WebKit, the emoji row
included.

**Change.**

- `ColorGlyphAtlas` holds color glyph rasters in a 1024² rgba8 page, with each glyph's raster
  offset and jump fraction.
- A line placed through the atlas carries `colorGlyphs` and `colorAtlas`.
- The renderer draws them with `webWidgetColorGlyphFragment` before the line's outline glyphs.
- The atlas-against-textures module test gains an emoji line at a vertical phase that puts its
  baseline on a whole device pixel. Without the offset fix it fails.

**Result.** Confirmed for lines whose baseline lands on a whole device pixel. Such an emoji line
placed again costs 4 µs instead of 117 µs, and a new one 44 µs instead of 166 µs. Lines at a
fractional vertical position still draw their own texture.

**Concern for the next iteration.** An emoji line at a fractional vertical position still pays
for a whole texture. That position is resampled, not shifted. Keying color rasters by a vertical
bin as well, as outline glyphs are, could cover it, if a few bins reproduce what Core Graphics
draws.

### H40: a few vertical bins would let color glyphs follow any vertical phase

**Hypothesis.** H39 places a line's color glyphs from the atlas only when its baseline falls on
a whole device pixel. If Core Graphics draws a color glyph at a vertical fraction from a few
distinct rasters, keying rasters by that bin would extend the atlas to every vertical phase.

**Measurement.** 😀, 👍 and ❤️ in Apple Color Emoji at 14, 18 and 24pt were drawn at 2x, as
the color layer draws them, at 64 vertical fractions a sixty-fourth of a device pixel apart.

| | 14pt | 18pt | 24pt |
|---|---|---|---|
| 😀 | 12 | 15 | 15 |
| 👍 | 60 | 64 | 64 |
| ❤️ | 64 | 38 | 7 |

The table gives the number of distinct bitmaps. Most glyphs are resampled at nearly every
fraction, so a few bins cannot reproduce them.

**Formal check.** Line phases fall on the same 1/64 grid, so keying rasters by the exact
fraction would still be exact. Tracing where a phase goes showed that no such keying is
needed:

- `rasterize(key:)` rounds the baseline to a whole device pixel, as WebKit does.
- A line's vertical phase moves only its rectangle, whose quads land on whole pixels.
- A color glyph therefore sits off the pixel grid only if its run positions it there, which
  Apple Color Emoji does not do.
- H39's guard tests the glyph's own device position. It almost never fails, so H39's result
  understated its reach.

With the keying reverted, H37's setup moved every emoji line to one of 64 vertical phases.
Every line drew its emoji from the color atlas:

| | median per line |
|---|---|
| through the atlas | 4.0 µs |
| through line textures | 112 µs |

Lines meeting a phase for the first time cost no more than the rest.

**Change.** No rasterizer change. The atlas-against-textures module test no longer searches
for a whole-pixel baseline. Its emoji lines move through varied vertical phases, as the other
lines do, and the test checks that the color atlas was used. The web widget document states
that a line's vertical phase never moves a color glyph within a pixel.

**Result.** Refuted as stated: color glyphs are resampled at nearly every vertical fraction,
not binned. The case it meant to cover does not arise, because baselines are already whole
device pixels. Emoji lines at any phase already cost about what other lines do since H39.

**Concern for the next iteration.** Text drawn under transforms other than a pixel-for-pixel
translation still samples a whole line texture. That covers scaled, rotated and
non-integer-scale items, which animations produce.

### H41: a scaled emoji line outgrows the line cache through its color layer

**Hypothesis.** H40 left text under transforms other than a pixel-for-pixel translation, which
draws a whole line texture. Such a line is keyed by its power-of-two raster scale with no
phase, so an animated transform should reuse one texture across frames. If it does not, the
cost is in the cache, not in drawing.

**Measurement.** H37's lines, each ending in " 😀", 100 at a time over 60 frames, at 2x. One
run scaled every line by 1 + 0.01 per frame, the other rotated it by 1° per frame:

| median per line per frame | before | after |
|---|---|---|
| scale, frame 0 (pixel for pixel, atlas) | 47 µs | 44 µs |
| scale, later frames | 244 µs | 1.0 µs |
| rotate, later frames | 0.96 µs | 1.0 µs |

Rotation hit the cache. Scaling did not: past a scale of 1 the raster scale doubles to 4x, and
each line then held:

- a 1257×125 coverage slice, 157 KB;
- a 1257×125 RGBA color layer, 628 KB, for one emoji.

100 lines needed 78 MB against the cache's 64 MiB. Visiting them in order, least recently used
eviction missed every line on every frame.

**Formal check.** Cropping the color layer must draw the same pixels:

- **Outside the crop.** Pixels outside the color glyphs' bounds are transparent, and
  premultiplied zero blends to no change.
- **Sampling.** The texture fragment samples with `clamp_to_zero`. A transparent pixel kept
  around the crop makes the quad cover every fragment whose bilinear footprint reached a
  nonzero pixel before.
- **Same texels.** The crop starts on a whole pixel of the layer, so the cropped texture is
  sampled at the same texel coordinates, offset by an integer.

**Change.**

- A line's color texture is cropped to its pixels with nonzero alpha, plus one transparent
  pixel around them.
- `Line.colorRect` gives the rectangle it covers, and the renderer draws the color layer
  there.
- A line whose color layer is empty gets no color texture.
- The cache eviction test used lines without glyphs, which only produced an empty color layer,
  and with this change produced no line at all. It now uses single-letter lines.
- A new module test checks the crop.

The scaled line above now holds 162 KB, and its color texture is 19×64. The emoji is cut by the
item's width, as before. The pixel comparison matches WebKit on every row. The
atlas-against-textures test, whose texture renderer draws emoji lines at fractional phases
through the cropped layer, matches the atlas pixel for pixel.

**Result.** Confirmed. The scale animation went from 244 µs to 1.0 µs per line per frame,
because its lines now fit the cache. A line with a color glyph is about five times smaller at
any scale.

**Concern for the next iteration.** Coverage textures still span the item's whole width, even
where the text is shorter, and the cache counts bytes, not lines. Far more lines, or larger
scales, would again thrash in a cyclic order. Eviction that keeps a stable subset might be
better for that order.

### H42: a line's coverage spans its item's box, not its text

**Hypothesis.** H41 cropped a line texture's color layer. Its coverage slices still span the
item's whole box and padding, while text usually covers part of it, as a short title in a
full-width block does. Cropping the coverage the same way would shrink cached lines by the
ratio of box to text, with the same pixels.

**Formal check.**

- **Sampling.** The text fragment samples coverage with `clamp_to_zero`, as the color layer is
  sampled, so H41's argument holds: one zero pixel kept around the union of every slice's
  nonzero pixels covers every fragment whose bilinear footprint reached ink.
- **Zero coverage.** Outside the crop, the whole-box quad composited coverage 0, which leaves
  the destination as it was. For opaque black that is ⌊d · 255 / 255⌋ = d. For other opaque
  colors, d · 255 + ⌊d · 255 / 256⌋ + 1 = 256d for every d from 0 to 255, so the floored
  division by 256 gives d. Dropping those fragments draws the same canvas.
- **Same texels.** The crop starts on a whole pixel, and every slice is cropped to the same
  rectangle.

**Measurement.** One line drawn into a texture at 2x, with the bytes of its whole-box coverage
against the cropped coverage:

| text | size | box | scale | whole box | cropped |
|---|---|---|---|---|---|
| a 52-character sentence | 14px | 300px | 1.3 | 160 KB | 69 KB |
| a 52-character sentence | 14px | 300px | 0.7 | 40 KB | 18 KB |
| "LIVE 12:34" | 24px | 1280px | 0.9 | 284 KB | 8.4 KB |
| "LIVE 12:34" | 24px | 640px | 1.3 | 577 KB | 33 KB |
| "Breaking news: markets rally" | 32px | 1280px | 0.95 | 381 KB | 46 KB |

The pixel comparison matches WebKit on every row, and the module tests pass:

- The compositing test now reads the coverage's own rectangle.
- The cache eviction test uses one letter in four colors, since different letters now crop
  to different sizes.

**Change.**

- Coverage slices are cropped to the union of their nonzero pixels, plus a zero pixel around
  them.
- `Line.coverageRect` gives the rectangle they cover, and the renderer draws coverage there.
- A line without ink gets no coverage texture.
- The color layer's crop shares the same code.

**Result.** Confirmed. Cached line textures shrink by 2 to 34 times, most for short text in
wide boxes, so far more lines fit the 64 MiB cache.

**Concern for the next iteration.** The measurement showed that a line whose box is wider than
the 4096-pixel texture limit at its raster scale is not drawn at all. At 2x, a box of 1280px
scaled past 1 takes a 4x raster, 5120 pixels wide, and its text vanishes. The raster could
cover only the text's extent rather than the box, which would also stop drawing the blank part
before cropping it.

### H43: text in a box wider than a texture is not drawn

**Hypothesis.** H42 found that a line is not drawn at all when its box, at its raster scale
and with padding, is wider than 4096 pixels. Two cases are affected:

- **Scaled boxes.** At 2x, a box of 1280px scaled past 1 takes a 4x raster.
- **Wide boxes.** At 2x, a box of about 2000px or more is affected even pixel for pixel, though
  such a line is drawn through the atlas and needs no texture. A ticker is an example.

Checking the limit only for textures, and drawing a texture over the columns the glyphs' ink
can reach rather than the whole box, would draw these lines. It would also stop drawing the
blank part of short text in a wide box, with the same pixels.

**Formal check.**

- **Ink.** Each glyph's ink lies within its font bounding rectangle at its position. That
  rectangle is moved by the run's first and last impression and sheared by its skew at the
  rectangle's top and bottom. Four raster pixels on each side cover antialiasing and font
  smoothing, as `ColorGlyphAtlas.rasterize` pads.
- **Same glyphs.** The window starts a whole number of raster pixels into the box's texture.
  Because the scale is a power of two, `shift - left / scale` moves every glyph position by
  exactly that number of pixels, so Core Graphics picks the same bins and shifts.
- **Atlas lines.** Placement through the atlas uses the texture's height and origin, never its
  width, so it no longer depends on the limit.

**Measurement.** New lines drawn into textures at 2x, median per line:

| text | box | scale | before | after |
|---|---|---|---|---|
| "LIVE 12:" and a number, 24px | 1280px | 0.9 | 330 µs | 92 µs |
| a 44-character sentence, 14px | 300px | 1.3 | 265 µs | 265 µs |

A box of 1280px scaled by 1.3, and one of 2500px drawn pixel for pixel, were not drawn before.
Both are now drawn. The pixel comparison matches WebKit on every row, and the
atlas-against-textures test matches pixel for pixel.

**Change.**

- `inkExtent(of:)` bounds a line's glyphs horizontally.
- `rasterize` draws a texture over those columns, plus four pixels on each side, within the box
  and its padding.
- The 4096-pixel limit applies only to that texture.
- A new module test draws both wide cases. It fails without the change.

**Result.** Confirmed. Text no longer vanishes in wide or scaled-up boxes, and short text in a
wide box costs a quarter as much to draw.

**Concern for the next iteration.** A single line of text wider than 4096 raster pixels is
still not drawn when it needs a texture, for example a long ticker scaled up or rotated. It
could be split into several textures, or drawn at a lower raster scale.

### H44: text too wide for a texture can be drawn at a lower raster scale

**Hypothesis.** After H43, a line that needs a texture is still not drawn when its ink is wider
than 4096 raster pixels. An example is a ticker of about 3600 CSS pixels rotated slightly at 2x.
Halving the raster scale until the line fits would draw it slightly softer, sampled up, rather
than not at all.

**Formal check.**

- **Unchanged lines.** Every line that fits at its own scale is drawn as before. Only a line
  whose texture would exceed the limit is affected, and it drew nothing until now.
- **Same placement.** A line texture's rectangle is in CSS pixels, so the renderer maps a
  lower-scale texture onto the same place and samples it bilinearly, as for any transformed
  line.
- **Fallback scale.** A lowered line is no longer drawn pixel for pixel, so its key drops the
  phase and the atlas flag.
- **Cache.** The requested key maps to the lowered one in a bounded table, so later frames find
  the lowered texture in the cache instead of failing at the requested scale again.

**Measurement.** In the new module test, the rotated 310-character ticker at 2x took a 1x
texture within the limit, and a second request returned the same texture from the cache. Before
the change, no line was drawn. The pixel comparison matches WebKit on every row.

**Change.**

- `rasterize` reports when a texture would be too wide.
- `line(for:)` halves the raster scale until the line fits, down to the smallest scale.
- It remembers the lowered key for the requested one.
- A new module test fails without the change.

**Result.** Confirmed. Text is now drawn in every case the texture limit used to drop, softer
only where a single line is wider than a texture at its scale.

**Concern for the next iteration.** The lowered line is sampled up, so it is visibly softer
than WebKit's. Splitting a wide line into several textures at its own scale would keep it
sharp. Lines that wide are rare, so this matters less than the loop's earlier costs.

### H45: the texture side limit predates ink windows

**Hypothesis.** H44 draws a line wider than 4096 raster pixels at a lower raster scale, so it is
softer than WebKit's. H44 proposed splitting such a line into tiles. A simpler cause is the
limit itself:

- The limit dates from the first renderer, with no stated reason, when a texture spanned the
  whole box.
- Since H43, a texture spans only the text's ink.
- Apple GPUs allow 16384-pixel textures.

Allowing that side, and keeping the old 4096² pixels as an area cap, would draw long lines at
their own scale without tiling and with no more memory per line than before.

**Formal check.**

- **Memory.** Each slice still holds at most 4096² bytes, and the color layer at most four
  times that, as before. Only the shape is freed, so a line is never larger than one the old
  limit allowed.
- **Same drawing.** A line that fit before is drawn exactly as before. A line between the two
  limits used to fall back (H44) and is now drawn at its own scale, as any fitting line is.
- **GPU support.** `MTLDevice` on every Mac GPU family that runs LDTX supports 2D textures of
  16384 pixels.

**Measurement.** In the module test, a rotated ticker of about 3600 CSS pixels at 2x now takes
a 2x texture over 7000 pixels wide, where H44 drew it at 1x. One of about 14000 CSS pixels still
falls back to 1x. The pixel comparison matches WebKit on every row.

**Change.**

- `maximumDimension` is 16384, and a new `maximumArea` of 4096² bounds a line texture's pixels.
- H44's test now covers both a line drawn at its own scale and one that falls back. It fails
  without the change.

**Result.** Confirmed. Lines up to 16384 raster pixels wide stay sharp without tiling, and
H44's fallback is left for longer text.

**Concern for the next iteration.** Image textures keep the same 4096-pixel side limit in
`WebWidgetImageCache`, and that guard was never reconsidered. A widget image larger than that,
such as a wide banner at 2x, may not be drawn.

### H46: a wide image is rejected by a side limit meant to bound its memory

**Hypothesis.** `WebWidgetImageCache` rejects an image with either side over 4096 pixels
before decoding it, so a wide banner such as 5000×300 is never drawn, though WebKit draws it.
The check bounds the memory an untrusted page can make LDTX decode. Two ways to accept such
images while keeping that bound:

- decoding them through ImageIO's thumbnail API, capped at 4096 pixels;
- bounding the pixel count rather than each side, as H45 did for text.

**Measurement.** ImageIO thumbnails capped at 4096 pixels, from noisy images, peak resident
memory of the process:

| image | file | full decode | peak while thumbnailing |
|---|---|---|---|
| PNG 16000×1000 | 329 KB | 61 MB | 58 MB |
| JPEG 16000×1000 | 1.5 MB | 61 MB | 49 MB |
| PNG 12000×12000 | 2.5 MB | 549 MB | 297 MB |
| JPEG 12000×12000 | 5.2 MB | 549 MB | 357 MB |

Thumbnailing does not bound memory: a 2.5 MB file reached 297 MB. The side check must stay
ahead of decoding.

**Formal check.** Bounding the pixel count to 4096², with sides up to 16384, the largest Apple
GPU texture:

- **Memory.** Every image the old limit accepted is at most 4096² pixels, so it is still
  accepted. Every image accepted now decodes to at most 4096² × 4 bytes, 64 MiB, the old
  maximum.
- **Check order.** Both the pixel count and the sides are checked from ImageIO's properties
  before decoding, as the sides were.
- **Overflow.** Each side is checked against 16384, so their product cannot overflow.

**Change.**

- `Limits.maximumDimension` is 16384, and a new `maximumPixelCount` of 4096² bounds the pixels.
- The limits test checks that an image at the side limit is accepted within the pixel count
  and rejected one pixel row past it.

**Result.** Thumbnailing refuted; the pixel bound confirmed. Wide banners up to 16384 pixels
are drawn, and an image still decodes to at most 64 MiB, as before.

**Concern for the next iteration.** Images are stretched over their box by bilinear sampling
without mipmaps. A large image drawn much smaller, such as a 4096-pixel photo in a 200-pixel
box, aliases where WebKit filters it down. Mipmapped textures or a downsampled copy could
match it.

### H47: images drawn smaller than their pixels alias where WebKit filters them

**Hypothesis.** H46 left the concern that an image is stretched over its box by bilinear
sampling without mipmaps, so a large image drawn small aliases where WebKit filters it. If
WebKit draws an image through Core Graphics at a fixed interpolation quality, resampling the
image once to its box's device pixels the same way would match it exactly.

**Measurement.** A temporary hosted probe drew two 512-pixel PNGs at 2x in boxes of 64 to 300
CSS pixels: a one-pixel checkerboard, and colored ellipses with one-pixel lines and
transparent gaps. Each row compared WebKit's snapshot with the canvas, as mean absolute
difference per pixel and pixels that differ:

| box | checker, bilinear | detail, bilinear | checker, resampled | detail, resampled |
|---|---|---|---|---|
| 64 (4:1) | 0.010, 7696 | 0.48, 11947 | 0.00006, 4 | 0.00007, 3 |
| 100 | 1.60, 37880 | 0.65, 24571 | 0.00006, 4 | 0.00007, 3 |
| 160 | 3.75, 84832 | 0.66, 49507 | 0.00006, 4 | 0.00007, 3 |
| 256 (1:1) | 0.00006, 2 | 0.00006, 3 | 0.00006, 2 | 0.00006, 3 |
| 300 (upscaled) | 11.4, 354462 | 1.04, 114405 | 0.27, 213244 | 0.11, 77440 |

Bilinear sampling of the checkerboard at 1.6:1 gave a moiré of 168, 87, 47, 128 and 208, where
WebKit gave a flat 127 and 128.

Drawing the decoded image into a context of the box's device size reproduced WebKit's pixels
in every downscaled row, at both `.high` and `.default` interpolation quality.

- **`.none`, `.low` and `.medium`:** they did not reproduce them.
- **Upscaling:** it came within 1 for the checkerboard and 4 for the detail image.
- **Stray pixels:** the pixels left in every row, the 1:1 rows included, lie diagonally
  outside the image's corners. There the box mask's antialiasing leaves 6% to 10% coverage,
  and WebKit draws nothing. That is a separate, existing difference.

**Formal check.**

- **Which images.** An image is resampled only when its transform is an upright scale and its
  box's edges land on whole device pixels within 1e-3.
- **Exact texels.** Under that transform each fragment center falls on a texel center of the
  resampled copy, so bilinear sampling reads it exactly. The mask is 1 inside the box, as
  before.
- **Same size.** A copy is at most 16384 pixels a side and 4096² in all, as decoded images
  are. An image whose box is its own pixel size is drawn from the decoded texture as before.
- **Moving images.** An image under any other transform, including an animated scale, samples
  the decoded texture as before, so moving images are never resampled per frame.

**Change.**

- `WebWidgetImageResampler` resamples a decoded texture to a device size with Core Graphics
  at high quality.
- It keeps the copies by source texture and size, up to 64 MiB, and drops them all past that.
- The renderer draws an upright, pixel-aligned image from its copy.
- A module test draws a 64-pixel checkerboard into 40 pixels and requires the canvas to equal
  Core Graphics' drawing byte for byte. It fails without the change.

**Result.** Confirmed. Downscaled images match WebKit's pixels, and upscaled ones come within
4.

**Concern for the next iteration.** The box mask tints the pixel diagonally outside each
corner of a square box: 6% to 10% of an image's color, which WebKit does not draw. Boxes share
the mask, so the same likely holds for their backgrounds where no neighbor covers it.

### H48: WebKit snaps square boxes to whole pixels

**Hypothesis.** H47 found that the box mask tints the pixel diagonally outside each corner of a
square box. The distance field's antialiasing is wrong there, and it may be wrong along
fractional edges too, if WebKit draws untransformed boxes with hard edges on whole device
pixels.

**Measurement.** A temporary hosted probe drew boxes over a white page at 2x and compared
WebKit's pixels with the canvas, as largest difference and pixels that differ:

| box | before | after |
|---|---|---|
| 40×30 at 20, 10 | 21, 4 | 0, 0 |
| at 20.5, 10.5 | 56, 12 | 0, 0 |
| 40.5×30.25 at 20.25, 10.75 | 113, 202 | 0, 0 |
| with a 3px border | 40, 8 | 0, 0 |
| at 20.5 with a 1.5px border | 36, 4 | 0, 0 |
| translucent fill | 11, 4 | 0, 0 |
| 8px radius | 31, 132 | 31, 132 |

Two findings:

- **Corners.** Before, every square box tinted the four pixels diagonally outside its corners.
- **Fractional edges.** Where an edge fell halfway into a pixel, LDTX covered the pixel half
  and WebKit not at all, or fully. WebKit rounds each edge, and each border width, to whole
  pixels.

**Formal check.**

- **Which boxes.** Snapping applies only to a box or image with radius 0 whose transform is the
  identity, as layout places boxes.
- **Moving boxes.** A box under a transform keeps antialiased edges, so a moving box does not
  jump by whole pixels.
- **Geometry.** The vertex shader rounds the box's edges and its border width to target pixels
  and passes both rectangles flat. A fragment is inside when its pixel center is.
- **Quad.** The quad already grows by 1.5 pixels, so it covers every snapped pixel.
- **Rounded boxes.** They keep the distance field. Their remaining difference is in the
  corner's antialiasing, which this does not address.

**Change.**

- `webWidgetVertex` outputs the snapped box and inner border box for untransformed items.
- The box fragment and the image fragment use hard coverage for them when the radius is 0.
- A module test checks the snapped edges, corners and border of a fractional box, and that a
  translated copy keeps an antialiased edge. It fails without the change.

**Result.** Confirmed. Untransformed square boxes, with or without borders, and at any
fraction, now match WebKit's pixels.

**Concern for the next iteration.** Rounded corners differ by up to 31 levels over 132 pixels
per box. WebKit's corner coverage is not the distance field's linear ramp, so fitting its curve
would be next.

### H49: WebKit fills rounded boxes with Core Graphics

**Hypothesis.** H48 left rounded corners differing by up to 31 levels. WebKit fills a rounded
box with Core Graphics, so its corner coverage is Core Graphics' coverage of the box's snapped
rounded rectangle. No closed form gives it: offline, exact circle-area coverage differed from
Core Graphics by up to 9 levels, and Core Graphics' own corners are not quite symmetric.

**Offline fit.** WebKit's pixels for boxes at 2x were compared with Core Graphics filling
`CGPath(roundedRect:)` in a context scaled by 2 and flipped, as WebKit draws:

- With the box's edges rounded to target pixels, as H48 found, radii 8, 15 and 12.25 matched
  exactly.
- A 3.3px radius matched only once it was rounded down to 1/64 CSS pixel, WebKit's layout unit.
- A box at 20.25, 10.75 sized 40.5×30.25 kept a difference of 10 levels over 113 pixels under
  every snapping tried. Unsnapped, the difference was 187.
- Per-corner radii such as `20px 10px` are outside the display list, which has one radius.

**Formal check.**

- **Which boxes.** Only borderless boxes with a radius whose transform is the identity. Their
  edges snap to whole target pixels, so only the corners depend on the radius. Borders and
  transforms keep the distance field.
- **Mask.** Core Graphics fills a rounded rectangle with the box's radius, at most
  `2 × ceil(radius) + 2` pixels on each axis. Its first and last pixels on each axis are the
  corners, and its middle pixel lies past both arcs, on the straight edge. The shader reads the
  corners at the box's corners and the middle row and column between them. A box narrower than
  that uses a mask of its own width, which is then the box itself.
- **Radius.** WebKit's radius is rounded down to 1/64 CSS pixel and shrunk to half the box. The
  mask's key is the radius in 1/64 target pixels, its size and the scale.
- **Translation.** The mask is filled at the origin, and the box is placed at whole target
  pixels. Core Graphics' coverage is assumed not to change under whole-pixel translation; the
  module test fills each box where it is and compares.
- **Memory.** Masks over 256 pixels on a side, radii over about 127 target pixels, keep the
  distance field. One 1024² R8 atlas is 1 MiB. When it fills, a fresh atlas replaces it and the
  frame's masks are placed again, so a frame's boxes all read one texture.
- **Cost.** One small Core Graphics fill per new mask. Per frame, a key and a dictionary lookup
  per rounded box, and one texture read per fragment.

**Measurement.** A temporary hosted probe drew black boxes over a white page at 2x and compared
WebKit's RGB with the canvas, as largest difference and channel values that differ:

| box | before | after |
|---|---|---|
| 40×30, 8px radius | 35, 396 | 0, 0 |
| 40.5×30.25 at 20.25, 10.75, 8px | 157, 828 | 10, 339 |
| 3.3px radius | 32, 180 | 0, 0 |
| 15px radius | 35, 732 | 1, 3 |
| 41×31 at 20.5, 10.5, 12.25px | 35, 612 | 1, 3 |
| 120×30 pill, 999px | 35, 732 | 0, 0 |
| 2px radius | 35, 108 | 0, 0 |
| 4.5px radius | 38, 252 | 0, 0 |
| 24px radius | 39, 972 | 1, 3 |
| 6px radius, `rgb(40, 120, 200)` | 28, 300 | 1, 124 |
| 150×45, 16px radius | 35, 756 | 0, 0 |

The remaining one-level differences in black are one pixel each. The colored box differs by one
level where blending rounds differently.

**Change.**

- `WebWidgetCornerMasks` computes each box's key, fills masks with Core Graphics and packs them
  into the atlas.
- The renderer passes each item's mask slot to the box fragment, whose coverage for such a box is
  the mask texel.
- A module test fills four rounded boxes, including a pill and a fractional box, with Core
  Graphics where they are and expects the canvas alpha to match at every pixel, from three masks.
  It fails without the change.

**Result.** Confirmed. Borderless rounded boxes now match WebKit's pixels at whole-pixel
positions, and are within 10 levels at fractional ones.

**Concern for the next iteration.** Rounded boxes with borders, and images with rounded corners,
still use the distance field. Whether WebKit's border ring is the difference of two Core
Graphics fills, and how it clips images, is next to measure.

### H50: WebKit fills rounded borders as even-odd rings

**Hypothesis.** H49 left rounded boxes with borders, and images with rounded corners, on the
distance field. WebKit fills a uniform border as the even-odd fill of the outer and inner
rounded rectangles, and clips an image to the rounded rectangle, both with Core Graphics, so
masks filled the same way would match them too.

**Offline fit.** A temporary hosted probe recorded WebKit's pixels at 2x, and Core Graphics
redrew each box several ways:

- **Ring.** The even-odd fill of the snapped outer rectangle and the inner rectangle matched
  exactly. The inner rectangle is inset by the border width rounded to target pixels, with the
  radius less the border width. A stroke along the middle of the ring matched as well, and an
  even-odd clip was a level off on a few pixels.
- **Background under the border.** Filling the background on the outer path differed by 64
  levels at the corners, and on the inner path by 63. Shrinking it by one target pixel on each
  side, with the same radius, matched exactly. This is WebKit's background bleed avoidance
  under an opaque border. Shrinking the radius as well was a level off.
- **Translucent border.** A border at 50% alpha over a background differed by 32 levels at the
  outer edge under every variant, and more with the shrunk background. WebKit paints
  translucent borders another way, which this does not model.
- **Image.** Clipping to the snapped rounded rectangle matched a fill of it exactly. An image at
  20.25, 10.75 kept 13 levels over 468 values. No snapped edges or radius within ±0.5px in 1/64
  steps removed that, as at H49's fractional box.

**Formal check.**

- **Which items.** Rounded boxes and images without a transform. A box's border must be opaque,
  and its border width at least half a target pixel; a translucent or thinner border keeps the
  distance field for the whole box.
- **Ring mask.** Its key adds the border width in target pixels and the inner radius. It is at
  most `2 × max(ceil(radius), border) + 2` pixels on a side, so its middle row and column lie
  past both corners. A box with no inner rectangle fills the whole outer path.
- **Background mask.** A rounded rectangle two pixels narrower and shorter than the box, read
  one pixel in from each snapped edge.
- **Shaders.** Each item's slots are its fill mask, its ring mask and the fill's inset. The box
  fragment takes the fill from the first and the ring from the second, and composites them as
  before. The image fragment takes its clip from the fill mask.
- **Cost.** A bordered box adds one mask and one texture read per fragment.

**Measurement.** The probe drew black borders over a white page, and blue backgrounds where
noted, comparing RGB as largest difference and channel values that differ:

| box | before | after |
|---|---|---|
| 60×40, 8px radius, 2px border | 35, 696 | 0, 0 |
| 3px border, background | 86, 480 | 0, 0 |
| 61×41 at 20.5, 10.5, 12.25px, 1.5px border | 35, 1128 | 1, 3 |
| 4px radius, 6px border | 37, 216 | 0, 0 |
| 120×40, 16px radius, 1px border, background | 86, 1136 | 1, 96 |
| image, 8px radius | 35, 396 | 0, 0 |
| image at 20.25, 10.75, 12.5px | 159, 1146 | 13, 468 |
| 10px radius, translucent border, background | 55, 1888 | 55, 1888 |
| 20px radius, 4px border | 39, 1728 | 1, 6 |

**Change.**

- `WebWidgetCornerMasks.request(of:borderAlpha:scale:)` returns an item's fill and ring masks and
  the fill's inset, and `rasterize` fills a ring as the even-odd fill of two rounded rectangles.
- The box fragment reads the fill and the ring from the masks; the image fragment reads its clip.
- A module test draws three bordered boxes, one over a background, and expects the canvas to
  match Core Graphics drawing them as WebKit does within a level. It fails without the change.

**Result.** Confirmed. Opaque rounded borders, their backgrounds and rounded images match
WebKit's pixels at whole-pixel positions, within a level where blending rounds.

**Concern for the next iteration.** Translucent rounded borders still differ by up to 55 levels,
and fractional rounded boxes and images by up to 13. Both are rarer than the cases fixed here.

### H51: the yardstick covers boxes, composited in 8-bit steps

**Hypothesis.** H48 to H50 were measured with temporary probes, which nothing keeps. Box and
image rows in `WebWidgetPixelComparisonHostedTests` would hold those results against WebKit. The
remaining one-level differences on colored rounded edges are rounding: Core Graphics composites
a fill's coverage in 8-bit steps, as it composites text.

**Formal check.**

- **Rows.** Each row's own div becomes the box: a fractional square box with and without a
  border, an 8px rounded box, a pill, a rounded box with a border over a background, a border
  wider than its radius, a fractional rounded box, a translucent rounded border, and a rounded
  image at whole and fractional positions. The image decodes after the first frame asks for it,
  so the test draws a second frame half a second later.
- **Composite.** Offline, Core Graphics filled a color through an 8-bit clip mask over a
  destination, for sweeps of color components, color alpha, coverage, and opaque, translucent
  and transparent destinations. The text composite's terms reproduced all but one of 191250
  results: an opaque color divides `s a` and `d (255 - a)` by 255 apart, as `n + n / 256 + 1` in
  1/256 steps; a translucent color rounds its premultiplied color, effective coverage and terms.
  Unlike text, opaque black takes the same terms.
- **Blending.** Fixed-function blending can't round this way, so the box pipeline reads the
  canvas pixel under it, as the text pipeline does, and blends in the shader. A box drawn from
  masks, with no opacity or clip, composites its background and then its border as two fills.
  Every other box blends source-over as before.
- **Order.** Overlapping boxes in one instanced draw read the canvas in draw order on Apple
  GPUs, as overlapping glyph quads already do.

**Measurement.** The new rows against WebKit, as largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| box-frac, box-frac-border, round8, round-border, round-img | 0, 0 | 0, 0 |
| round-pill | 1, 182 | 0, 0 |
| round-thick | 1, 44 | 0, 0 |
| round-frac | 10, 113 | 10, 113 |
| round-img-frac | 11, 156 | 11, 156 |
| round-border-translucent | 55, 1560 | 55, 1560 |

Every text row is unchanged.

**Change.**

- The yardstick gains the box and image rows. The last three are baselined, with H49 and H50
  named as their causes.
- `webWidgetCompositeFill` composites a fill in 8-bit steps. The box fragment reads the canvas
  pixel and uses it for boxes drawn from masks, and blends every other box itself.
- The rounded border module test puts a mid-tone background on a white page and now expects an
  exact match. It fails without the 8-bit composite.

**Result.** Confirmed. Opaque rounded boxes match WebKit exactly at whole-pixel positions in
any color, and the yardstick keeps H48 to H51 measured.

**Concern for the next iteration.** Rounded images still blend in floating point, and the
fractional rounded rows keep up to 11 levels.

### H52: WebKit scales radii with the snapped box

**Hypothesis.** H49 and H50 left boxes and images at fractional positions up to 11 levels off,
under every snapping rule and radius tried. The corner itself may differ: if snapping the box
also scales its radii on each axis, the corners become slightly elliptical.

**Offline fit.** For H50's image at 20.25, 10.75, sized 60.5×40.25 with a 12.5px radius,
horizontal and vertical radii were searched independently in 1/64 steps. A horizontal radius of
12.5 and a vertical one of 12.42 left one level on 12 values. The snapped box is 60.5 by 40 CSS
pixels, and `12.5 × 40 / 40.25` is 12.42. For H49's box at 20.25, 10.75, sized 40.5×30.25 with
8px, a vertical radius of `8 × 30 / 30.25` matched exactly where the circle left 10 levels. The
radius quantized again to 1/64 was worse, so the scaled radius is not rounded.

**Formal check.**

- **Radii.** Each radius is the CSS radius, rounded down to 1/64 and shrunk to fit as before,
  times the snapped box's target pixels per CSS pixel on that axis. A box whose snapped size
  equals its size times the scale keeps a circle, so every whole-pixel result stands.
- **Fitting.** Radii that don't fit shrink by one factor on both axes, as CSS shrinks them. A
  per-axis clamp made a 2:1 pill's shrunk background elliptical and broke H50's match.
- **Keys.** A mask's key holds both radii as floats in target pixels. Its size on each axis
  follows that axis's radius.
- **Test reference.** Filling every box in one Core Graphics path rasterized a pill a level
  differently once an elliptical box joined it. WebKit fills each box on its own, and the test
  now does too.

**Measurement.** Yardstick rows against WebKit, as largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| round-frac | 10, 113 | 0, 0 |
| round-img-frac | 11, 156 | 0, 0 |

Every other row is unchanged.

**Change.**

- `WebWidgetCornerMasks` keys hold horizontal and vertical radii, scaled by the snapped box,
  and fit them by one factor.
- Both baselines go. Both module tests now expect the scaled radii from Core Graphics filling
  each box on its own, and they fail with circular radii.

**Result.** Confirmed. Rounded boxes, borders and images match WebKit exactly at fractional
positions too. The only box row still baselined is the translucent rounded border.

**Concern for the next iteration.** Translucent rounded borders differ by up to 55 levels.
WebKit draws them by a separate path, so matching it would mean modeling that path's clips and
layers.

### H53: WebKit paints translucent rounded borders in a clipped layer

**Hypothesis.** The last baselined box row, a translucent rounded border over a background,
differed by 55 levels at the outer edge under every fill and ring that H50 tried. WebKit may
paint it in another order: the background and border into a layer, clipped by the box's path.

**Offline fit.** H50's probe pixels were solved for the background's and the ring's effective
coverage at each outer-edge pixel, against Core Graphics' coverage `o` of the outer path. In the
red channel, everything covered the pixel by exactly `o`. In the blue channel, which the blue
background leaves alone, the border covered it by `o²`. That is a layer holding the background
at full coverage and the ring at its own coverage, composited through a clip of coverage `o`.
Modeled in 8-bit steps, it matched every pixel of the row. A probe of six more boxes then
found:

- **No background.** A translucent border alone differed by 32 levels as a layer, and matched
  as the ring filled on its own. Without a background, WebKit has nothing to keep from bleeding.
- **Inner radii.** A fractional translucent pill was 2 levels off. Inner radii equal to the
  scaled outer radii less the border matched it exactly. H50's rule, the CSS inner radius scaled
  as in H52, did not; the two agree wherever snapping doesn't resize the box.
- **Everything else.** A translucent background, translucent white over a dark background, a
  border wider than its radius and a faint wide-radius border all matched exactly as layers.

**Formal check.**

- **Composite.** The layer starts transparent. The background is filled into it at coverage 255
  inside the path, and then the ring at its mask's coverage, both in H51's 8-bit fill steps. The
  layer is then composited over the canvas through the outer path's coverage `a`: `e` is
  `a × alpha / 255` rounded, each channel is `layer × a / 255` rounded plus
  `d × (255 − e) / 255` rounded, and alpha is `e` plus the destination's term. This is the
  translucent text composite's shape with a premultiplied source.
- **Masks.** A layered box reads the unshrunk fill mask, since WebKit doesn't shrink its
  background, and its ring. `Slots.inset.y` marks it.
- **Fallback.** A layered box under opacity or a clip blends as before.

**Measurement.** Yardstick rows against WebKit, as largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| round-border-translucent | 55, 1560 | 0, 0 |
| round-border-translucent-alone (new) | — | 0, 0 |
| round-pill-translucent-frac (new) | — | 0, 0 |

Every other row is unchanged, and the six probe boxes all match.

**Change.**

- `WebWidgetCornerMasks.request` takes the fill's alpha too, and requests a layer for a
  translucent border over a background. Inner radii are the outer radii less the border.
- The box fragment paints a layered box with `webWidgetCompositeLayer`.
- The yardstick loses its last box baseline and gains the two new rows.
- A module test draws a translucent border over an opaque background, one alone, and a
  fractional pill over a translucent background. It expects an exact match with Core Graphics
  filling each into a clipped transparency layer, and fails without the layer. The opaque
  border test expects the new inner radii, and fails with the old ones.

**Result.** Confirmed. Every box row in the yardstick matches WebKit exactly: square, rounded,
bordered opaque or translucent, and images, at whole and fractional positions. The only rows
still baselined are the synthetic bold oblique Chalkduster text.

**Concern for the next iteration.** Rounded boxes under a transform or opacity, and per-corner
radii, still use the distance field. The display list carries one radius, so per-corner radii
would need the capture to send four.

### H54: WebKit composites opacity as an 8-bit layer

**Hypothesis.** An element under CSS opacity is painted into a transparent layer, which WebKit
composites at the opacity in Core Graphics' 8-bit steps. The shaders multiplied opacity into
each item's coverage in floating point, which rounds differently.

**Measurement before.** Temporary yardstick rows put boxes and text under opacity, as largest
difference and pixels that differ:

| row | before |
|---|---|
| square box at 0.5 | 0, 0 |
| fractional square box at 0.7 | 1, 9680 |
| rounded box at 0.5 | 1, 58 |
| rounded box with a border at 0.6 | 0, 0 |
| square box with a border at 0.6 | 0, 0 |
| black text at 0.5 over white | 0, 0 |
| yellow bold text at 0.7 over gray | 2, 7224 |

**Formal check.**

- **Composite.** Offline, Core Graphics filled a color inside a transparency layer under
  `setAlpha`. H53's layer composite, with the coverage `floor(alpha × 255 + 0.5)`, reproduced all
  2268 results.
- **Boxes.** A box under opacity is painted in 8-bit steps into a transparent layer: its fill
  and ring, or H53's clipped layer. That layer is composited over the canvas at the opacity. A
  box at full opacity is drawn as before. The float path no longer multiplies by opacity, since
  only full opacity reaches it.
- **Text.** A line texture under opacity composites its slices into a transparent layer, then
  composites the layer. The glyph atlas composites glyph by glyph, which can't be one layer
  where synthetic bold impressions overlap, so a line under opacity is no longer aligned for the
  atlas and is drawn from a texture.
- **Groups.** Each item is its own layer. An ancestor's opacity over several overlapping items
  is still not grouped.
- **Yardstick height.** Adding rows changed WebKit's own pixels at three edge pixels of a pill
  row far above them, by one level. The pill matched exactly on the shorter page, so WebKit's
  tiles evidently depend on the page's height. That row is baselined at its new value.

**Measurement after.** Every new row matches exactly, and so does every existing row, except
the pill row above.

**Change.**

- The box fragment paints boxes under opacity into an 8-bit layer and composites it, and so
  does the text fragment for line textures.
- `WebWidgetTextRasterizer` doesn't align lines under opacity for the atlas.
- The yardstick gains four box rows and one text row under opacity.
- A module test draws a fractional translucent box and a bordered rounded box under opacity.
  It expects an exact match with Core Graphics drawing each into a transparency layer under
  `setAlpha`, and fails with a floating-point composite.

**Result.** Confirmed. Boxes and text under their own opacity match WebKit exactly.

**Concern for the next iteration.** Images under opacity, and a group's opacity over several
items, are still approximated.

### H55: images under opacity are layers too

**Hypothesis.** H54's layer composite applies to images as it does to boxes: WebKit draws an
image under opacity into a transparent layer, clipped by its path, and composites the layer at
the opacity in 8-bit steps.

**Measurement before.** Temporary yardstick rows put the opaque test image under opacity, as
largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| image at 0.6 | 0, 0 | 0, 0 |
| fractional image at 0.7 | 1, 9680 | 0, 0 |
| rounded image at 0.5 over gray | 1, 50 | 0, 0 |

**Formal check.**

- **Composite.** The image's sampled color is filled into a transparent layer through its
  clip coverage, as a fill, and the layer goes over the canvas with H53's layer composite at
  `floor(opacity × 255 + 0.5)`. This is the arithmetic that matched Core Graphics in H54.
- **Full opacity.** An image at full opacity keeps a floating-point source-over composite,
  which the shader now does itself, since the image pipeline reads the canvas pixel under it,
  as the box pipeline does.

**Yardstick height.** The three rows made a second pill row, the translucent fractional pill,
differ by one level at three edge pixels in WebKit's own drawing, as H54's rows did for the
first pill. The differing pixels lie in both directions. H54 guessed that WebKit's tiles depend
on the page's height. An offline check of a different idea, that Core Graphics' coverage depends
on how far the path lies from the origin, found none: a pill filled at offsets up to 16384
target pixels kept identical coverage. The cause stays unknown, and that row is baselined like
the first.

**Change.**

- The image pipeline reads the canvas pixel under it, and its fragment paints an image under
  opacity into an 8-bit layer and composites it.
- The yardstick gains three image rows under opacity.
- A module test draws a fractional square image and a rounded image under opacity. It expects
  an exact match with Core Graphics filling them in transparency layers under `setAlpha`, and
  fails with the floating-point composite.

**Result.** Confirmed. Images under their own opacity match WebKit exactly.

**Concern for the next iteration.** An ancestor's opacity over several overlapping items is
still approximated item by item. The pill rows' sensitivity to the page's height is
unexplained.

### H56: group opacity, and a yardstick that drifts on a tall page

**Hypothesis.** Overlapping items under one ancestor's opacity are what is left of opacity,
and the gap is large where they overlap. Separately, the pill rows that drifted by a level as
rows were added in H54 and H55 point at a property of WebKit's drawing, not of ours.

**Measurement.** Temporary rows put content under an ancestor's opacity, as largest difference
and pixels that differ:

| row | result |
|---|---|
| badge: background and bold text under 0.6 | 56, 3497 |
| two overlapping boxes under 0.5 | 59, 3200 |
| a box at 0.5 inside 0.5 | 0, 0 |

Nested opacity over one item already matches. Only overlap differs: each item is composited in
its own layer, so the background shows through the text and the lower box through the upper.

**Formal check of the group.** WebKit paints the element's subtree into one transparent layer
and composites it once. Modeling that needs the subtree's extent of items and its own opacity in
the display list, which carries only each item's multiplied opacity. The draft's Effects table
and BeginEffect and EndEffect runs carry exactly that. Within today's list it needs a wire
change, a group table kept in step with partial frames' opacity updates, and offscreen passes,
which must run before the canvas pass because the canvas is memoryless. That belongs with the
Effects table rather than a stopgap in the old format. No change to rendering is made. The two
rows stay in the yardstick with baselines that measure the gap.

**The yardstick's drift.** With these rows, a third rounded row drifted. The differing pixels
lay near 14000 target pixels down the page, inside 512-pixel tiles rather than at their edges,
so tiling is not the cause. An offline check filled the same rounded rectangles at several
depths of a 16400-pixel-tall bitmap. Core Graphics matched its fill at the top down to 4096
pixels, and differed by a level at 1 to 4 pixels from 8192 pixels down. The yardstick's page
was 8000 CSS pixels tall at 2x. Core Graphics' coverage drifts at large device coordinates, so
the rows are now drawn on pages of 32 rows, 3584 target pixels each.

On short pages, one row still differed: the translucent fractional pill, at the same three
pixels. Its pixels from the renderer were the same with and without H55's image rows on its
page; WebKit's changed by a level. Something about images under opacity on a page changes how
WebKit draws a translucent layer elsewhere on it, which no display list can tell. Rows with
images are now drawn on pages of their own.

**Change.**

- The yardstick draws its rows on pages of 32, with image rows on pages of their own.
- Both pill baselines are gone, and every box and image row matches exactly.
- The yardstick gains three rows under an ancestor's opacity. The two with overlap are
  baselined at their measured gap.

**Result.** Partly confirmed. The gap of group opacity is measured and left to the Effects
table. The drift was the yardstick's: Core Graphics at large coordinates, and WebKit's drawing
depending on images on the same page.

**Concern for the next iteration.** Group opacity waits for the Effects table. The Chalkduster
rows are the only other rows with baselines.

### H57: boxes under transforms, and a shorter yardstick page

**The yardstick first.** H56's pages of 32 rows weren't short enough. Adding rows under
transforms moved the translucent fractional pill by a level again. Offline, Core Graphics
painted H53's clipped layer for that pill identically in bitmaps up to 1120 pixels tall, and a
level apart at 6 pixels in bitmaps 1792 pixels tall and more. A plain fill drifts only from
about 8192. H56's explanation, images on the page, was this height in disguise. The yardstick
now draws pages of 8 rows, 896 target pixels, and no longer gives images pages of their own.

**Hypothesis.** Under a pure translation, WebKit rounds the translation to whole target pixels
and draws as without one.

**Measurement before.** Temporary rows under transforms, as largest difference and pixels that
differ:

| row | before | after |
|---|---|---|
| box under translate(10.25px, 0.5px) | 39, 4 | 0, 0 |
| box under scale(1.5) | 22, 2 | 0, 0 |
| box under scale(1.3, 1.17) | — | 0, 0 |
| bordered box under translate(10.25px, 0.3px) | 117, 405 | 34, 404 |
| rounded box under translate | 29, 128 | 29, 128 |
| rounded box under scale(1.5) | 31, 84 | 31, 84 |
| box under rotate(10deg) | 34, 411 | 34, 411 |
| rounded box under rotate(10deg) | 34, 386 | 34, 386 |

**Formal check.**

- **Translation.** Rounding the translation moved the box a whole pixel from WebKit's: WebKit
  leaves the 20.5-pixel translation fractional and covers the edge pixel by half. Refuted. The
  four differing pixels of the translated box were its corners, where the distance field gives
  a quarter-covered corner pixel the wrong value.
- **Coverage.** Offline, Core Graphics filled rectangles covering a pixel by fractions on each
  axis. It rounds the edges to 1/256 of a pixel, takes each axis's overlap `f` as
  `floor(f × 255)`, and multiplies the two as `floor(x × y / 255)`. That matched all 7225 cases,
  4225 on a 1/64 grid and 3000 at random fractions. `floor(area × 255)` missed 1811 of the grid,
  and the same product without rounding edges missed 639 of the random ones.
- **Composite.** With that coverage, a borderless box composites with H51's 8-bit fill.

**Change.**

- The vertex shader passes the target-pixel box of an item under a transform without rotation
  or skew.
- A borderless square-cornered box there is covered as Core Graphics covers an axis-aligned
  rectangle, composited in 8-bit steps.
- A bordered one is covered by its plain area in floating point, which is closer to WebKit than
  the distance field, but WebKit covers that border's edges by more than their area. Neither
  the 8-bit composite nor shrinking the background under the border, as H50 does for rounded
  boxes, came closer.
- The yardstick gains the rows above. Those not matching are baselined.
- A module test draws boxes under a fractional translation and a fractional scale. It expects an
  exact match with Core Graphics, and fails with the plain area.

**Result.** Partly confirmed. Borderless square boxes under translation and scale match exactly.
Rounding the translation was refuted.

**Concern for the next iteration.** Rounded boxes under translation and scale still use the
distance field. Masks could be rasterized at the box's fractional offset and scale. Rotations
and borders under transforms remain.

### H58: rounded boxes under a translation or scale

**Hypothesis.** WebKit fills a rounded box under a transform without rotation as the rounded
path of its snapped local box under that transform. A Core Graphics mask filled with the box's
offset within its edge pixels, and its scale, then covers it exactly.

**Measurement before.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| rounded box under translate(10.25px, 0.5px) | 29, 128 | 0, 0 |
| rounded box under scale(1.5) | 31, 84 | 0, 0 |
| rounded box under translate(3.3px, 0.7px) scale(1.3, 1.17) | — | 0, 0 |
| fractional box under translate(0px, 3px) | — | 0, 0 |
| fractional rounded box under translate(0.3px, 3px) | — | 0, 0 |

**Formal check.**

- **Snapping.** The last two rows place a box at fractional local coordinates under a
  translation. WebKit rounds the local box to whole target pixels first, as without a
  transform, and then transforms it. An older module test expected the translated box to keep
  an antialiased edge there; WebKit doesn't, and the test now expects the rounded edge.
- **Masks.** The mask's lookup is unchanged: it maps the box's whole pixels, rounded outward,
  to the mask's corners, middle row and middle column. The mask holds the box at its offset
  within its first pixel, under its scale, and shortened by whole pixels in the middle. That
  keeps its far edges at the same offsets within their pixels as the box's, and leaves the
  middle row and column on the straight edges. Core Graphics fills the path in the item's local
  canvas pixels, under the item's scale and the target scale, as WebKit does.

**Change.**

- `WebWidgetCornerMasks` requests a mask for a borderless rounded box under a translation or a
  positive scale. Its key gains the item's scale and where the box lies in the mask.
- The vertex shader computes the transformed box from the snapped local box, and the box
  fragment reads such a mask over the box's whole pixels.
- The yardstick's rounded rows under translation and scale lose their baselines, and it gains
  the three rows above that had none.
- A module test fills a rounded box under a fractional translation, and one under a fractional
  unequal scale. It expects an exact match with Core Graphics filling the path under the same
  transforms, and fails when the mask ignores the offset.

**Result.** Confirmed. Rounded boxes under a translation or scale match WebKit exactly.

**Concern for the next iteration.** Borders and images under such transforms, and rotations,
still use the distance field or plain area.

### H59: rounded borders under a translation or scale

**Hypothesis.** H58's masks extend to borders: WebKit fills the border ring and the background
shrunk under an opaque border (H50) as paths under the item's transform. Masks of both, filled
in the same frame at the box's offset and scale, cover them exactly.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| rounded box, 3px opaque border, under translate(10.25px, 0.3px) | 90, 480 | 0, 0 |
| rounded box, 2px border, under translate(3.3px, 0.7px) scale(1.3, 1.17) | 79, 562 | 0, 0 |
| rounded box, translucent border, under translate(10.25px, 0.3px) | 83, 1559 | 1, 3 |
| square box, 1.5px border, under translate(10.25px, 0.3px) | 34, 404 | 34, 404 |

**Formal check.**

- **Opaque borders.** The background is shrunk by a target pixel in the item's local pixels,
  before its scale, and the ring is the even-odd fill of the outer and inner rounded
  rectangles, whose radii are the local outer radii less the border. Both match.
- **Translucent borders.** H53 paints the background into the layer at full coverage, which
  holds when the box's edges lie on whole pixels. Between pixels, the background rectangle
  covers its edge pixels as Core Graphics covers an axis-aligned rectangle (H57). That took the
  row from 49 levels to 1. Three pixels stay a level apart, two where the corner meets the
  bottom edge and one on the top edge, and the row is baselined there.
- **Square borders.** Masks with zero radii were worse than the plain area: 93 levels with the
  background shrunk and 34 at 550 pixels without. WebKit draws square borders some other way,
  and they keep H57's plain area.

**Change.**

- `WebWidgetCornerMasks` requests the fill and ring masks of a rounded bordered box under a
  translation or scale. Its key gains how far the fill is inset in local pixels.
- The box fragment reads the ring over the same pixels as the fill, and under a transform
  paints a translucent border's background into the layer by the rectangle's coverage.
- The yardstick gains the three rounded rows above.
- A module test fills rounded boxes with opaque borders under a fractional translation and a
  fractional scale. It expects Core Graphics' fill under the same transforms within one level at
  one pixel, where H51's arithmetic is a level off, and fails when the background isn't shrunk.

**Result.** Confirmed for opaque rounded borders. Translucent ones are within a level, and square
ones are still unexplained.

**Concern for the next iteration.** Square borders under transforms, images under transforms,
and rotations.

### H60: images under a translation or scale

**Hypothesis.** An image under a translation or scale is drawn as H57 and H58 draw boxes: a
square one covers its edge pixels as Core Graphics covers a rectangle, and a rounded one is
clipped by a mask filled at its offset and scale.

**Measurement.** A 60 × 30 image of one opaque color, as largest difference and pixels that
differ:

| row | before | rectangle coverage, fill composite | final |
|---|---|---|---|
| under translate(10.25px, 0.3px) | 44, 124 | 1, 120 | 1, 121 |
| under translate(3.3px, 0.7px) scale(1.3, 1.17) | 45, 161 | 1, 157 | 1, 227 |
| rounded, under the translation | 56, 358 | 55, 329 | 1, 150 |
| rounded, under translation and scale | 56, 449 | 55, 414 | 1, 152 |

**Formal check.**

- **Clip.** A rounded image's edge pixel was half as dark in WebKit as with the mask alone.
  WebKit clips to the rounded path and draws the image with its own antialiased edges, so the
  two coverages multiply. With the product, the rounded rows went from 55 levels to 1 or 2.
- **Edges.** Offline, Core Graphics drew a one-color image into rectangles with fractional
  edges over white. It composites the image as a layer, each term rounded on its own (H53),
  not as H51's fill: half coverage gave 148 where no fill coverage does. Along the left edge
  the coverage is `floor(f × 255)`, as for a fill, but along the bottom edge it is about
  `ceil(f × 255)`. No product of the two matched where both edges are partial. Seven models
  missed between 716 and 3964 of 5596 cases. The edge rule stays unmodeled.
- **Composite.** With the layer composite, every row is within a level. The rounded rows halve
  their pixels, and the scaled square row gains some.

**Change.**

- The image fragment covers an image under a translation or scale by H57's rectangle coverage,
  times the mask of its rounded clip from H58, and composites it as a layer in 8-bit steps.
- `WebWidgetCornerMasks` requests masks for images under such transforms, as for boxes.
- The yardstick gains the four rows above, baselined at a level.
- A module test draws a square and a rounded image under fractional translations. It expects
  Core Graphics' drawing under the same transform and clip within a level, and fails when the
  clip alone covers the edge.

**Result.** Partly confirmed. Images under a translation or scale are within a level of WebKit.
The image edge rule, which differs between edges, is left open.

**Concern for the next iteration.** The image edge rule; square borders under transforms;
rotations.

### H61: rotated boxes by their exact area

**First, the image edge rule.** H60 left Core Graphics' image edges open. Along one axis, the
bottom edge fits `ceil(f × 255)` where the left fits `floor(f × 255)`. Nine products of the
two, with and without rounding edges to 1/256, missed between 1129 and 3504 of 5596 cases. The
rule stays open at a level, and the loop moved to a larger gap.

**Hypothesis.** Core Graphics covers a pixel of a rotated rectangle by about the exact area of
the pixel inside it. The distance field, 34 levels from WebKit on a rotated box, doesn't.

**Formal check.** Offline, Core Graphics filled a 40.5 × 19.2 rectangle rotated by 10 degrees
at a fractional center, and the exact area of each pixel inside it was computed by clipping
the pixel against the rectangle's edges. Of 138 partly covered pixels, `min(floor(area × 256),
255)` matched 114 and was a level off at the rest. `floor(area × 255)` was off at 72, 4 of them
by more than a level. Rounding the corners to 1/256 first didn't help.

**Measurement.** The rotated box row went from 34 levels at 411 pixels to 2 at 188. The rotated
rounded box keeps the distance field.

**Change.**

- The vertex shader passes the corners of the snapped local box under a rotation or skew.
- The box fragment covers a borderless square-cornered box there by its exact area, clipping
  the pixel against the box's four edges, as `floor(area × 256)`, and composites it in 8-bit
  steps.
- The yardstick's rotated box baseline tightens to 2 levels at 188 pixels.
- A module test fills a box rotated by 10 degrees at a fractional offset and expects Core
  Graphics' fill within two levels, and fails with the distance field.

**Result.** Partly confirmed. Rotated boxes are within two levels of WebKit, down from 34.

**Concern for the next iteration.** Rotated rounded boxes and borders, square borders under
transforms, and the image edge rule.

### H62: rotated rounded boxes by their flattened area

**Hypothesis.** H61's exact area extends to rounded boxes: a rotated rounded rectangle is
convex, so a pixel can be clipped against it with its arcs flattened into segments.

**Measurement.** As largest difference and pixels that differ, for the rotated rounded box row:

| change | result |
|---|---|
| distance field, before | 34, 386 |
| arcs flattened into 8 segments | 18, 217 |
| 32 segments | 3, 201 |
| 32 segments, clipped relative to the pixel | 3, 198 |

**Formal check.**

- **Flattening.** With 8 segments a quarter arc deviates from the circle by up to about
  `r × (1 − cos(π/16))`, 0.4 pixel for an 18-pixel radius, which is the 18 levels seen. With 32
  segments it is under 0.03 pixel.
- **Precision.** The area is summed in single precision. Clipping at canvas coordinates near
  100 pixels left 4-level errors on straight edges. Clipping relative to the pixel's corner
  removed three pixels from the row.
- **Cost.** 132 edges per pixel is too much for a whole box, so only pixels within a pixel and
  a half of the edge, by the distance field, are clipped. The others are covered or empty. The
  result was unchanged.

**Change.**

- The vertex shader passes the snapped local box, its radii and the translation of a rotated
  item.
- The box fragment covers a borderless rotated rounded box near its edge by the area of the
  pixel inside it, its arcs flattened into 32 segments, as `floor(area × 256)`, and composites
  it in 8-bit steps.
- Polygon areas are now clipped relative to the pixel, for rotated square boxes too.
- The yardstick's rotated rounded baseline tightens to 3 levels at 198 pixels.
- A module test fills a rotated rounded box and expects Core Graphics within four levels: seven
  channel values in 160 × 256 pixels reach four. It fails with the distance field.

**Result.** Partly confirmed. Rotated rounded boxes are within three levels of WebKit, down from
34.

**Concern for the next iteration.** Rotated borders, which aren't convex, square borders under
transforms, and the image edge rule.

### H63: square borders under transforms as four sides

**Hypothesis.** WebKit covers a square border's outer edge more than its area under a fractional
translation (H57) because the border is painted twice there.

**Measurement.** In the translated border row, at a left edge pixel half inside the box near the
top, WebKit's color solves to the background at a coverage of 0.49 and the border at 0.755, about
`1 − (1 − 0.5)²`. A top edge pixel 0.4 inside gives 0.39 and 0.644, about `1 − 0.6²`, and the
corner pixel, 0.2 inside, gives a border coverage of 0.363, about `1 − 0.8²`. The inner edge pixel
gives 0.5, painted once.

| change | result |
|---|---|
| area, painted once, before | 34, 404 |
| outer edge pixels painted twice | 34, 756 |
| each side painted as its own rectangle | 0, 0 |

**Formal check.** Painting every outer edge pixel twice made the left and right edges worse below
row 19: there WebKit's edge pixels match a single coverage of 0.5. The doubling is confined to
the rows and columns where the top or bottom side crosses the left or right side. Four side
rectangles, the top and bottom across the whole width and the left and right down the whole
height, overlap exactly there, and a pixel inside both is filled twice. A pixel fully inside both
is unchanged by the second fill, so only the corners' edge pixels differ.

**Change.**

- Under a translation or scale, a square bordered box covers its background by the Core Graphics
  rectangle coverage and fills its border color over it once for each side rectangle with that
  side's coverage, in 8-bit steps.
- The translated border row matches WebKit exactly and leaves the yardstick's baselines.
- A module test fills translated and scaled square borders and expects Core Graphics filling
  the background and four side rectangles, exactly. It fails with the border painted as one
  ring.

**Result.** Confirmed. The row is exact, down from 34 levels at 404 pixels.

**Concern for the next iteration.** Whether untransformed square borders with fractional widths
and translucent square borders follow the same four sides, rotated borders, and the image edge
rule.

### H64: translucent square borders under transforms as one ring

**Hypothesis.** H63's four side rectangles fill a translucent border's corners twice, which
changes even pixels inside both sides. WebKit may paint a translucent border once instead.

**Measurement.** Two yardstick rows were added: a 1.5-pixel `rgba(220,40,20,0.5)` border under
`translate(10.25px,0.3px)` and a 2-pixel opaque border under `scale(1.13,0.87)`.

| row, change | result |
|---|---|
| opaque border, scale, with H63 | 0, 0 |
| translucent border, four sides | 59, 64 |
| translucent border, one ring | 1, 4 |

With four sides only the corner rows differed. WebKit's pixels inside both sides there are the
border at half alpha over the background, painted once, and its edge pixels match the side
painted alone.

**Formal check.** The union of the four sides is the ring between the outer and inner
rectangles, so a translucent border is covered by the outer rectangle's coverage minus the
inner one's. The remaining differences are 1 level at two corner pixels and two inner corner
pixels, where the ring's coverage is a difference of two rounded coverages rather than Core
Graphics' coverage of the even-odd path.

The two new rows moved the rows after them on their pages. The rotated rounded row now differs
at 199 pixels and the rounded image under a translation at 149, by one pixel each, with no
change to their drawing, as H57 found for positions on the page.

**Change.**

- Under a translation or scale, only an opaque square border is filled as four side rectangles.
  A translucent one is filled once with the ring's coverage, in 8-bit steps.
- The yardstick gains the two rows, the translucent one at a baseline of 1 level at 4 pixels.
- A module test fills translucent square borders under a translation and a scale and expects
  Core Graphics' even-odd ring within a level. It fails with four sides.

**Result.** Confirmed. The translucent row is within a level of WebKit, down from 59.

**Concern for the next iteration.** Square borders with different colors per side, rotated
borders, and the image edge rule.

### H65: rotated square borders by their sides' areas

**Hypothesis.** A square border under a rotation is painted as under a translation (H63, H64):
an opaque one as four side rectangles and a translucent one as their union. Each side is a
convex quadrilateral after the rotation, so H61's exact area applies to it.

**Measurement.** Two yardstick rows were added at the end of the list, so no other row moved: a
2-pixel `rgb(20,40,120)` and a `rgba(220,40,20,0.5)` border on a blue box under `rotate(10deg)`.

| row | distance field, before | sides' areas |
|---|---|---|
| opaque | 36, 777 | 4, 339 |
| translucent | 23, 777 | 3, 321 |

Of the opaque row's 339 differing pixels, 272 differ by 1 level, 57 by 2, 9 by 3 and 1 by 4,
along the outer edge as for borderless rotated boxes (H61).

**Formal check.** The sides are taken from the snapped local box and its inset by the border
width, under the item's linear transform and translation, as the rotated box's corners are. A
side with no area, from a border wider than half the box, is empty rather than clipped with no
orientation, which would cover the whole pixel.

**Change.**

- The vertex shader passes the target scale for an item under a rotation or skew in place of 1,
  so the fragment shader can inset the local box by the border width.
- A bordered square-cornered box there covers its background by the area of its box. An opaque
  border is filled once for each side by that side's area and a translucent one once by the
  outer area minus the inner, each as `floor(area × 256)`, in 8-bit steps.
- The yardstick gains the two rows, at baselines of 4 levels at 339 pixels and 3 at 321.
- A module test fills an opaque and a translucent rotated square border and expects Core
  Graphics within four levels: one channel value at a corner of the translucent box reaches
  four. It fails with the distance field.

**Result.** Confirmed. Rotated square borders are within four levels of WebKit, down from 36.

**Concern for the next iteration.** Rotated rounded borders, square borders with different
colors per side, and the image edge rule.

### H66: rotated rounded borders by their areas

**Hypothesis.** A rounded border under a rotation is painted as without one (H50, H53): under an
opaque border, the background shrunk by a target pixel and the even-odd ring over it; a
translucent border with its unclipped background in a layer clipped to the rounded box. H62's
flattened area applies to each rounded shape.

**Measurement.** Two yardstick rows were added at the end of the list: a 2-pixel opaque and a
translucent border with a 9-pixel radius on a blue box under `rotate(10deg)`.

| change | opaque | translucent |
|---|---|---|
| distance field, before | 86, 754 | 80, 755 |
| areas | 4, 343 | 4, 352 |
| areas, background not shrunk | 67, 533 | 4, 352 |

**Formal check.**

- **Shrink.** Without it, the background's edge shows through the opaque border's antialiased
  outer edge, 67 levels, as without a rotation (H50). The shrink keeps the radius, as the masks
  do.
- **Cost.** Each flattened shape clips the pixel against 132 edges. Only pixels within a pixel
  and a half of the outer or inner edge by the distance field are clipped, and for the shrunk
  background within the band from 2.5 pixels inside the outer edge to 0.5 outside it. The others
  are covered or empty.
- **Layer.** The translucent border's background is the box's rectangle by its exact area,
  unclipped, as in H53, and the layer is composited by the rounded box's area.

**Change.**

- A bordered rounded box under a rotation or skew covers its ring by the outer area minus the
  inner one, each with arcs flattened, as `floor(area × 256)`, in 8-bit steps.
- Under an opaque border, its background covers the area of the box shrunk by a target pixel.
  A translucent border is painted with the background into a layer composited through the
  rounded box's area.
- The yardstick gains the two rows at baselines of 4 levels at 343 and 352 pixels.
- A module test fills both and expects Core Graphics within five levels: three channel values,
  along both boxes' edges, reach five. It fails with the distance field.

**Result.** Confirmed. Rotated rounded borders are within four levels of WebKit, down from 86.

**Concern for the next iteration.** Square borders with different colors per side, the image
edge rule, and rotated images.

### H67: rotated images by edge ramps and clip areas

**Hypothesis.** An image under a rotation covers its pixels by the exact area of its box, as a
rotated box does (H61), times the area of its rounded clip.

**Measurement.** Two yardstick rows were added at the end of the list: the 60 × 30 image, square
and with a 9-pixel radius, under `rotate(10deg)`.

| change | square | rounded |
|---|---|---|
| distance field, before | 54, 169 | 56, 394 |
| box area, clip area | 23, 392 | 15, 304 |
| edge ramps multiplied, clip area | 1, 83 | 4, 228 |

**Formal check.**

- **Area refuted.** With the box's area, straight edge pixels differed by up to 14 levels where
  the distance field had differed by 1. Core Graphics doesn't cover a drawn image's edges by
  area but by a linear ramp a target pixel wide, as the distance field does. Only the corner
  pixel was far off, 54 levels, where the distance field takes the nearer edge.
- **Corners.** Ramping each axis on its own, `saturate(0.5 + inside / fwidth)`, and multiplying
  the two covers a corner pixel by both edges.
- **Clip.** The rounded clip is a filled path, covered by its flattened area (H62) near its edge,
  and multiplied with the ramps in 8-bit steps as under a translation (H60).
- **Rows.** The new rows changed the last page's height, which moved the rotated border row to
  331 differing pixels with no change to its drawing.

**Change.**

- An image under a rotation or skew covers its pixels by the product of its two edge ramps,
  times its rounded clip's flattened area, and is composited as a layer in 8-bit steps.
- The yardstick gains the two rows, at baselines of 1 level at 83 pixels and 4 at 228, and the
  rotated border row's baseline tightens to 331 pixels.
- A module test draws both with Core Graphics and expects them within four levels: one channel
  value reaches four. It fails with the distance field.

**Result.** Partly confirmed. Rotated images are within four levels of WebKit, down from 56,
by ramps rather than by area.

**Concern for the next iteration.** Whether images under a translation or scale also ramp their
edges, which would explain H60's unmodeled edge rule, square borders with different colors per
side, and group opacity.

### H68: translated image edges as ramps

**Hypothesis.** H67 found that Core Graphics ramps a rotated image's edges. If images under a
translation or scale ramp theirs too, that would explain H60's unmodeled edge rule.

**Measurement.** As largest difference and pixels that differ:

| image row | Core Graphics rectangle coverage (H60) | ramps of the unsnapped box | overlap of the snapped box, unrounded |
|---|---|---|---|
| translate | 1, 121 | 1, 120 | 1, 118 |
| scale | 1, 227 | 1, 156 | 1, 155 |
| rounded, translate | 1, 149 | 2, 240 | 2, 240 |
| rounded, scale | 1, 152 | 1, 188 | 1, 183 |

**Formal check.** On an axis-aligned pixel, a linear ramp a pixel wide across one edge is that
edge's overlap with the pixel, so ramps and area differ only in which box they take and in
rounding. Neither variant improved every row: the square rows lost pixels, the rounded ones
gained them and reached 2 levels. The 1-level differences come from how Core Graphics rounds
an image's coverage against its clip, not from the edges' geometry.

**Change.** None. The shader keeps H60's rectangle coverage.

**Result.** Refuted. Translated and scaled image edges aren't explained by ramps.

**Concern for the next iteration.** Square borders with different colors per side, and group
opacity in the Effects table.

### H69: rotated polygon vertices rounded to 1/256 pixel

**Hypothesis.** Core Graphics rounds an axis-aligned rectangle's edges to 1/256 of a pixel
(H57). If it rounds a rotated polygon's vertices the same way, the rotated rows' remaining 1-
and 2-level differences would close.

**Measurement.** As largest difference and pixels that differ:

| row | exact vertices | vertices rounded to 1/256 |
|---|---|---|
| rotated box | 2, 188 | 2, 184 |
| rotated border, translucent | 3, 321 | 3, 331 |
| rotated rounded border, translucent | 4, 352 | 4, 356 |

The other rotated rows were unchanged.

**Formal check.** Before the change, the rotated box's differing pixels were as often 1 level
brighter as darker in red and blue: 69 against 58 in blue, 8 against 13 in both. The rotated
border row was as balanced. Differences with no bias in sign are rounding noise, not a
geometric offset that rounding the vertices could remove, and the measurement moved rows both
ways by a few pixels.

**Change.** None.

**Result.** Refuted. The rotated rows' remaining differences are unbiased rounding noise.

**Concern for the next iteration.** What remains in the yardstick beyond noise is group opacity,
deferred to the Effects table, and per-side border colors, which the capture doesn't send; both
change the display list.

### H70: translated text lands its baseline on whole pixels

**Hypothesis.** The yardstick had no text under transforms. Text under a fractional
translation is drawn at its subpixel phase, which may not be where WebKit draws it.

**Measurement.** Three rows were added at the end of the list: `400 18px system-ui` black text
under `translate(10.25px,0.3px)`, `scale(1.13,0.87)` and `rotate(3deg)`. As largest difference
and pixels that differ for the translated row:

| change | result |
|---|---|
| phase of the whole translation, before | 255, 2109 |
| translation rounded to whole target pixels, half up | 253, 1852 |
| the same, half to even | 248, 691 |
| only the vertical translation rounded | 0, 0 |

The scaled row differed at 228 levels in 2367 pixels and the rotated one at 225 in 3528, with
no change in this iteration.

**Formal check.**

- **Vertical.** A column through a glyph showed WebKit's ink exactly one target pixel lower than
  LDTX's with the same values. The 0.6-pixel vertical translation had been folded into the
  line's phase and the baseline rounded once. WebKit rounds the baseline in layout and again
  after the translation, so the translation moves it by a whole pixel.
- **Horizontal.** Rounding the 20.5-pixel horizontal translation moved every glyph by a whole
  pixel. With half to even, the glyphs that still differed were one pixel off with the same
  shapes, which only drawing each glyph at its own subpixel position from the unrounded origin
  explains. WebKit keeps the horizontal fraction, as the phase already models.
- **Scope.** Only text items whose transform is a pure translation are snapped. Under a scale
  or rotation, the line is drawn from a raster made without it, which is the next gap.

**Change.**

- The renderer rounds the vertical translation of a text item under a pure translation to whole
  target pixels before drawing it, and keeps its horizontal translation.
- The yardstick gains the three rows. The translated row matches WebKit exactly; the scaled
  and rotated rows get baselines of 228 levels at 2367 pixels and 225 at 3528.
- A module test checks that only a purely translated text item's vertical translation is
  rounded.

**Result.** Confirmed for translations. Translated text matches WebKit exactly, down from 255
levels.

**Concern for the next iteration.** Text under a scale or rotation, which needs rasters made
under the item's linear transform.

### H71: scaled and rotated text rasterized under its transform

**Hypothesis.** Text under a scale or rotation is drawn from a raster made without it and
sampled through the transform (H70: 228 and 225 levels). WebKit draws it with Core Graphics
under the transform, so rasterizing it the same way should match.

**Measurement.** As largest difference and pixels that differ:

| change | scale | rotation |
|---|---|---|
| sampled raster, before | 228, 2367 | 225, 3528 |
| rasterized under the transform | 12, 16 | 244, 2372 |
| the same, glyph origins never quantized | 241, 2509 | 52, 1801 |
| quantized under a scale only | 12, 16 | 52, 1801 |
| the same, baseline not rounded in layout | 12, 16 | 108, 2038 |

**Formal check.**

- **Quantization.** Rasterized under the rotation, every stem was off by about a fifth of a
  pixel. Core Graphics had quantized each glyph's origin to a subpixel position, which WebKit
  doesn't under a rotation. Without quantization, the scaled row broke instead, so WebKit keeps
  it under a scale: it stays on for axis-aligned transforms and off for the others.
- **Baseline.** Rounding the baseline to device pixels in layout, before the transform, as
  without one (H70), halves the rotated row's error. The remaining differences under the
  rotation have the ink about 0.15 pixel higher at glyph tops and bottoms, which isn't modeled.
- **Texture.** The texture covers the columns the ink reaches, as without a transform (H43), so
  long lines fit. A line still too wide falls back to a lower raster scale sampled through the
  transform. Its rectangle is in canvas pixels on whole target pixels, the line's phase is that
  of the item's origin under the transform, and its quad is drawn without the transform.

**Change.**

- A text line under a scale, rotation or skew is rasterized under the item's transform at the
  target scale, cached by that transform and its phase, and drawn as a quad in canvas pixels.
- Glyph origins are quantized under axis-aligned transforms only.
- The yardstick's scaled and rotated text rows get baselines of 12 levels at 16 pixels and 52
  at 1801.
- A module test checks that a scaled and a rotated line are rasterized in canvas pixels around
  the transformed box and a translated one isn't. The wide-box test now expects its scaled line
  in canvas pixels. Both fail with the sampled raster.

**Result.** Confirmed for scales, partly for rotations: scaled text is within 12 levels of
WebKit at 16 pixels, rotated text within 52, both down from over 220.

**Concern for the next iteration.** The rotated text's remaining vertical offset.

### H72: the transformed baseline rounded in the page

**Hypothesis.** H71 rounds a transformed line's baseline to device pixels relative to the
item's top. WebKit rounds it in layout by its position in the page, which differs when the
item's top isn't on a device pixel, and would explain the rotated row's ink sitting about 0.15
pixel too high.

**Measurement.** As largest difference and pixels that differ:

| baseline | scale | rotation |
|---|---|---|
| rounded from the item's top (H71) | 12, 16 | 52, 1801 |
| rounded in the page | 12, 16 | 4, 1410 |

**Formal check.** Rounding `item.y + item.h − descent` and subtracting `item.y` puts the
baseline on the device pixel WebKit's layout puts it on before the transform moves it. The
scaled row is unchanged: its item's top is on a device pixel. Without the transform, the line
is rasterized relative to its origin at its phase, which already rounds the baseline in the
page (H70). Restoring H71's rounding brings the rotated row back to 52 levels, which its
yardstick baseline rejects.

**Change.**

- A line rasterized under its transform rounds its baseline by its position in the page.
- The yardstick's rotated text baseline tightens to 4 levels at 1410 pixels.

**Result.** Confirmed. Rotated text is within four levels of WebKit, down from 52.

**Concern for the next iteration.** Text under opacity and a transform, and skews.

### H73: skewed and translucent transformed text

**Hypothesis.** H71 and H72 cover any transform with a linear part, so text under a skew, and
under a rotation and opacity, should already be close to WebKit.

**Measurement.** Two rows were added at the end of the list: the text under `skewX(-12deg)` and
under `opacity:0.6;transform:rotate(3deg)`. As largest difference and pixels that differ:

| row | result |
|---|---|
| skew | 3, 870 |
| rotation and opacity | 3, 1259 |

**Formal check.** A skew isn't axis-aligned, so its glyph origins aren't quantized, as under a
rotation. Under opacity, the line's texture is composited as a layer at the opacity (H54) from
canvas pixels as from the item's own, so the transformed path changes nothing there. Both rows
are within the rotated row's four levels.

**Change.** The yardstick gains the two rows at baselines of 3 levels at 870 and 1259 pixels.
No other code changed.

**Result.** Confirmed.

**Concern for the next iteration.** The scaled text row's 12 levels at 16 pixels.

### H74: scaled text's device baseline on whole pixels

**Hypothesis.** The scaled text row's 16 differing pixels are mostly glyph bottoms on the
baseline rows, where LDTX is about 10 levels darker. Under an axis-aligned scale, where glyph
origins are quantized, Core Graphics might also land the baseline on a whole device pixel after
the transform.

**Measurement.** With the baseline's target-pixel row rounded under axis-aligned transforms, the
scaled row stayed at 12 levels in 16 pixels, and every other text row was unchanged.

**Formal check.** No change at all means the baseline was already on a whole target pixel: the
item's top under `scale(1.13,0.87)` and the page-rounded baseline (H72) land it there. The
remaining pixels are on glyph edges, not a misplaced line, so they come from how the glyphs are
rasterized at that scale.

**Change.** None.

**Result.** Refuted.

**Concern for the next iteration.** Beyond rounding noise of four levels or less, the yardstick's
remaining gaps are group opacity and per-side border colors, which change the display list,
and these 16 scaled glyph edge pixels.

### H75: emoji and overflow clips under a rotation

**Hypothesis.** H71's transformed rasterization covers color glyphs too, and a container's
`overflow:hidden` clips its children under a rotation as without one.

**Measurement.** Three rows were added at the end of the list: `Go 😀🎉 123` under
`rotate(3deg)`, a 60 × 30 `overflow:hidden` container under `rotate(10deg)` holding a wider red
child, and the same container without the rotation. As largest difference and pixels that
differ:

| row | result |
|---|---|
| emoji, rotated | 37, 808 |
| clip, rotated | 235, 3919 |
| clip, not rotated | 235, 3440 |

For the emoji row, the color layer's interpolation quality was swept:

| interpolation | result |
|---|---|
| default | 37, 808 |
| high | 37, 808 |
| medium | 41, 3038 |
| low | 100, 3050 |
| none | 134, 3103 |

**Formal check.**

- **Emoji.** In the emoji row, 85 pixels inside the emoji differ by more than 4 levels, against
  30 in its text. The default interpolation is already the closest, so the gap is in how Core
  Graphics picks or resamples the emoji's bitmap under a rotation, not in its filter.
- **Clips.** In the clip rows, 3481 of the rotated row's pixels are red only in LDTX: the child
  is drawn whole. The capture encodes no clip for an item; clips are only added when a child
  frame is embedded, as axis-aligned canvas rectangles. Clipping to an `overflow` box, even an
  untransformed one, needs the capture to send clips, which changes the wire format.

**Change.** The yardstick gains the three rows at baselines of 37 levels at 808 pixels, 235 at
3919 and 235 at 3440. No other code changed.

**Result.** Refuted for both. Rotated emoji are within 37 levels; overflow clips aren't
captured.

**Concern for the next iteration.** Overflow clips, group opacity and per-side border colors all
change the display list, and the rotated emoji's bitmap.

### H76: rotated emoji without glyph quantization

**Hypothesis.** H71 stops quantizing glyph origins under a rotation only in the coverage layer.
The color layer, which draws emoji, still quantizes them, which could explain H75's 37 levels.

**Measurement.** With the color layer's quantization following the coverage layer's, the rotated
emoji row stayed at 37 levels in 808 pixels, and every text row was unchanged.

**Formal check.** Within the emoji, WebKit's and LDTX's ink centroids are 0.09 and 0.03 pixel
apart, and their mean difference is 0.2 levels: the emoji are neither shifted nor lighter.
Their colors differ across the bitmap, as two resamplings do. H75 found the default
interpolation closest, so the difference lies in the bitmap Core Graphics picks or how it
resamples it under the rotation, which the color layer can't set.

**Change.** None.

**Result.** Refuted.

**Concern for the next iteration.** Overflow clips, group opacity and per-side border colors,
which change the display list.

### H77: a survey of CSS the yardstick didn't cover

**Hypothesis.** The yardstick found text under transforms (H70) and overflow clips (H75) only
once rows for them were added. Common CSS not yet compared may hide more gaps, some of which
the capture can send with the items it already has.

**Measurement.** Six rows were added at the end of the list. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| `text-decoration:underline` | 255, 729 | 255, 729 |
| `box-shadow:4px 4px 6px rgba(0,0,0,0.5)` | 118, 4490 | 118, 4490 |
| `linear-gradient(90deg, …)` background | 255, 7200 | 255, 7200 |
| `border-radius:0 12px 4px 8px` | 255, 245 | 255, 245 |
| `border-width:1px 3px 5px 2px`, one color | 135, 1216 | 0, 0 |
| `outline:2px solid` | 235, 1504 | 235, 1504 |

**Formal check.**

- **Not sent.** The capture reads one border width, color and radius, from the top side and top
  left corner, and no decorations, shadows, gradients or outlines. Each of those rows draws
  only what that leaves.
- **Sides.** H63 found that WebKit paints a square-cornered opaque border as four side
  rectangles. When the sides share one opaque color and differ only in width, sending the
  background and four filled boxes paints exactly that, with no new data in the display list.
  Different colors per side meet on diagonals and translucent sides would overlap, so both
  keep the single box.
- **Others.** An underline or an outline could also be sent as boxes, but its paint order needs
  care, because an outline is painted over the element's descendants. Shadows, gradients and
  per-corner radii need data the items don't have.
- **Tests.** The package's capture test suite has two failures, `pageTimeAdvancesOnlyThroughTheHost`
  and `advanceTicksEveryFrame`, with WebKit error 5, also with the capture script before this
  change.

**Change.**

- The capture sends square-cornered solid borders of one opaque color and different widths as a
  background box and four side boxes.
- The yardstick gains the six rows; the per-side border row matches WebKit exactly and the
  others get baselines.
- A capture test checks that such a border becomes four side boxes and a uniform one stays on
  its box.

**Result.** Confirmed for per-side widths. The others need display list changes or ordering.

**Concern for the next iteration.** Underlines as boxes, then outlines.

### H78: solid outlines as boxes

**Hypothesis.** A solid outline is a border drawn outside the border box by the outline's
offset, so the capture can send it as a transparent box item with that border, its radius grown
by the distance it lies outside, with no new data in the display list.

**Measurement.** A rounded outline row was added after the square one: `border-radius:8px`
with `outline:2px solid` and `outline-offset:1px`. As largest difference and pixels that
differ:

| row | before | after |
|---|---|---|
| square outline | 235, 1504 | 0, 0 |
| rounded outline, offset by 1px | — | 0, 0 |

**Formal check.**

- **Geometry.** The box is the border box grown by the offset plus the width on every side, its
  border the outline's width and color. WebKit rounds an outline along the element's radius
  grown by the same distance, which the rounded row confirms exactly.
- **Order.** WebKit paints an outline after the element's descendants. The capture keeps an
  element's items contiguous for partial frames, so the outline is sent right after the
  element's background, before its descendants. A descendant reaching over the outline, outside
  its border box, covers it where WebKit wouldn't. Neither row has one.
- **Underlines.** Their position and thickness come from the font's metrics, which the capture's
  script can't read, so they need data the text items don't have.

**Change.**

- The capture sends a solid outline as a transparent box item outside the element.
- The yardstick gains the rounded outline row; both outline rows match WebKit exactly and leave
  the baselines.
- A capture test checks the outline box's rectangle, radius and fill.

**Result.** Confirmed. Solid outlines match WebKit exactly, down from 235 levels.

**Concern for the next iteration.** Outlines under descendants that overflow, and the CSS that
needs display list changes.

### H79: shadows without blur as boxes

**Hypothesis.** An outer box shadow without blur is the border box grown by its spread and moved
by its offset, painted in its color under the element. Under an opaque background and opaque
borders, the part that the element covers never shows, so the capture can send each such shadow
as a filled box item before the element's own, with no new data in the display list.

**Measurement.** A row was added at the end of the list: a rounded box with two shadows, one
translucent with a spread of 2px and one opaque with none. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| two shadows without blur | — | 0, 0 |
| blurred shadow | 118, 4490 | 118, 4490 |

**Formal check.**

- **Order.** CSS paints the first listed shadow on top, so the capture sends them in reverse,
  all before the element's background.
- **Radius.** A rounded shadow's radius grows by the spread. When the radius is smaller than the
  spread, CSS Backgrounds 3 grows it by less, and the capture sends no shadow; a square box keeps
  square corners.
- **Covered part.** WebKit doesn't paint a shadow under its box. Sending a whole box under it is
  the same only where the background and borders are opaque, so other elements send none.
- **Blur and inset.** A blurred shadow needs a Gaussian falloff, and an inset one a clip inside
  the padding box. Both need data the box items don't have, and the capture sends neither.

**Change.**

- The capture sends each outer shadow without blur as a filled box item under an element with an
  opaque background and borders.
- The yardstick gains the row, which matches WebKit exactly and needs no baseline.
- A capture test checks the shadow boxes' order, rectangles, radii and colors, and that a blurred
  shadow is not sent.

**Result.** Confirmed. Shadows without blur match WebKit exactly.

**Concern for the next iteration.** Blurred shadows, which need a falloff in the shader and data
for it.

### H80: outlines after descendants in their layer

**Hypothesis.** H78 sends an outline right after its element's background, but WebKit paints it
after the element's descendants. Descendants painted in layers of their own are painted after
the outline instead, so only those in the element's own layer should go under it.

**Measurement.** Two rows were added at the end of the list, each a box with a 3px outline and a
child reaching over its top edge: one positioned absolutely, one in flow with a negative
margin. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| positioned child over the outline | 0, 0 | 0, 0 |
| child in flow over the outline | 220, 348 | 0, 0 |

**Formal check.**

- **Order.** WebKit paints a layer's outlines after its contents, each block's own after its
  children's. Positioned, transformed and translucent elements have layers of their own, painted
  after. The capture holds an outline until the walk leaves the element or reaches such an
  element, and sends the innermost first.
- **Partial frames.** An element's items were one range, which an outline sent later no longer
  joins. Its index is kept in the element's record as an extra item, which partial frames move
  and fade with the rest.
- **Approximation.** The capture paints in DOM order without layers, so a child in flow after a
  positioned sibling still goes over the outline, which WebKit paints first. Neither row has
  one.

**Change.**

- The capture sends an outline after its element's descendants in the same layer.
- Records keep the indices of outlines sent apart from their range, for partial frames.
- The yardstick gains the two rows, which match WebKit exactly and need no baseline.
- A capture test checks the order of an outline among its children and the next sibling, and
  the animated page gains an outline around children, so that partial frames are checked
  against whole captures with an extra item.

**Result.** Confirmed. Outlines over children in flow match WebKit exactly, down from 220
levels.

**Concern for the next iteration.** Paint order by layers in general, which DOM order only
approximates.

### H81: items in stacking order

**Hypothesis.** The capture sends items in document order, but WebKit paints positioned elements
and stacking contexts after the content in flow around them, and by z-index. Ordering the items
by WebKit's layers fixes overlaps that document order gets wrong, with no new data in the
display list.

**Measurement.** H80's row with a positioned child used `position:relative`, which replaces the
row's own `position:absolute` and puts the row in flow. It landed in place only because it was
the first such row, so the rows now rely on the row's own positioning. Four rows were added at
the end of the list. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| positioned child under a sibling in flow | 220, 1200 | 0, 0 |
| z-indices against document order | 220, 1200 | 0, 0 |
| negative z-index under a child in flow | 200, 600 | 0, 0 |
| outline under the next sibling's background | — | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Layers.** WebKit gives a layer to the root, positioned elements and stacking contexts. A
  layer paints its background, its negative z-index layers, its foreground, the content in flow
  outside other layers, and their outlines, children's before their parent's. It then paints
  its other layers by z-index, in tree order where they tie. A positioned element with
  `z-index:auto` isn't a stacking context, so the layers inside it are painted by the context
  that holds it.
- **Outlines.** WebKit paints a layer's outlines after all of its content in flow, so H80's
  outline also goes over a later sibling, which the new row confirms.
- **Partial frames.** An element's items are no longer one range, so each record keeps the
  indices of its items.
- **Approximations.** Within a layer, the capture keeps each element's background, then its
  text, then its children. WebKit paints all block backgrounds first, then floats, then inline
  content. The capture also ignores other stacking contexts: `isolation`, filters, and z-indices
  on flex and grid items.

**Change.**

- The capture keeps each element's background, foreground and outline items apart and places
  them in stacking order once the walk ends.
- Records keep their items' indices for partial frames.
- The yardstick's rows no longer override the row's positioning, and four rows were added that
  match WebKit exactly.
- A capture test checks the order of a stacking context's layers, H80's test now expects the
  outline after the next sibling, and the capitalization test makes each case a stacking
  context, so that its text stays in document order.

**Result.** Confirmed. Overlapping positioned elements and z-indices match WebKit exactly, down
from 220 levels.

**Concern for the next iteration.** Phases within a layer: floats, and text under the
backgrounds of later blocks.

### H82: paint phases within a layer

**Hypothesis.** H81 paints each element in a layer whole, its background, then its text, then
its children. WebKit paints a layer's contents in phases: the backgrounds of all its blocks,
then floats, then inline content. Following the phases fixes text under a later block's
background and floats over the blocks around them.

**Measurement.** Two rows were added at the end of the list: a block whose background reaches
up over the text of the block before it, and a float followed by a block in flow under it. As
largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| text over a later block's background | 160, 654 | 0, 0 |
| float over the following block | 220, 1440 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Phases.** CSS 2.1 appendix E and WebKit paint a layer's contents as block backgrounds in tree
  order, floats, inline content, then outlines. Inline content covers text, replaced elements,
  the backgrounds of inline boxes, and inline blocks.
- **Whole.** Floats and inline blocks are painted as if each were a stacking context, without
  taking its positioned descendants. The capture paints each of them whole, in its own phases,
  at its place in the layer's float or inline phase.
- **Order within inline content.** The capture sends an element's own text before its
  children's, where WebKit follows the line boxes. They can differ only where an element's text
  and an inline child's overlap.

**Change.**

- The capture paints a layer's contents in phases, with floats and inline blocks painted whole.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks the order of block backgrounds, a float, text, an inline box and an
  inline block holding a float.

**Result.** Confirmed. Text and floats overlapping blocks match WebKit exactly, down from 160
and 220 levels.

**Concern for the next iteration.** Stacking contexts the capture doesn't recognize:
`isolation`, filters, and z-indices on flex and grid items.

### H83: more stacking contexts, and flex items painted whole

**Hypothesis.** H81 recognizes stacking contexts only from transforms, opacity and z-indices on
positioned elements. CSS also makes them from `isolation:isolate`, fixed and sticky positions,
and a z-index on a flex or grid item, which needs no position. Flex and grid items are also
painted as inline blocks, whole. Recognizing these places their items as WebKit paints them.

**Measurement.** Three rows were added at the end of the list. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| negative z-index inside an isolated block | 235, 4000 | 0, 0 |
| flex item with a z-index under its next sibling in order | 220, 1600 | 0, 0 |
| flex item's text under the next item's background | 160, 833 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Contexts.** CSS makes a stacking context of an isolated element, a fixed or sticky one, and
  a flex or grid item with a z-index other than `auto`, positioned or not. The isolated row puts
  the negative layer between the block's background and its contents; without the context it
  went under the background, hoisted to the root.
- **Flex and grid items.** CSS Flexbox and Grid paint their items as inline blocks, each whole in
  the inline phase, so an item's text goes under a later item's background.
- **Not covered.** `order` changes the paint order of flex items (H84), and filters, masks, clip
  paths, blending and `will-change` also make stacking contexts. The capture sends none of their effects
  and no rows use them.

**Change.**

- The capture recognizes these stacking contexts and paints flex and grid items whole.
- The yardstick gains the three rows, which match WebKit exactly.
- A capture test checks an isolated block, flex items with and without a z-index, and a fixed
  element.

**Result.** Confirmed. These rows match WebKit exactly, down from up to 235 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H84: flex items in the order `order` sets

**Hypothesis.** CSS Flexbox and Grid paint items in order-modified document order: by their
`order` value, in document order among equal values. Sorting each element's children that way
before painting fixes the items that `order` moves.

**Measurement.** A row was added at the end of the list: a flex item with `order:2` and a
negative margin, which `order` places after its next sibling and over it. As largest difference
and pixels that differ:

| row | before | after |
|---|---|---|
| flex item moved by `order` | 220, 1600 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Scope.** Only flex and grid items have an `order` here; others keep 0 and their document
  order, because the sort is stable.
- **Layers.** The z-order lists are gathered from the same sorted children, so layers that tie on
  z-index also follow order-modified document order, as CSS specifies.
- **Partial frames.** The records stay in document order, so a parent still comes before its
  children when partial frames recompose maps.

**Change.**

- The capture sorts each element's children by `order` before painting.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks flex items with positive, negative and default `order` values.

**Result.** Confirmed. A flex item moved by `order` matches WebKit exactly, down from 220 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H85: text among inline children in document order

**Hypothesis.** H82 sends an element's own text before its children's. WebKit paints inline
content along the line boxes, so text after an inline child is painted after that child's
background. Interleaving each text node with the element's children in document order fixes a
child's background over the text that follows it.

**Measurement.** A row was added at the end of the list: a span whose background reaches over
the following text through a negative right margin. As largest difference and pixels that
differ:

| row | before | after |
|---|---|---|
| span background under the following text | 160, 256 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Order.** Line boxes follow document order within an element, so text that follows a child
  is painted after the child's inline box. Each text node's items are keyed by the nearest
  preceding sibling element with a record, and painted right after that child.
- **Hidden siblings.** An element with `display:none` has no record, so text after it is keyed by
  the visible sibling before it, or by the element's start.
- **Bidirectional text.** WebKit paints line boxes in visual order. Mixed-direction text could
  differ where a child's background overlaps text reordered across it; no row has it.
- **Tests.** The hosted text capture test expected an element's own text before its child's
  ("epsilon" before "delta"); it now expects document order.

**Change.**

- The capture paints an element's text interleaved with its children in document order.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks text around an inline box, a hidden span and an inline block, and the
  hosted text capture test expects document order.

**Result.** Confirmed. A span's background under the following text matches WebKit exactly,
down from 160 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H86: text shadows without blur as text

**Hypothesis.** A text shadow without blur is the line's glyphs drawn in the shadow's color,
moved by its offset, under the line. The capture can send each as a copy of the line's text
item, with no new data in the display list.

**Measurement.** A row was added at the end of the list: a line with an opaque and a translucent
text shadow without blur. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| two text shadows without blur | 235, 3245 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Order.** WebKit paints each text run's shadows before its text, the last listed first, so
  each line's copies are sent before the line, in reverse.
- **Geometry.** A glyph's position is absolute in the item, so a copy moves the line and every
  glyph by the offset, as moved lines are already reused. The offset is in the element's own
  coordinates, which the item's transform maps, as CSS specifies.
- **Blur.** A blurred text shadow needs a Gaussian falloff, as blurred box shadows do, and the
  capture sends no shadows for an element that has one.

**Change.**

- The capture sends each text shadow without blur as a copy of the line under it.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks the copies' order, colors and offsets, their glyphs included.

**Result.** Confirmed. Text shadows without blur match WebKit exactly, down from 235 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H87: double borders as two borders

**Hypothesis.** A double border is two stripes a third of its width each, with the background
showing between them. The capture sends it as one solid border, so the gap is missing. Sending
two bordered boxes, the outer one on the background and the inner one inset by two thirds,
draws it with no new data in the display list.

**Measurement.** Two rows were added at the end of the list: a square 7px double border and a
rounded 6px one. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| square, 7px | 255, 1700 | 64, 36 |
| rounded, 6px | 255, 1649 | 1, 5 |

Every other row was unchanged.

**Formal check.**

- **Thirds.** At 2x, WebKit splits the 7px border into 5, 4 and 5 device pixels, and the 6px one
  into 4, 4 and 4. The capture sends exact thirds, and the renderer rounds box and border edges
  to whole target pixels, which gives the same stripes.
- **Radii.** The inner stripe's outer edge is inset by two thirds of the width, so its radius
  shrinks by as much, which the rounded row matches to one level.
- **Square corners.** WebKit draws each stripe as four mitered sides, whose antialiased edges
  meet on the corner's diagonal and leave a seam at 75% coverage. Box items draw no diagonal
  edges, so those 36 pixels stay as the row's baseline.
- **Not covered.** Sides of different widths, styles or colors keep the single border, and
  dashed and dotted borders still draw as solid ones.

**Change.**

- The capture sends a uniform double border as two bordered boxes.
- The yardstick gains the two rows, with baselines for the seams and one rounded level.
- A capture test checks both boxes' rectangles, radii, widths and fills.

**Result.** Confirmed. Double borders match WebKit apart from the square corners' seams, down
from 255 levels in about 1,700 pixels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H88: shadows around boxes that don't cover them

**Hypothesis.** H79 sends a shadow without blur only under an element that covers it, because
WebKit paints no shadow under the border box. Around a square box, the shadow's visible part is
its box minus the border box, at most four rectangles, which the capture can send as filled
boxes.

**Measurement.** A row was added at the end of the list: a translucent square box with an opaque
shadow with a spread and a translucent one. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| shadows around a translucent box | 235, 2812 | 1, 816 |
| with translucent square boxes in 8-bit steps | 1, 816 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Parts.** The bands above and below the border box span the shadow box's width, and those to
  its left and right span the height between them, so the parts don't overlap and a translucent
  shadow is painted once everywhere.
- **Rounded corners.** The part of a rounded shadow outside a rounded box has curved inner edges,
  which filled boxes can't draw, so a rounded box that doesn't cover its shadow sends none.
- **Rounding.** The remaining level was the translucent shadow's half alpha. A square box without
  a transform was blended in floats, which leaves 127.5 to round up, while Core Graphics rounds
  alpha 0.5 to 128 and fills in 8-bit steps. A translucent one now takes the 8-bit path that
  rounded and transformed boxes use, and the row matches exactly.

**Change.**

- The capture sends shadows around a square box that doesn't cover them as the parts outside it.
- The renderer composites translucent square boxes without a transform in 8-bit steps.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks the parts and that a rounded box sends none, and a module test checks
  translucent square boxes against Core Graphics exactly.

**Result.** Confirmed. Shadows around a translucent box match WebKit exactly, down from 235
levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H89: inset shadows without blur as parts

**Hypothesis.** An inset shadow without blur fills the padding box except a hole: the padding
box moved by the shadow's offset and shrunk by its spread. In a square padding box, that is at
most four rectangles, which the capture can send as filled boxes over the background.

**Measurement.** A row was added at the end of the list: a bordered square box with a
translucent inset shadow with a spread and an opaque one. As largest difference and pixels that
differ:

| row | before | after |
|---|---|---|
| two inset shadows without blur | 210, 2624 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Geometry.** CSS Backgrounds 3 clips an inset shadow to the padding box and cuts out the box
  moved by the offset and shrunk by the spread. The parts of the padding box outside the hole
  are the same rectangles as H88's, and a hole that shrinks to nothing leaves the whole padding
  box.
- **Order.** Inset shadows are painted over the background and under the border and the
  contents, the first listed on top. The parts lie within the padding box, so they don't meet
  the border, and they are sent after the background, last listed first.
- **Outer shadows.** An inset shadow used to stop the capture from sending an element's outer
  shadows. Outer ones are now sent regardless, which the capture test checks.
- **Rounded corners.** The hole and the padding box then have curved edges, so a rounded
  element's inset shadows are not sent.

**Change.**

- The capture sends inset shadows without blur in a square padding box as filled parts.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks the parts and that the outer shadow is still sent under the element.

**Result.** Confirmed. Inset shadows without blur match WebKit exactly, down from 210 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows and gradients.

### H90: backgrounds clipped to the padding or content box

**Hypothesis.** `background-clip` stops the background at the padding or content box, but a box
item paints its fill under its border. Sending the background as its own box at the clip box,
then the border on a transparent box, draws it with no new data in the display list.

**Measurement.** Two rows were added at the end of the list: a square box clipped to its padding
box under a translucent border, and a rounded one clipped to its content box. As largest
difference and pixels that differ:

| row | before | after |
|---|---|---|
| square, `padding-box` | 178, 4896 | 0, 0 |
| rounded, `content-box` | 255, 5356 | 19, 128 |

Every other row was unchanged.

**Formal check.**

- **Geometry.** The clip box is the border box inset by the borders, and by the padding for
  `content-box`. CSS Backgrounds 3 shrinks its corner radii by the same insets, so the capture
  sends rounded ones only where the four insets are equal, and square ones always.
- **Remaining edge.** The rounded row's differences lie on the outer antialiased edge of the
  translucent border, where no background lies under it now. H53 modeled a translucent rounded
  border with its background in one layer, and the border alone may be painted differently.

**Change.**

- The capture sends a clipped background as a box at its clip box, then the border on a
  transparent box.
- The yardstick gains the two rows, the rounded one with a baseline for its outer edge.
- A capture test checks both boxes' rectangles, radii and fills.

**Result.** Confirmed for square boxes, which match WebKit exactly. The rounded one is down from
255 to 19 levels.

**Concern for the next iteration.** A translucent rounded border with no background under it,
along its outer edge.

### H91: translucent rounded borders in a layer without a background

**Hypothesis.** H90's rounded row, a translucent border with its background clipped to the
content box, is lighter in WebKit along the border's outer edge. H53 paints a translucent
rounded border with its background in a layer composited through the box's path, but a border
with no background under it is filled on its own. Painting it in the layer too would match.

**Measurement.** With the layer used for every translucent rounded border, regardless of the
fill. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| rounded border, background clipped to the content box | 19, 128 | 0, 0 |
| rounded translucent border alone | 0, 0 | 32, 148 |

**Formal check.** The two rows send the same border item, a transparent box with a translucent
rounded border; the first also has a separate box for its clipped background. WebKit paints the
first in a layer and the second without one, so it decides by whether the element has a
background, which the border item doesn't say. Telling them apart needs a flag on the item, a
change of the display list.

**Change.** None.

**Result.** Refuted. The clipped row keeps its baseline.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows, gradients, and this
layer flag.

### H92: dashed borders as rectangles

**Hypothesis.** WebKit draws each side of a dashed border as a line with solid squares at its
ends and a dash pattern balanced between them. If that geometry follows a closed rule, the
capture can send a square dashed border as the background and opaque rectangles, with no new
data in the display list.

**Measurement.** Two rows were added at the end of the list: a 2px dashed border around a 64 by
34 border box and a 3px one around 96 by 30. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| 2px dashed | 255, 704 | 0, 0 |
| 3px dashed | 255, 1368 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Rule.** Read from WebKit's pixels along all eight sides: for a side of length L and width t,
  each end is a square min(2t, max(t, L/3)) long. Over the rest R, dashes and gaps are
  min(3t, max(t, R/3)) long. With n whole patterns and a remainder r, the phase starts at one
  pattern, less r/2 for odd n, or grown to balance the ends for even n. The 34px side gives 4px
  gaps at its ends and 6px between; the 30px one, 6px dashes where a 9px pattern from the full
  length would not fit. Both match only if the pattern is taken from R.
- **Overlap.** Each side paints the corner squares it shares with its neighbors, so the capture
  sends dashed borders only in an opaque color, where painting twice changes nothing.
- **Not covered.** Rounded dashed borders, dotted borders, and sides of different widths or
  colors keep the solid border.

**Change.**

- The capture sends square dashed borders of one width and opaque color as rectangles.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks a side with a whole number of patterns and one with a phase.

**Result.** Confirmed. Square dashed borders match WebKit exactly, down from 255 levels.

**Concern for the next iteration.** Dotted borders, whose dots are round, and rounded dashed
borders.

### H93: dotted borders as squares

**Hypothesis.** H92 left dotted borders, expected to have round dots. If WebKit draws them with
the same line rule, with squares, dots and gaps of the border's width, H92's rectangles cover
them with no new data in the display list.

**Measurement.** Two rows were added at the end of the list: a 2px dotted border around a 64 by
34 border box and a 4px one around 98 by 32. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| 2px dotted | 255, 736 | 0, 0 |
| 4px dotted | 255, 1856 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Shape.** WebKit's pixels show square dots with hard edges at both widths, not round ones.
- **Rule.** The end squares, dots and gaps are all t long, and the phase follows H92's balance: the
  64px side starts with a 1px gap, the 34px one with a whole gap, and the 98px 4px side with a
  3px gap. All four sides of both rows match.

**Change.**

- The capture sends square dotted borders of one width and opaque color with H92's rectangles.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks a side with a phase and one starting with a whole gap.

**Result.** Confirmed. Square dotted borders match WebKit exactly, down from 255 levels.

**Concern for the next iteration.** Rounded dashed and dotted borders, which WebKit draws along
the curve.

### H94: double, dashed and dotted outlines

**Hypothesis.** The capture sends only solid outlines. WebKit paints outlines with the border
painter, so the rules of H87, H92 and H93 applied to the outline box should draw the other styles
with no new data in the display list.

**Measurement.** Three rows were added at the end of the list. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| 2px dashed outline, offset by 2px | 255, 864 | 0, 0 |
| 3px dotted outline | 255, 1224 | 0, 0 |
| 6px double outline | 255, 3264 | 63, 32 |

Every other row was unchanged.

**Formal check.**

- **Geometry.** The outline box is the border box grown by the offset and the width, as in H78,
  and each style's rule applies to it as to a border box: dashes and dots from its side lengths,
  and the double outline's stripes in thirds.
- **Seams.** The double outline keeps the antialiased seams on its square corners' diagonals, as
  H87's double border does.
- **Order.** An element's outline is now a list of items, painted where H80 and H81 paint the
  outline.

**Change.**

- The capture sends double, dashed and dotted outlines with the rules for borders; dashed and
  dotted ones around square corners, in an opaque color.
- The yardstick gains the three rows, the double one with a baseline for its seams.
- A capture test checks a double and a dotted outline.

**Result.** Confirmed. Dashed and dotted outlines match WebKit exactly, and double ones apart
from their corners' seams.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows, gradients, and H91's layer
flag.

### H95: hard-stop gradients as rectangles

**Hypothesis.** A linear gradient along an axis whose colors change only where two stops meet is
a set of solid stripes. The capture can send its constant segments as filled boxes over the
padding box, with no new data in the display list.

**Measurement.** Two rows were added at the end of the list: a horizontal gradient with
percentage stops and a translucent last segment over a background color, and a vertical one with
pixel stops, one at 20.5px. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| horizontal, percentages, translucent segment | 255, 7320 | 1, 697 |
| vertical, pixel stops | 255, 7440 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Segments.** Before the first stop the first color holds, after the last the last, and between
  two stops the color is constant only where they share it. Where two stops meet, the change is
  hard. Any other pair makes a smooth gradient, which the capture still doesn't send. A position
  before the one ahead of it moves up to it, as CSS Images 3 specifies.
- **Edges.** Core Graphics samples a gradient at pixel centers, so a stop between pixels gives a
  hard edge at the nearest pixel boundary. The renderer rounds an untransformed square box's
  edges to whole pixels the same way, which the 20.5px stop confirms.
- **Dithering.** The translucent segment differs by a level at scattered pixels: Core Graphics
  dithers gradients, which plain fills don't reproduce. It stays as the row's baseline.
- **Scope.** The image must be the only one, with default size, position, repeat, origin and
  clip, over square corners, and borders must be opaque where the image would repeat under them.

**Change.**

- The capture sends hard-stop linear gradients along an axis as rectangles.
- The yardstick gains the two rows, the horizontal one with a baseline for dithering.
- A capture test checks a right-to-left gradient's segments inside a border, and that a smooth
  gradient isn't sent.

**Result.** Confirmed. Hard-stop gradients match WebKit exactly where opaque, and within a
dithered level where translucent, down from 255 levels.

**Concern for the next iteration.** The CSS that needs display list changes: overflow clips,
group opacity, per-side colors and per-corner radii, blurred shadows, smooth gradients, and H91's
layer flag.

### H96: overflow clips applied by the capture

**Hypothesis.** H75 found overflow clips missing from the display list. Where a clipped item
shares the clipping element's coordinates, which holds unless a transform lies between them, the
clip is a rectangle in the item's own coordinates. The capture can cut square boxes without a
border to it and drop items wholly outside it, with no new data in the display list.

**Measurement.** Two rows were added at the end of the list: an absolutely positioned child of a
clipping element whose containing block lies outside it, and a clip on one axis. As largest
difference and pixels that differ:

| row | before | after |
|---|---|---|
| plain clip | 235, 3440 | 0, 0 |
| clip under a rotation | 235, 3919 | 5, 185 |
| positioned child escaping a clip | — | 0, 0 |
| `overflow-x:clip` | — | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Coordinates.** Each clip is the clipping element's padding box, kept with the map it was
  made under. An item is cut only by clips made under its own map, the same array when no
  transform lies between them, so the cut is exact under any transform of the clipping element.
  The rotated row's remaining differences lie at the rotated box's edges, as on the unclipped
  rotated box (2, 188).
- **Escapes.** CSS clips an absolutely positioned element only by the clips of its containing
  block and the block's ancestors, and a fixed one by none. Each clip keeps its element's depth,
  so a positioned element keeps those no deeper than its containing block.
- **Axes.** A clip on one axis is unbounded on the other.
- **Not covered.** Boxes with borders or radii, images and text that a clip cuts are sent whole,
  rounded clips only drop items wholly outside their rectangles, and items under a transform of
  their own inside a clip are not cut. Partial frames move cut items with their maps, which stay
  exact while the clip and the item share them.

**Change.**

- The capture applies overflow clips to items in their own coordinates.
- The yardstick's plain clip row matches WebKit exactly and leaves the baselines, the rotated one
  keeps a baseline at its edges, and the two new rows match exactly.
- A capture test checks a cut box, a dropped box, a positioned escape and a one-axis clip.

**Result.** Confirmed. Overflow clips of square boxes match WebKit exactly, down from 235 levels.

**Concern for the next iteration.** Clips that cut text, images, bordered or rounded boxes, or
items under their own transforms, which need a clip in the display list.

### H97: text-overflow ellipsis cut by the capture

**Hypothesis.** H96 left text that a clip cuts sent whole. Under `text-overflow: ellipsis` WebKit
does not cut such text at the clip but ends it at a cluster boundary with an ellipsis, so the
capture can do the same to the text it sends, with no new data in the display list.

**Measurement.** A row was added at the end of the list: a 110-pixel element with
`overflow:hidden;text-overflow:ellipsis` holding a longer line. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| `text-overflow:ellipsis` | 255, 2444 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Cut point.** WebKit keeps the clusters that end at or before the content box's right edge
  less the ellipsis's width in the element's font, and draws the ellipsis right after them. The
  capture keeps the same clusters and measures the ellipsis with a canvas in the same font.
- **Typeset lines.** A line set whole by CoreText carries its clusters at the line's start, so
  their ends are measured as prefixes of the line in the canvas. Lines with letter or word
  spacing, which the canvas would measure differently, are sent whole.
- **Lines that fit.** Lines that end within the content box are sent unchanged, as are elements
  without the ellipsis or with visible overflow.
- **Not covered.** Only the element's own text nodes are cut; text in its inline descendants is
  sent whole, as are right-to-left lines and `text-overflow` strings.

**Change.**

- The capture cuts overflowing lines under `text-overflow: ellipsis` and appends the ellipsis.
- The yardstick gains the ellipsis row, which matches WebKit exactly.
- A capture test checks a cut line and the same line without the ellipsis.

**Result.** Confirmed. Ellipsized text matches WebKit exactly, down from 255 levels.

**Concern for the next iteration.** Text and images that a clip cuts without an ellipsis still
need a clip in the display list.

### H98: underlines as boxes

**Hypothesis.** H77 found underlines missing. A solid underline is a rectangle under each line, so
the capture can send it as a square box before the line's text, with no new data in the display
list, if it places the box as WebKit does.

**Measurement.** Two rows were added at the end of the list: a larger underline in its own color,
and an underlined span within plain text. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| `text-decoration:underline` | 255, 729 | 0, 0 |
| 30px underline in its own color | — | 0, 0 |
| underlined span | — | 204, 197 |

The span row's difference is one glyph of the text and is the same without the underline, so it
keeps a baseline. Every other row was unchanged.

**Formal check.**

- **Position.** WebKit (`InlineTextBoxStyle`, `TextDecorationPainter`) places an underline at the
  text box's top plus the font's ascent, unrounded, plus the offset, where `auto` is
  max(1, ⌈font size / 32⌉), and rounds that point to a device pixel. The first try took the
  canvas's ascent, which the canvas rounds to a whole pixel (17 against 17.40 for 18px system-ui),
  and drew the line a device pixel high. The ascent is now read at 1000 times the size.
- **Thickness.** `auto` is the font size / 16, rounded up to a device pixel, as the 1.125px line
  drawn 1.5px tall shows.
- **Propagation.** Decorations propagate from an element to the text of its inline descendants,
  up to the nearest block, and keep the decorating element's color and font size.
- **Skipped ink.** WebKit splits underlines where glyphs cross them. Lines holding characters that
  may reach below the baseline get no underline rather than a wrong one.
- **Not covered.** Overlines, line-through, other styles and positions, `from-font` and
  percentage values, propagation through blocks, and lines under a transform.

**Change.**

- The capture sends solid underlines as boxes before each line's text.
- The yardstick's underline row matches WebKit exactly and leaves the baselines, and gains two
  rows: one matches exactly and the span row keeps a baseline for its glyph.
- A capture test checks the boxes under a block's and a span's text, and none under a line that
  may descend.

**Result.** Confirmed. Underlines match WebKit exactly, down from 255 levels.

**Concern for the next iteration.** The glyph in the span row that differs from WebKit, and
underlines that skip ink.

### H99: span text started at its unsnapped position

**Hypothesis.** H98 left one glyph of an underlined span's text, the "k" of "marked" after
"Plain ", drawn a device pixel left of WebKit's, with or without the underline. The capture
starts a typeset line at its first cluster's rect, 51.0 here, while the span's box starts at
51.0248. CoreText's advances put the "k" at 163.95 device pixels from the former and 164.00 from
the latter, either side of a subpixel quantization step, so starting the line at the row's own
rect would move the glyph to WebKit's.

**Measurement.** With lines started at the row's rect when it lies within a pixel of the first
cluster's, the span row stayed at 204 levels and 197 pixels, and every other row was unchanged.

**Formal check.** The glyph did not move, so the 0.05 device pixel was not what placed it: the
rasterizer keeps a line's phase in 1/64 pixels and the "k" fell in the same step either way. The
change also broke the hosted capture test that rebuilds layout positions under transforms, which
expects the cluster's whole-pixel start (207.0 against 206.9961).

**Change.** None; the capture was restored.

**Result.** Refuted. The span's glyph is not placed by the line's start.

**Concern for the next iteration.** Whether WebKit shapes an inline box's text with the
paragraph around it, so that its advances differ from those of the span's text alone.

### H100: overlines and line-throughs as boxes

**Hypothesis.** H98 sent underlines as boxes. Overlines and line-throughs are rectangles too, at
positions WebKit derives from the same metrics, so the capture can send them the same way: an
overline before the text and a line-through after it.

**Measurement.** Three rows were added at the end of the list: an overline, a line-through in its
own color, and all three lines 3px thick on 24px text. As largest difference and pixels that
differ:

| row | first try | after |
|---|---|---|
| overline | 0, 0 | 0, 0 |
| line-through | 255, 614 | 0, 0 |
| all three, 3px | 255, 330 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Positions.** WebKit (`TextBoxPainter`) places an overline at the box top, moved down by the
  auto thickness less its own, and a line-through's top 2/3 of the font's unrounded ascent below
  the box top, plus half the auto thickness, less half its own.
- **Rounding.** The first try rounded every line's top to the nearest device pixel and drew the
  line-throughs a device pixel high. `TextDecorationPainter` rounds an underline's or overline's
  origin to a device pixel, and the graphics context then rounds every line's origin down the
  page (`computeLineBoundsAndAntialiasingModeForText`), which alone places a line-through.
  Rounding all three down the page instead moved the 24px underline a device pixel low, from
  24.08 to 24.5, so each line keeps its own rounding.
- **Thickness.** Both thicknesses are rounded up to a device pixel (`ceilToDevicePixel`).
- **Skipped ink.** Line-throughs never skip ink. Overlines do, so lines with characters outside
  printable ASCII, which may reach the ascent, get none.
- **Not covered.** Other styles, `from-font` and percentage thicknesses, propagation through
  blocks, and lines under a transform.

**Change.**

- The capture sends overlines and line-throughs as boxes, before and after each line's text.
- The yardstick gains the three rows, which match WebKit exactly.
- A capture test checks an overline at the box top before the text and a line-through across it
  after.

**Result.** Confirmed. Overlines and line-throughs match WebKit exactly.

**Concern for the next iteration.** Wavy, dotted, dashed and double decorations, and lines whose
ink an underline or overline skips.

### H101: double decorations as two boxes

**Hypothesis.** H100 sent solid decorations as boxes. A double decoration is two parallel lines,
so it can be sent as two boxes once the gap between them is known.

**Measurement.** Two rows were added at the end of the list: all three lines double on 18px text,
and double underline and line-through 3px thick on 24px text. As largest difference and pixels
that differ:

| row | before | after |
|---|---|---|
| double, 18px | 255, 3276 | 0, 0 |
| double, 3px on 24px | 255, 5160 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Gap.** In WebKit's pixels each double line's first line sits where the solid one does, and
  the second starts two thicknesses below it: 3 device pixels apart at a 1.5px thickness and 6
  at 3px, for underlines, overlines and line-throughs alike. The thickness is the one already
  rounded up to a device pixel, so both lines keep whole device pixels.
- **Not covered.** Dotted, dashed and wavy decorations, which WebKit draws with dash patterns and
  curves.

**Change.**

- The capture sends a double decoration as two boxes two thicknesses apart.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks the two boxes of a double underline.

**Result.** Confirmed. Double decorations match WebKit exactly.

**Concern for the next iteration.** Dotted, dashed and wavy decorations.

### H102: dotted and dashed decorations as rectangles

**Hypothesis.** H101 left dotted, dashed and wavy decorations unsent. If WebKit's dots and dashes
are hard-edged rectangles on device pixels, as its dotted and dashed borders are (H92, H93), the
capture can send them as boxes along the line.

**Measurement.** Two rows were added at the end of the list: dotted underline and line-through on
18px text, and dashed ones 3px thick on 24px text. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| dotted, 18px | 255, 540 | 0, 0 |
| dashed, 3px on 24px | 255, 1416 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Pattern.** In WebKit's pixels a dotted line is squares one thickness wide, one thickness
  apart, and a dashed one is dashes two thicknesses long, two apart. Both start at the line's
  start with no phase offset and are cut at its end, unlike borders, which balance the pattern
  between corners. Their edges are hard, as the thickness is already a whole number of device
  pixels.
- **Not covered.** Wavy decorations, which WebKit draws as curves.

**Change.**

- The capture sends dotted and dashed decorations as rectangles along each line.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks the lengths and spacing of dots and dashes and the cut last one.

**Result.** Confirmed. Dotted and dashed decorations match WebKit exactly.

**Concern for the next iteration.** Wavy decorations and lines whose ink an underline or overline
skips.

### H103: decorations under transforms

**Hypothesis.** H98 to H102 sent decorations only for axis-aligned text, rounded in the text's own
coordinates. WebKit's graphics context snaps a decoration's origin in device pixels, through the
transform, so mapping the origin through the element's map, snapping it there and mapping it back
would place decorations under transforms too.

**Measurement.** Three rows were added at the end of the list: an underline and a line-through
under a translation of (10.25px, 0.3px), a scale of (1.13, 0.87) and a rotation of 3°. As largest
difference and pixels that differ, before the change and after:

| row | before | after |
|---|---|---|
| translation | 205, 716 | 0, 0 |
| scale | 136, 818 | 136, 818 |
| rotation | 255, 2469 | 253, 2070 |

Every other row was unchanged.

**Formal check.**

- **Snapping.** An underline's or overline's origin is rounded in the element's coordinates
  first (`roundPointToDevicePixels`), and every line's origin is then mapped to device pixels,
  x rounded and y rounded down the page (up where the map flips y), and mapped back
  (`computeLineBoundsAndAntialiasingModeForText`).
- **Translation.** Snapping through the map alone left the translated row blurred: the renderer
  snaps a box's own coordinates before its map, as WebKit snaps backgrounds, which moved the
  underline from 18.7 to 18.5 and, with the map's 0.3, off the device grid. Under a translation
  alone the line is now sent where it lands, with no map, and keeps its own coordinates so that a
  partial frame moving its element puts it back under the element's map.
- **Scale and rotation.** Snapping through a scale measured worse than rounding in the element's
  coordinates (145 against 136 levels), so a scaled line keeps that rounding. A rotated line is
  sent under its map. Both keep baselines at their edges, which the renderer snaps in their own
  coordinates.
- **Not covered.** Skipped ink and wavy decorations, as before.

**Change.**

- The capture sends decorations of transformed text: snapped through a rotation, rounded in the
  element's coordinates under a scale, and untransformed where they land under a translation.
- The yardstick gains the three rows. The translated one matches WebKit exactly, and the scaled and
  rotated ones keep baselines.
- A capture test checks a translated underline sent untransformed on whole device pixels.

**Result.** Confirmed for translations, which match WebKit exactly. Partial for rotations, which
draw their lines but differ at the edges.

**Concern for the next iteration.** Boxes under a scale or rotation that WebKit snaps in device
pixels rather than in their own coordinates.

### H104: ellipses across inline children

**Hypothesis.** H97 cut only an element's own text under `text-overflow: ellipsis`. WebKit
truncates the block's whole line, across inline children: the box the cut falls in keeps its
clusters before the ellipsis, the ellipsis follows in the block's style, and later boxes are
hidden. Cutting each text node at the block's limit and dropping the text after the first cut
would do the same.

**Measurement.** Two rows were added at the end of the list: a line cut inside a bold element
with an italic one after it, and one cut inside a colored span. As largest difference and pixels
that differ:

| row | first try | after |
|---|---|---|
| cut in bold | 255, 142 | 0, 0 |
| cut in a colored span | 235, 105 | 0, 0 |

Every other row was unchanged, the H97 row included.

**Formal check.**

- **Cut.** Each text node is cut at the limit of the block its inline ancestors lie in. The first
  try cut both rows in the right place.
- **Ellipsis style.** WebKit draws the ellipsis in the block's font and color, regular and black
  here, not the bold or blue of the box it follows. The first try drew it as the cut line's last
  glyph, in that line's font and color; it is now an item of its own.
- **Ellipsis position.** A typeset line starts at its first cluster's rect, which WebKit snaps to
  a whole pixel (H99): the span's line started at 104.0 where its run starts at 104.43, which put
  the ellipsis half a pixel early. An inline box's first text is now measured from the box's
  start.
- **Later text.** Text in nodes that start after the first cut is dropped, as WebKit hides it.
- **Not covered.** Only a block's first line is cut, lines with letter or word spacing are sent
  whole, and decorations of dropped text are dropped with it while the cut line's keep their
  width.

**Change.**

- The capture cuts a block's line across its inline children, sends the ellipsis as its own item
  in the block's style, and drops the text after it.
- The yardstick gains the two rows, which match WebKit exactly.
- A capture test checks a line cut inside a bold child, the ellipsis's style and the dropped text
  after it, and the H97 test expects the ellipsis as its own item.

**Result.** Confirmed. Ellipses across inline children match WebKit exactly.

**Concern for the next iteration.** Ellipses on lines with letter or word spacing, and on later
lines under `line-clamp`.

### H105: ellipses on spaced lines

**Hypothesis.** H97 and H104 sent typeset lines with letter or word spacing whole under
`text-overflow: ellipsis`, because the canvas measures their prefixes without the spacing. CSS
adds letter spacing after every cluster and word spacing to every space, so adding those to the
canvas's prefix widths would place the cut.

**Measurement.** Three rows were added at the end of the list, the same line with 1.5px letter
spacing, 4px word spacing, and both. As largest difference and pixels that differ:

| row | after |
|---|---|
| letter spacing | 0, 0 |
| word spacing | 0, 0 |
| both | 255, 115 |

Every other row was unchanged.

**Formal check.**

- **Prefixes.** A prefix of i clusters measures the canvas's width plus i letter spacings and a
  word spacing per space. With either spacing alone the cut and the ellipsis land where WebKit's
  do.
- **Both.** With both, the cut falls where WebKit's does and the kept text matches, but WebKit
  draws the ellipsis 4px further right, as far as the word spacing. Neither adding the spacing
  to the kept text's last space nor the space's width accounts for that, so the row keeps a
  baseline.
- **Not covered.** Later lines under `line-clamp`.

**Change.**

- The capture cuts spaced lines, counting the spacing in each prefix.
- The yardstick gains the three rows: one spacing alone matches WebKit exactly, and both together
  keep a baseline.
- A capture test checks a letter-spaced line cut with an ellipsis.

**Result.** Confirmed for one spacing, which matches WebKit exactly. Partial for both, whose
ellipsis lands short of WebKit's.

**Concern for the next iteration.** Where WebKit places the ellipsis after text with both
spacings.

### H106: an ellipsis after a space that doesn't fit

**Hypothesis.** H105 left the row with both letter and word spacing with WebKit's ellipsis 4px
further right, as far as the word spacing. Either the extra is a rule for both spacings together,
growing with the spaces kept, or it belongs to the place the line is cut.

**Measurement.** A row was added at the end of the list with both spacings, 1px and 3px, cut
after two spaces in the middle of a word. It matched WebKit exactly before the change, so the
extra is not a rule for both spacings. In the H105 row the cut falls at a space: "Spaced out"
ends at 118.66, the space after it would end past the limit less the ellipsis's width, 124.13,
and WebKit's ellipsis starts at 122.66, the word spacing beyond "out". With word spacing alone the
space fits and is kept whole, which already matched.

| row | before | after |
|---|---|---|
| both spacings, cut at a space | 255, 115 | 0, 0 |
| both spacings, cut in a word | 0, 0 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Rule.** When the first cluster that doesn't fit is a space, the ellipsis moves by the space's
  word spacing, and the space itself is not drawn. Elsewhere the ellipsis follows the kept text,
  as before. With letter spacing alone the word spacing is zero, so that row is unchanged.
- **Not covered.** Why WebKit moves the ellipsis by the word spacing alone is not confirmed in its
  source; the rule is measured on one space with one font.

**Change.**

- The capture moves the ellipsis by a space's word spacing when the cut falls at that space.
- The yardstick's row with both spacings matches WebKit exactly and leaves the baselines, and the
  new row matches too.
- A capture test checks the ellipsis moved by the word spacing after a space that doesn't fit.

**Result.** Confirmed. Ellipses after spaced text match WebKit exactly.

**Concern for the next iteration.** Ellipses on later lines under `line-clamp`.

### H107: line clamps end with an ellipsis

**Hypothesis.** Under `-webkit-line-clamp` WebKit ends the last line the clamp keeps with an
ellipsis, cutting that line where the ellipsis would overflow it. Finding that line among the
block's line rects and cutting it with H97's rule, or appending the ellipsis where it fits, would
match.

**Measurement.** A row was added at the end of the list: a 150px block of 16px text clamped to two
lines. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| line clamp | 255, 387 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **The line.** The block's line rects, grouped by top, give its rows; when there are more rows
  than the clamp keeps, the last kept row is the one to end. Only the text that ends where that
  row does gets the ellipsis, so a row of several text nodes gets one.
- **The cut.** The line is cut at the clusters that end before the ellipsis, as under
  `text-overflow: ellipsis`, and the ellipsis is drawn in the block's font and color. A line with
  room keeps all its clusters and the ellipsis follows them.
- **Rows after.** WebKit drew the third row in this row too, so later rows are left as they are.
- **Not covered.** Clamps under a transform, and right-to-left text.

**Change.**

- The capture ends the last line a line clamp keeps with an ellipsis.
- The yardstick gains the row, which matches WebKit exactly.
- A capture test checks one ellipsis after the second line within the block.

**Result.** Confirmed. Line clamps match WebKit exactly.

**Concern for the next iteration.** Remaining capture-only differences are mostly at transformed
edges; the larger gaps need new data in the display list.

### H108: item clips on the wire

**Hypothesis.** H96 cut only square boxes to their overflow clips and sent text, images, bordered
boxes and items under their own transforms whole. The decoded item already has a clip in canvas
pixels that the fragment shaders apply, set until now only when frames are embedded. Sending each
clipped item's clip on the wire, for clips made under maps without rotation or skew, would cut
those items as WebKit does. The user allowed wire format changes for this study.

**Measurement.** Four rows were added at the end of the list: a line of text in a clipping
element, an image, a bordered box and a translated child in one. As largest difference and pixels
that differ:

| row | before | first try | after |
|---|---|---|---|
| text in its clipping element | 255, 2669 | 255, 2669 | 0, 0 |
| image | 215, 5760 | 0, 0 | 0, 0 |
| bordered box | 255, 4320 | 0, 0 | 0, 0 |
| translated child | 255, 5382 | 0, 0 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Wire.** Version 5 adds a flags byte after each item's opacity; bit 0 says a clip rectangle in
  canvas pixels follows. The decoder rejects other bits and clips of negative size, and an
  embedded frame's box is intersected with an item's own clip as before.
- **Clip.** Each clip made under a map without rotation or skew is mapped to canvas pixels,
  snapped to device pixels, and intersected with the others. An item not wholly inside the result
  carries it. The shaders keep fragments whose centers lie inside, a hard edge as WebKit's.
- **Own text.** The first try left the text whole: an element's own text lies inside its own
  overflow, while the capture applied only the clips around the element. Text now takes the
  element's own clips too, and its box and outline keep only those around it.
- **Partial frames.** A delta moves items without their clips, so a partial frame that would move
  a clipped item is captured whole instead.
- **Not covered.** Clips under a rotation or skew, and the rounded corners of a clip, which a
  rectangle in canvas pixels can't express.

**Change.**

- The wire format carries an optional clip per item, and the capture sets it for clipped items.
- The yardstick gains the four rows, which match WebKit exactly.
- Wire tests decode a clip and reject bad flags and sizes, and a capture test checks the clips of
  an element's own text and of a bordered child, and none on a box inside.

**Result.** Confirmed. Text, images, bordered boxes and transformed children under axis-aligned
overflow clips match WebKit exactly.

**Concern for the next iteration.** Rounded clips and clips under rotations, and group opacity,
which the wire format can now carry too.

### H109: group opacity as one layer

**Hypothesis.** WebKit paints a translucent element's items into one transparent layer and
composites that layer at the element's opacity. Each item was sent with the multiplied opacity
and composited in a layer of its own (H54). Text then blended over its own background at half
strength, and an inner box showed the box under it. Drawing the items of a group into a layer
attachment of the canvas pass, and compositing the attachment after the group's last item, would
match WebKit without leaving tile memory.

**Measurement.** These are the yardstick's two group rows, as largest difference and pixels that
differ:

| row | before | first try | after |
|---|---|---|---|
| badge: text over its background at opacity 0.6 | 56, 3497 | 0, 0 | 0, 0 |
| overlapping boxes at opacity 0.5 | 59, 3200 | 0, 0 | 0, 0 |
| image with rounded corners at opacity 0.5 | 0, 0 | 1, 59 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Wire.** Version 6 adds a group item kind, which carries the group's opacity and counts the
  items after it that belong to the group. Those items carry opacity relative to the group. The
  decoder rejects a group that runs past the list or past the group holding it. An embedded
  frame's opacity multiplies only the items outside groups.
- **Capture.** A layer becomes a group when it is translucent and paints two items or more. Its
  group item is placed before its first item. Each item's opacity is the product of the opacities
  from its element up to the group, and a group's opacity is relative to the group holding it.
- **Renderer.** Every item pipeline has a variant that reads and writes a transparent RGBA8 layer
  attachment instead of the canvas, chosen by a function constant. After an outermost group's
  last item, a full-screen draw composites the layer over the canvas in Core Graphics' 8-bit
  steps (H54) and clears it. A nested group's opacity is multiplied into its items. A changed
  group draws the frame in full, and a partial frame always draws group items, so the layer is
  composited wherever its items are drawn.
- **First try.** The image row was off by a level. An image paints a clear box as well as the
  image, so the lone image counted as a group of two. Inside the group the image skipped its own
  clipped layer. Clear boxes no longer count toward a group.
- **Fades.** A layer whose opacity is animated is a group at any opacity, and a stacking context
  as in WebKit. Its list keeps its shape while it fades, so deltas carry the group's opacity. An
  element that turns translucent outside a stacking context takes a full capture.
- **Cost.** Each outermost group adds one full-screen draw that reads and writes tile memory. The
  layer attachment is memoryless.
- **Not covered.** Nested groups, whose items composite one by one inside the outer layer, and
  child frames' items, which come after their parent's and outside its groups.

**Change.**

- The wire format carries group items, and the capture groups translucent layers.
- The renderer draws an outermost group into the layer attachment and composites it.
- Wire tests decode groups, reject crossing ones and check embedded opacity. A capture test
  checks the groups and relative opacities of a nested page. Renderer tests match a group against
  Core Graphics transparency layers exactly, fold nested groups, and match partial frames against
  full ones.
- The two group rows leave the baseline list.

**Result.** Confirmed. A translucent element's overlapping items match WebKit exactly.

**Concern for the next iteration.** Rounded clips and clips under rotations. Blurred shadows,
smooth gradients and per-corner radii remain the largest differences.

### H110: rounded overflow clips

**Hypothesis.** An overflow clip with rounded corners was sent as its rectangle (H108), so
content showed in the corners WebKit cuts away. WebKit clips to the padding box's rounded path
with Core Graphics. Sending the clip's corner radii, and covering the corners as Core Graphics
covers that path, would match WebKit.

**Measurement.** Four rows were added: a child, an image with a radius per corner, a child
inside a border and a line of text, each in a rounded clipping element. As largest difference
and pixels that differ:

| row | before | distance field | 16 × 16 samples | Core Graphics masks |
|---|---|---|---|---|
| child | 255, 298 | 14, 88 | 7, 92 | 1, 52 |
| image, radius per corner | 215, 381 | 14, 98 | 8, 106 | 0, 0 |
| child inside a border | 235, 172 | 9, 62 | 4, 62 | 1, 62 |
| text | 255, 119 | 13, 43 | 7, 52 | 1, 11 |

"Before" sends no radii. Every other row was unchanged.

**Formal check.**

- **Wire.** Version 7 adds flag bit 1, valid only with a clip: four radii in canvas pixels follow
  the clip. The decoder rejects negative radii. An embedded frame scales them by its transform.
- **Capture.** A clip's radii are the border radii less the borders beside them, scaled to
  canvas pixels and swapped under flipped maps. Where clips intersect, a corner keeps the radius
  of a rounded clip whose corner it is. An item inside the clip's box that reaches into a
  rounded corner's square carries the clip too.
- **Coverage.** A distance field ramped over a pixel covered more than WebKit on every arc
  pixel. Exact areas did too: Core Graphics' antialiasing is not an exact area (a pixel whose
  area inside is 0.995 comes out at 250). Core Graphics covers a clip as it fills the same path,
  so the clip now reads a mask filled by Core Graphics, packed in the corner mask atlas. A clip
  with a radius per corner is filled with WebKit's Bézier corners (control points at 0.447715
  of the radius from the ends). Every fragment shader reads the atlas at one texture index.
- **Remaining.** One level on some edge pixels. The clip's coverage is composited as a layer's
  opacity, while Core Graphics applies it as the coverage of a clipped fill. Matching that would
  separate clip from opacity in every fragment shader.
- **Not covered.** Clips under rotations and skews, and intersections of rounded clips beyond
  the corners they share.

**Change.**

- The wire format carries clip radii, and the capture sets them.
- The renderer fills a mask for each rounded clip with Core Graphics and the shaders read it.
  The 16 × 16 sampling stays for a clip whose mask doesn't fit.
- Wire tests decode radii and reject bad ones. A capture test checks the padding box radii and
  which boxes carry the clip. A renderer test matches both kinds of clip against Core Graphics
  within a level.
- The yardstick gains the four rows. Three are listed at one level.

**Result.** Confirmed. Rounded overflow clips match WebKit within a level, and exactly for the
image row.

**Concern for the next iteration.** Separating clip coverage from opacity would remove the last
level. Clips under rotation, blurred shadows and smooth gradients remain.

### H111: clip coverage as fill coverage

**Hypothesis.** The rounded clips of H110 were a level off on some edge pixels. The shaders
folded the clip's coverage into opacity, so it was composited as a transparency layer. Core
Graphics instead multiplies a clip's coverage into each fill's coverage. Applying the clip
there would remove the last level.

**Measurement.** These are the rounded clip rows, as largest difference and pixels that differ:

| row | before | rounded product | Core Graphics division |
|---|---|---|---|
| child | 1, 52 | 0, 0 | 0, 0 |
| child inside a border | 1, 62 | 0, 0 | 0, 0 |
| text | 1, 11 | 1, 8 | 0, 0 |

The image row stayed at 0, 0, and every other row was unchanged.

**Formal check.**

- **Split.** The shaders' coverage is the opacity and the clip's box. A separate function gives
  the rounded clip's coverage c, from 0 to 255, from its Core Graphics mask or its samples.
- **Fills.** A box composites its background, border ring and border sides with their coverage
  times c. A translucent border's layer is composited through its path's coverage times c, and an
  image through its mask's. A pixel on a clip's edge takes the 8-bit path even where a box or
  image would otherwise blend in the shader.
- **Text.** Each impression's glyph coverage is multiplied by c. A line's color layer and color
  glyphs, which blend in fixed function, are scaled by c.
- **Rounding.** Rounding the product a × c / 255 left text a level off on 8 pixels. Dividing by
  255 as Core Graphics divides each term of a composite, (n + n / 256 + 1) / 256 floored, matched.
  Where a is 255 both give c, so boxes didn't change between the two.
- **Not covered.** Clips under rotations and skews.

**Change.**

- The shaders apply a rounded clip as fill coverage.
- The three rounded clip rows leave the baseline list, and the renderer test of rounded clips
  now expects an exact match with Core Graphics.

**Result.** Confirmed. Rounded overflow clips match WebKit exactly.

**Concern for the next iteration.** Clips under rotation, blurred shadows, smooth gradients and
per-corner radii of boxes remain.

### H112: corners of different radii

**Hypothesis.** A box was sent with its top left radius only, so a box whose corners differ was
drawn with four equal ones. H110 already fills a clip with a radius per corner, using WebKit's
Bézier corners. Sending a box's four radii and filling its mask the same way would match WebKit.

**Measurement.** The yardstick's per-corner row, a borderless box with radii 0, 12, 4 and 8, as
largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| corners of different radii | 255, 245 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Wire.** Version 8 adds flag bit 2: four corner radii in CSS pixels follow the clip, when an
  item's own corners differ. The item's radius is then the largest, and the decoder rejects
  negative radii.
- **Capture.** A borderless box sends its four radii when they differ. A bordered one keeps its
  top left radius, since its ring has a single inner radius.
- **Mask.** Each radius is kept in layout units of 1/64 CSS pixel, as WebKit keeps it, and all
  four shrink by one factor where adjacent ones overlap a side, as CSS shrinks them. The mask is
  filled with WebKit's Bézier corners, now one helper shared with clips. Its middle row and
  column stretch along the straight edges as for one radius, since the mask is at least twice
  the largest radius wide.
- **Not covered.** Corners that differ under a transform, which keep the distance field of the
  largest radius; bordered boxes and images whose corners differ; elliptical radii.

**Change.**

- The wire format carries per-corner radii, the capture sends them for borderless boxes, and the
  corner masks fill them.
- A wire test decodes them and rejects negative ones. A capture test checks which boxes send
  them. A renderer test matches such a box against Core Graphics exactly.
- The per-corner row leaves the baseline list.

**Result.** Confirmed. A borderless box whose corners differ matches WebKit exactly.

**Concern for the next iteration.** Blurred shadows (118 levels) and smooth gradients (255
levels) are the largest differences left among the CSS rows.

### H113: smooth linear gradients

**Hypothesis.** Only linear gradients that change at hard stops were sent, as rectangles. Any
other was dropped, which left the largest difference among the CSS rows. WebKit fills a gradient
with Core Graphics, and Core Graphics dithers it by its position in the box alone. Sending the
gradient line and stops, and filling a texture of the box's target pixels the same way, would
match WebKit.

**Measurement.** The yardstick's gradient rows, as largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| css-gradient | 255, 7200 | 0, 0 |
| gradient-angle (30deg) | new | 0, 0 |
| gradient-stops (px and % stops) | new | 0, 0 |
| gradient-translucent | new | 0, 0 |
| gradient-translate (3.5px, 1.25px) | new | 0, 0 |
| gradient-border (3px border) | new | 3, 6497 |

Every other row was unchanged. Along the way:

- A Core Graphics gradient of translucent stops differed by 33 levels. It interpolates straight
  colors, where WebKit interpolates premultiplied. A shading whose function interpolates
  premultiplied and returns straight colors matched exactly. Returning premultiplied colors
  differed by 47 levels.
- The translated row differed by 1 level while the texture covered the box and was sampled at
  half a pixel. Covering the target pixels the box touches, with the box clipped at its place,
  matched exactly.
- Inside a border, WebKit's dither differs by up to 3 levels, but its gradient line is the
  same. None of these reproduced it offline:
  - a context of the padding box or the border box, clipped or not, or at any offset;
  - a shading in place of a gradient;
  - an intermediate BGRA, 16-bit, Display P3, extended or linear buffer.

  WebKit likely draws through a tiled pattern there.

**Formal check.**

- **Wire.** Version 9 adds item kind 4, a gradient. It carries a stops string ("color location"
  pairs joined by ";") and four floats for the line's start and end in the frame's untransformed
  CSS pixels. The decoder requires the string and finite floats.
- **Capture.** A linear gradient is sent as a gradient item under these conditions:
  - it has no hard stops;
  - it is at an angle (deg, turn, rad, grad) or toward a side;
  - its stops are `rgb()` or `rgba()`;
  - the size, position, repeat and boxes are the defaults;
  - its corners are square.

  The line passes through the padding box's center, as long as its corners need. Stops in
  pixels become fractions of the line, unplaced stops are spread between placed ones, and no
  stop precedes the one before it.
- **Renderer.** `WebWidgetGradients` fills and keeps textures, 32 at most. Locations beyond 0
  to 1 lengthen the line passed to Core Graphics. A texture under a translation and scale is
  drawn untransformed on the target pixels. Under rotation, it is the box at its scale and is
  drawn as an image.
- **Not covered.** Radial and conic gradients, repeating gradients, gradients with rounded
  corners, other background sizes or positions, and stops in `color()`.

**Change.**

- The wire format, the capture and the renderer carry and draw linear gradients.
- Wire tests decode a gradient and reject one without stops or with a short or infinite line.
- A capture test checks the line and stops for an angle, a turn, and stops in percent and
  pixels.
- A renderer test matches opaque and translucent gradients against Core Graphics exactly.
- css-gradient leaves the baseline list, and gradient-border enters it at (3, 6497).

**Result.** Confirmed. Linear gradients match WebKit exactly, except inside a border.

**Concern for the next iteration.** Blurred shadows (118 levels) are now the largest difference
among the CSS rows.

### H114: blurred box shadows

**Hypothesis.** Blurred box shadows weren't sent, which left the largest difference among the
CSS rows. Core Graphics' own shadow, at its best blur parameter, came within 4 levels of WebKit
but no closer. WebKit's source shows why: in an unaccelerated context, it draws a blurred rect
shadow with its `ShadowBlur`. Doing the same would match WebKit:
- the blur radius stays in CSS pixels, unscaled by the context;
- the blur is three box blurs per axis, of a diameter `floor(σ·¾√(2π)·0.88 + 0.5)` with σ half
  the radius, in 17.15 fixed point;
- a box large enough is drawn from a template of its corners at 1x, blurred, masked with the
  color and scaled by Core Graphics as eight pieces around a filled center.

**Measurement.** The yardstick's shadow rows, as largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| css-shadow (4px 4px 6px) | 118, 4490 | 2, 771 |
| shadow-small (a layer, no template) | new | 1, 80 |
| shadow-spread (negative offset, spread 2) | new | 3, 1601 |
| shadow-hole (translucent background) | new | 1, 208 |
| shadow-translate (3.5px, 1.25px) | new | 1, 200 |
| shadow-multiple (two shadows) | new | 3, 929 |

Every other row was unchanged. Along the way:

- An offline copy of the template pipeline came within 2 levels of css-shadow. The residual lies
  at the joins of the template's pixels. It held under every interpolation quality and under
  every rounding of the color mask. Drawing the whole template under a clip in place of cropped
  pieces made it worse.
- The translated row first differed by 30 levels along the box's bottom edge, which fell
  between pixels. There, WebKit's clip of the box keeps the full shadow, since it doesn't
  antialias. It cuts a layout unit inside the box under an opaque background, where the
  context's scale isn't 1. Clipping that way gave 1 level.
- Applying that inset over a translucent background put shadow under the box's edge pixels, 95
  levels off. WebKit applies it only over an opaque background, so the capture now sends the
  box's background color.

**Formal check.**

- **Wire.** Version 10 adds item kind 5, a shadow. It carries:
  - the shadow's color and the box's background color, as strings;
  - its blur, x and y offsets and spread, as floats, in the frame's untransformed CSS pixels.

  The item's box is the border box. The decoder requires both strings and a blur of at least 0.
- **Capture.** A square-cornered element whose outer shadows all have a blur sends each, the
  last listed first. Inset shadows are left to the existing path. A clip tests a shadow by its
  reach: the box grown by its spread, moved by its offset and grown by its blur edge.
- **Renderer.** `WebWidgetShadows` draws a texture of the target pixels a shadow covers and
  keeps 32. The shadow's rectangle is the box grown by the spread, snapped to target pixels and
  moved by the offset. The tiling condition, template size and slices follow `ShadowBlur`: an
  edge of the radius rounded up, at least 2, and a template of `1 + 4 × edge`. Below the
  condition, a layer of the shadow's bounds is blurred and masks the color, as
  `drawRectShadowWithoutTiling` does. The damage extent covers the shadow's reach.
- **Not covered.**
  - Rounded corners.
  - Shadows mixed with unblurred ones.
  - Shadows under rotation or skew, which the renderer skips.
  - Inset blurred shadows.
  - Text shadows with blur.

**Change.**

- The wire format, capture and renderer carry and draw blurred outer shadows.
- Wire tests decode a shadow and reject a missing color or a negative blur. A capture test checks
  the items sent for a square box's two shadows, and none for a rounded box.
- Renderer tests check the lobes and a blurred edge against values from WebKit's algorithm, and
  that a shadow stays out of its box and within its reach.
- css-shadow's baseline drops from (118, 4490) to (2, 771), and the five new rows enter it.

**Result.** Confirmed within 3 levels. The rest is Core Graphics' scaling of the template.

**Concern for the next iteration.** css-underline-span (204 levels) is now the largest
difference among the CSS rows. Rounded corners are the most common shadow case left unsent.

### H115: span text at its row, in a finer phase

**Hypothesis.** H99 started an underlined span's line at its row, 51.0248, in place of its
first cluster's floored rect, 51.0. The glyph didn't move, since the rasterizer kept a line's
phase in 1/64 pixels and both starts fell in the same step. The step itself may be the cause:
the "k" lies 163.95 device pixels from one start and 164.00 from the other, a twentieth of a
pixel apart. So a phase in 1/1024 pixels, with the line started at the row, would put the glyph
where WebKit does. The same step would explain the skewed and rotated text rows, whose glyph
origins aren't quantized to subpixel positions, as in WebKit.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| css-underline-span | 204, 197 | 0, 0 |
| xf-text-skew | 3, 870 | 0, 0 |
| xf-text-rotate | 4, 1410 | 2, 148 |
| xf-text-rotate-opacity | 3, 1259 | 2, 134 |
| xf-emoji-rotate | 37, 808 | 38, 174 |
| xf-decorations-rotate | 253, 2070 | 253, 1191 |

Every other row was unchanged, xf-text-scale included.

**Formal check.**

- **Capture.** A typeset line starts at its row when the row lies strictly within the pixel
  after its first cluster's rect, which is how the client rect floors a cluster. A row that
  lies before the cluster's rect, as with the 206.9961 against 207.0 that broke a capture test
  in H99, still starts at the cluster, so that test holds.
- **Rasterizer.** `phaseSteps` sets the phase to 1/1024 target pixels, both for translated lines
  and for lines rasterized under their transform.
- **Underlines.** A span's text now starts within a pixel after its underline's box, and both
  keep the same width.

**Change.**

- The capture starts a span's typeset line at its row. The rasterizer keeps phases in 1/1024
  target pixels.
- A capture test checks that the span's text starts within the pixel after its box, and the
  underline test allows that offset. The font matching test's phases are expressed in the finer
  steps.
- The baselines drop as in the table, and css-underline-span and xf-text-skew leave them.

**Result.** Confirmed. H99's concern was the wrong lead: the span's advances matched, and the
glyph was held back by the 1/64 phase along with the floored start.

**Concern for the next iteration.** xf-decorations-rotate (253 levels) and xf-decorations-scale
(136) are now the largest differences among the transformed rows. Rounded corners are the most
common shadow case left unsent.

### H116: line-throughs from the unrounded box top

**Hypothesis.** xf-decorations-rotate was the largest difference among the transformed rows, at
253 levels. Its line-through lay a whole device pixel below WebKit's along its length, with the
same coverage in each column, so a rounding step landed on the other side of an integer. WebKit
places a line-through from its text box's top without rounding it first, then rounds its origin
up in device pixels. The capture takes that top from a client rect, which rounds it to a
LayoutUnit: -0.09375 here. WebKit lays the box out in floats, half its leading above it:
(21 − (17.40234375 + 3.796875)) / 2 = −0.099609375. That's 0.006 CSS pixels higher, which takes
the origin from 18.010 to 17.999 device pixels, below the integer. Taking the top from the
rect's center less half the font's height would give WebKit's value.

**Measurement.** As largest difference and pixels that differ:

| row | before | ascent floored to a LayoutUnit | top from the center |
|---|---|---|---|
| xf-decorations-rotate | 253, 1191 | 36, 754 | 36, 754 |
| css-line-through | 0, 0 | 255, 614 | 0, 0 |
| css-decorations-double | 0, 0 | 255, 728 | 0, 0 |
| css-decorations-dotted | 0, 0 | 255, 180 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Position.** `TextBoxPainter` adds the line-through's center offset, two thirds of the
  primary font's float ascent, to the text box's location. The graphics context then rounds x
  to the nearest device pixel and y up (`computeLineBoundsAndAntialiasingModeForText`), as the
  capture already did.
- **Ruling out the matrix.** WebKit's bounding client rect of the rotated box matches the
  capture's matrix to float precision, so the matrix wasn't the cause. The text range's rect
  puts the box's top at −0.0996, which matches the float half-leading.
- **Ruling out the ascent.** CoreText's ascent of the system font is 17.40234375 at every size,
  and the canvas reading is within 0.0004 of it. Flooring the ascent to a LayoutUnit fixed the
  rotated row, but it put the axis-aligned lines exactly on a device pixel boundary, where the
  rounding up leaves them a pixel high.
- **The top.** The rect's center is exact, since its edges round symmetrically about it. So the
  box's unrounded top is the center less half of the font's float ascent and descent. Both are
  read from the canvas at 1000 times the size. Underlines and overlines are rounded in the
  element's coordinates first, which absorbs the difference, so they keep the rect's top.
- **Remainder.** The remaining 36 levels lie at the lines' ends and in the coverage of their
  rotated edges, which varies by a fraction of a pixel along the line. That is the renderer's
  edge antialiasing, as in the rotated image rows (H67).

**Change.**

- The capture places a line-through from the text box's unrounded top.
- A capture test checks that the rotated line-through's origin lands on device row 18. The test
  fails without the change.
- xf-decorations-rotate's baseline drops from (253, 1191) to (36, 754).

**Result.** Confirmed. The rotated line-through lands on WebKit's device rows, and the
axis-aligned lines are unchanged.

**Concern for the next iteration.** xf-decorations-scale (136 levels) is now the largest
difference among the transformed rows. Rounded corners are the most common shadow case left
unsent.

### H117: scaled decorations with their origin in the map

**Hypothesis.** xf-decorations-scale was the largest difference among the transformed rows, at
136 levels. Under its scale of (1.13, 0.87), WebKit starts both lines on whole device rows: the
underline at 40 and the line-through at 28. Each has a fractional bottom edge, since a 1.5px
line scales to 2.61 device pixels. Ours started at 39.47 and 28.16. H103 found that snapping
through the scale measured worse than rounding in the element's coordinates. The renderer snaps
an axis-aligned transformed box in its own coordinates before its map, which moves an origin
snapped through the map off the device grid again. If the line's origin goes into the map's
translation, its local box starts at 0, which the renderer's snapping leaves in place. The line
would then start where WebKit's graphics context snaps it.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| xf-decorations-scale | 136, 818 | 11, 12 |

Every other row was unchanged. The 12 pixels left are glyph edges of the scaled text, as in
xf-text-scale. The lines match exactly.

**Formal check.**

- **Snapping.** Under a scale, the capture now snaps every line's origin through the map, x to
  the nearest device pixel and y up the page, as under a rotation. That is
  `computeLineBoundsAndAntialiasingModeForText` with the context's full transform.
- **Map.** A scaled line is sent at (0, 0) with its element's scale and the snapped origin as
  the translation. A double line's second box and a dotted or dashed line's parts are offset by
  their scaled distance from the first.
- **Size.** The renderer still rounds the local box's far edges to device pixels before the
  scale: 3 for the 1.5px thickness, which scales to 2.61 as in WebKit. The width rounds within
  half a pixel of the line's.
- **Partial frames.** The line keeps its own coordinates in `local`, as a translated one does.
  A partial frame that moves its element sends it back under the element's map, where the
  renderer snaps it in its own coordinates again, within a device pixel, until the next full
  capture.

**Change.**

- The capture snaps scaled decorations through their map and sends each with its origin in the
  map's translation.
- A capture test checks that both lines of scaled text start at (0, 0) under the text's scale,
  with a translation on whole device pixels. The test fails without the change.
- xf-decorations-scale's baseline drops from (136, 818) to (11, 12).

**Result.** Confirmed. Scaled decorations match WebKit exactly.

**Concern for the next iteration.** Rounded corners are the most common shadow case left unsent.
xf-emoji-rotate (38 levels) and xf-decorations-rotate (36) remain among the transformed rows.

### H118: blurred shadows of rounded boxes

**Hypothesis.** H114 sent blurred shadows of square-cornered boxes only, so rounded boxes, the
most common case, drew none. WebKit's `ShadowBlur` handles rounded rects with the same
machinery:
- the shadowed rect's radii are the box's, each rounded one grown by the spread
  (`LayoutRoundedRect::Radii::expand`);
- each template slice is twice the blur edge plus the larger radius on its side, truncated to
  whole pixels;
- the template and the untiled layer are filled with the rounded path;
- the box's rounded shape is clipped out.

Carrying the box's radii with the shadow item and following those steps would draw them as
WebKit does.

**Measurement.** Five rows were added after the shadow rows: a rounded box (8px), one with a
spread (5px, spread 2), a small one drawn as a layer (4px), corners of different radii
(12px 0 4px 8px) and a translucent background (9px). As largest difference and pixels that
differ:

| row | hole antialiased | hole aliased | aliased only when inset |
|---|---|---|---|
| shadow-round | 29, 281 | 1, 184 | 1, 184 |
| shadow-round-spread | 53, 53 | 0, 0 | 0, 0 |
| shadow-round-small | 25, 111 | 1, 64 | 1, 64 |
| shadow-round-corners | 33, 267 | 2, 204 | 2, 204 |
| shadow-round-hole | 1, 160 | 97, 292 | 1, 160 |

Every other row was unchanged, the square shadow rows included.

**Formal check.**

- **Wire.** No format change. A shadow item carries the box's radii in the item's corner radii
  (flag bit 2), as a box with corners of different radii does (H112).
- **Capture.** Blurred shadows are sent for boxes whose corners are square or circular, each a
  single pixel length, and whose radii fit the box. Elliptical and percentage radii send none,
  as before.
- **Radii.** A rounded corner grows by the spread, clamped at 0, and a square one stays
  square. A negative spread larger than half a side cuts the axes differently, and such a
  shadow isn't drawn. Grown radii always fit the grown rect, because the box's radii fit the
  box.
- **Template.** Each slice is twice the edge plus the larger radius on its side, truncated, and
  the template is one pixel more than its slices. The template's shadow rect is filled with
  Core Graphics' rounded rect for equal radii and WebKit's Bézier corners otherwise. Then it is
  blurred and colored as before. The tiling condition, pieces and center follow
  `drawLayerPiecesAndFillCenter`, with the center truncated to whole pixels. The square rows
  were unchanged by that.
- **Hole.** Over the translucent background, the rounded hole matched only when clipped out
  with antialiasing. Over opaque ones, where WebKit insets the clip by a layout unit, it matched
  only when clipped out aliased, as the square hole is. The source doesn't say why the inset
  case differs; the rule is measured.
- **Not covered.** Elliptical and percentage radii, shadows mixed with unblurred ones, and
  shadows under rotation or skew.

**Change.**

- The capture sends blurred shadows of boxes with circular corners, with the box's radii.
- `WebWidgetShadows` grows the radii by the spread, sizes the template's slices by them, fills
  the template and layer with the rounded path, and clips out the rounded box.
- A renderer test checks the grown radii and the slices. The capture test checks a rounded box's
  shadow and its radii, and none for an elliptical one.
- The five rows enter the baselines.

**Result.** Confirmed within 2 levels. The remainder is the template scaling of H114.

**Concern for the next iteration.** xf-emoji-rotate (38 levels) and xf-decorations-rotate (36)
are the largest differences among the transformed rows. Elliptical radii and blurred shadows
mixed with hard ones remain unsent.

### H119: blurred shadows mixed with hard ones

**Hypothesis.** H79 sent outer shadows without blur only when none was blurred, and H114 sent
blurred ones only when all were. An element listing both kinds, as a ring of spread around a
soft shadow does, sent none. WebKit paints each shadow on its own, the last listed first. So
each kind can be sent as it already is, interleaved in that order, whenever every one of them
can be.

**Measurement.** Two rows were added after the rounded shadow rows: a square white box with a
hard green shadow and a blurred one, and a rounded blue box with a 3px yellow ring of spread and
a blurred shadow. As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| shadow-mixed | 255, 3752 | 1, 200 |
| shadow-round-mixed | 255, 5069 | 1, 184 |

Every other row was unchanged.

**Formal check.**

- **Order.** `paintBoxShadow` walks the shadows in their listed order, each drawn under those
  before it. The capture tags each shadow with its index and sends them from the last listed to
  the first, whatever their kind.
- **Conditions.** Each kind keeps its own conditions:
  - a hard shadow needs an opaque box or square corners, and a radius no smaller than its
    spread;
  - a blurred one needs circular corners that fit the box.

  If any outer shadow fails its kind's condition, the element sends none, as before. Inset
  shadows are counted apart and left to their own path.
- **Overlap.** A hard shadow under an opaque box is sent as a whole box that the box covers. A
  blurred one painted above it is clipped out of the box by the renderer. Neither shows inside
  the box, as in WebKit.

**Change.**

- The capture sends blurred and hard outer shadows together in their order.
- A capture test checks the items of three mixed shadows, the last listed first.
- The two rows enter the baselines.

**Result.** Confirmed within 1 level.

**Concern for the next iteration.** xf-emoji-rotate (38 levels) and xf-decorations-rotate (36)
are the largest differences among the transformed rows. Elliptical radii remain unsent.

### H120: mitered seams of double borders

**Hypothesis.** css-double (64 levels) and css-outline-double (63) were the largest differences
left. Their differing pixels lay on the corners' diagonals: WebKit showed the border blue at
0x3f36bf over the yellow background, where the renderer drew it solid. That color is two
source-over fills of the border at 128/255 each, leaving (127/255)² of the yellow. WebKit paints
a double border side by side, each side a polygon clipped at its corners' miters and
antialiased. On whole device pixels with equal widths, each miter is a 45° line through the
corner, which bisects every pixel whose center it crosses, and each of the two sides covers
that pixel by half. Marking the border as mitered and compositing the border twice at half
coverage on those pixels would leave the seams as WebKit does.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| css-double | 64, 36 | 0, 0 |
| css-outline-double | 63, 32 | 0, 0 |

Every other row was unchanged, css-double-round included.

**Formal check.**

- **Wire.** Version 11 adds bit 3 to an item's flags, mitered: a box's border painted as four
  sides meeting on their corners' diagonals. It decodes into `mitered`, which takes one of the
  item's reserved bytes, so the structure's layout and size are unchanged.
- **Capture.** The two stripes of a square double border or outline in an opaque color are
  marked. A rounded one is drawn from Core Graphics masks, which already match, and a
  translucent one is left as it was.
- **Renderer.** For a mitered box without a transform, a ring pixel in a corner square whose
  center is as far from the outer box's two edges there is on the diagonal. Both stripes'
  corners lie on the outer corner's diagonal, since their insets are equal on both axes. Those
  pixels take Core Graphics' 8-bit path, with the border composited twice at 128. Solid
  borders of one color stay as they were: WebKit paints them as one ring, and those rows
  already matched.
- **Not covered.** Mitered borders under a transform, unequal widths, whose miters aren't at 45°,
  and the double border's own boxes under a scale.

**Change.**

- The wire format, capture and box shader carry and draw mitered seams.
- A wire test decodes the flag. The capture tests check the flag on a square double border and
  outline and its absence on a rounded one. A renderer test checks the seam's color along two
  corners' diagonals.
- css-double and css-outline-double leave the baselines.

**Result.** Confirmed. Square double borders and outlines match WebKit exactly.

**Concern for the next iteration.** xf-emoji-rotate (38 levels) and xf-decorations-rotate (36)
are the largest differences left, then css-background-clip-content (19).

### H121: a layered border over a clipped background

**Hypothesis.** css-background-clip-content differs by 19 levels on 128 pixels, all on the
outer edge of its translucent border. WebKit paints a background clipped to the padding or
content box with the border in one pass, and a translucent border over it goes through a
transparency layer that covers the antialiased outer edge pixels twice. The renderer draws
that border on its own transparent box (H90), where a translucent ring is filled without a
layer. Marking such a border as layered and filling it as the renderer fills a translucent
border over a background would match.

**Measurement.** As largest difference and pixels that differ:

| row | before | every translucent border layered | only `layered` borders |
|---|---|---|---|
| css-background-clip-content | 19, 128 | 0, 0 | 0, 0 |
| round-border-translucent-alone | 0, 0 | 32, 148 | 0, 0 |

Layering every translucent border on a transparent box broke the border painted alone, which
WebKit fills without a layer. Every other row was unchanged with the flag.

**Formal check.**

- **Wire.** Version 12 adds bit 4 to an item's flags, layered: a border on a transparent box
  that WebKit paints over a background sent apart. It decodes into `layered`, which takes the
  item's last reserved byte, so the structure's layout and size are unchanged.
- **Capture.** Only the border box of a clipped background is marked, and only when the
  background isn't transparent, since without one WebKit has nothing to paint the border with.
- **Renderer.** A translucent border is filled in a layer when its box has a fill or is marked
  layered. Borders without the flag take the path they took before.
- **Not covered.** A clipped background under a translucent border with a transform, and a
  layered border of different widths per side.

**Change.**

- The wire format, capture and corner masks carry and draw layered borders.
- A wire test decodes the flag. A capture test checks it on a clipped background's border box
  and its absence on the background itself.
- css-background-clip-content leaves the baselines.

**Result.** Confirmed. A background clipped to its content box under a translucent border
matches WebKit exactly.

**Concern for the next iteration.** xf-emoji-rotate (38 levels) and xf-decorations-rotate (36)
remain the largest differences, then xf-text-scale (12).

### H122: rotated decorations keep their snapped origins

**Hypothesis.** xf-decorations-rotate differs by 36 levels on 754 pixels, at the lines' ends
and along their edges. Fitting each line's ends in both images, WebKit's line-through lies
about 0.14 device pixels further along the line than the renderer's and its underline about
0.13 pixels back. The capture snaps each line's origin through the element's map in device
pixels and sends its inverse as the box's own coordinates, but the renderer snaps a box's own
coordinates before its map, which moves the origin back by as much as the snap moved it. For
the underline the unsnapped origin is at device x 17.13, which the capture snaps to 17, and
the renderer drew it near 17.13 again; WebKit drew it at 17. Sending the snapped origin in
the map's translation, as under a scale (H117), would keep it.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| xf-decorations-rotate | 36, 754 | 8, 730 |

Every other row was unchanged. The rest differs by up to 8 levels across the lines' edges, in
both directions. The renderer's lines sit about 0.02 pixels above WebKit's at their left ends
and on them at their right ends, which would be a slope that differs by about 0.0001 radians.

**Formal check.**

- **Capture.** Under any map other than the identity or a translation, a line's box is sent at
  0, 0 in its own coordinates, with the element's map and a translation at the device-snapped
  origin. A dotted or dashed part at an offset along the line has that offset mapped into the
  translation. The renderer's snap of 0, 0 changes nothing.
- **Wire and renderer.** Unchanged.
- **Not covered.** Skewed lines, which no row draws, and the remaining edge differences.

**Change.**

- The capture sends the snapped origin of a line under a rotation in the map's translation.
- A capture test checks that rotated lines travel at 0, 0 with a translation on device pixels.
- xf-decorations-rotate's baseline drops to (8, 730).

**Result.** Confirmed. Rotated decorations start where WebKit starts them; their edges still
differ slightly.

**Concern for the next iteration.** xf-emoji-rotate (38 levels) is now the largest difference,
then xf-text-scale (12) and xf-decorations-scale (11), which share stray pixels on the scaled
glyphs' bottom edges.

### H123: gradients under a border tiled from a strip

**Hypothesis.** gradient-border differs by up to 3 levels on 6497 pixels, nearly all of its
padding box. With the default boxes, WebKit paints the background over the border box with the
padding box as the tile, so the tile doesn't cover what it paints and the gradient goes through
a pattern. For a line along an axis WebKit shrinks that tile to one CSS pixel deep, so it fills
and dithers only a strip and repeats it. In WebKit's image every row of the padding box equals
the row two device pixels below it; in the renderer's, none does. Marking such a gradient as
tiled and filling its texture from a strip one CSS pixel deep would match.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| gradient-border | 3, 6497 | 2, 6440 |

Every other row was unchanged. The renderer's rows now repeat every two device pixels, as
WebKit's do, but the strip's colors still differ by up to 2 levels. Their mean differs by less
than 0.15 levels per channel, so the gradient is the same and only its dither differs. Offline,
a Core Graphics gradient filled into a strip of 128 × 2 pixels gave the same pixels whatever the
following:

- the context's pixel format: RGBA, BGRA, without alpha, 16-bit, half and full float;
- its flip, its scale, a clip, and the line's offset and direction;
- the strip's place in a larger buffer.

Each matched 26 to 37 of WebKit's 256 pixels. Round trips through Display P3, Adobe RGB,
BT.709 or linear spaces matched fewer, and WebKit's strip is no smoother than Core Graphics',
so it isn't resampled.

**Formal check.**

- **Wire.** Version 13 adds bit 5 to an item's flags, tiled: a gradient that WebKit paints
  through a pattern of its box as the tile. It decodes into `tiled`, a new byte followed by
  three reserved ones in the item, mirrored in the Metal structure.
- **Capture.** A smooth gradient is marked when any side of its box has a border. Its size,
  position, repeat and boxes are already the defaults, so the tile is the padding box and the
  painted area the border box.
- **Renderer.** Under a translation and scale, a tiled gradient whose line is horizontal or
  vertical and whose box lies on whole target pixels fills a strip of the box's width or height
  and one CSS pixel deep, with the line moved to the strip's origin. The texture repeats it from
  the box's top or left edge. Other gradients are filled as before.
- **Not covered.** Tiled gradients under a rotation or skew, at an angle, or on a box off whole
  pixels; and the strip's dither.

**Change.**

- The wire format, capture and gradient textures carry and draw tiled gradients.
- A wire test decodes the flag. The capture test checks it on the bordered gradient and its
  absence on the other. A renderer test checks that a tiled gradient's rows repeat every two
  pixels.
- gradient-border's baseline drops to (2, 6440).

**Result.** Partly confirmed. WebKit tiles the strip as the hypothesis says, but its strip's
dither, which Core Graphics doesn't reproduce in any buffer tried, still differs.

**Concern for the next iteration.** xf-emoji-rotate (38 levels), xf-text-scale (12) and
xf-decorations-scale (11) remain the largest differences, and earlier iterations found no cause
in the renderer for them (H74, H75).

### H124: radial gradients

**Hypothesis.** The capture sends no radial gradient (H113), so a box with one loses its
background. WebKit sizes a radial gradient's ending shape from its extent keyword or lengths
and its center. It fills the gradient with `CGContextDrawRadialGradient`, as a circle of the
horizontal radius from the center, with the context scaled about the center by the ratio of
the vertical radius to the horizontal one. Sending the center and both radii, and filling the
texture the same way, would match WebKit as linear gradients do.

**Measurement.** Five rows were added, as largest difference and pixels that differ:

| row | after |
|---|---|
| gradient-radial (an ellipse, farthest-corner) | 0, 0 |
| gradient-radial-circle (at pixels, a stop in percent) | 0, 0 |
| gradient-radial-side (closest-side at percentages, translucent) | 0, 0 |
| gradient-radial-size (explicit radii, a stop in pixels) | 0, 0 |
| gradient-radial-border (farthest-side at `calc()`, in a border) | 3, 5863 |

Before, the capture sent none of them, so each box showed the row's background. In the
bordered row, that leaves every pixel of the padding box different, up to 255 levels on 7168
pixels against WebKit's image. Every other row was unchanged.

**Formal check.**

- **Wire.** Version 14 adds bit 6 to an item's flags, radial: the gradient's four floats are
  its center and horizontal and vertical radii in the frame's untransformed CSS pixels, and
  its locations run along the horizontal radius. It decodes into `radial`, which takes one of
  the item's reserved bytes.
- **Capture.** A radial gradient under the conditions of a linear one is sent when its shape
  and size can be read: `circle` or `ellipse`, an extent keyword or lengths, and a center of
  pixels, percentages or `calc(100% - pixels)`, the box's center by default. Its sizes follow
  WebKit:
  - A circle's side keywords take the nearest or farthest side, and its corner keywords that
    corner's distance.
  - An ellipse's side keywords take the nearest or farthest horizontal and vertical distances.
    Its corner keywords keep that ratio, with a horizontal radius of hypot(dx, dy × dx / dy).

  Stops in pixels are fractions of the horizontal radius. A last stop beyond it lengthens both
  radii, and a first stop before the center isn't sent. A bordered radial gradient isn't marked
  tiled, since WebKit shrinks only a linear gradient's tile along an axis.
- **Renderer.** A radial item's texture is filled with a Core Graphics radial gradient, or a
  radial shading for translucent stops, in the context scaled about the center, as WebKit
  fills it. Its center moves and its radii scale into texture pixels as a linear line does.
- **Not covered.**
  - Radial gradients under a rotation or skew, which no row draws.
  - Positions with keywords other than those computed into percentages.
  - Repeating and conic gradients.
  - The bordered row's dither, which WebKit's pattern changes as for linear gradients (H123).

**Change.**

- The wire format, capture and gradient textures carry and draw radial gradients.
- A wire test decodes the flag. A capture test checks the center and radii for the default
  ellipse, a circle at pixels, closest sides from percentages and `calc()`, explicit radii
  lengthened to a stop, and a box with a border. A renderer test matches an elliptical radial
  gradient with Core Graphics exactly.
- The yardstick gains five rows, with gradient-radial-border at (3, 5863).

**Result.** Confirmed. Radial gradients match WebKit exactly, except inside a border.

**Concern for the next iteration.** Conic and repeating gradients are still dropped, and the
dither of gradients that WebKit draws through a pattern still differs.

### H125: conic gradients in the target's device pixels

**Hypothesis.** The capture sends no conic gradient, so a box with one loses its background.
WebKit fills a conic gradient with `CGContextDrawConicGradient`, after turning the context a
quarter turn back about the center, with its stops' locations as fractions of a turn. Sending
the center and starting angle, and filling the texture the same way, would match WebKit as
radial gradients do (H124).

**Measurement.** Three rows were added, as largest difference and pixels that differ:

| row | drawn at the texture's origin | quarter target pixel center | eighth CSS pixel center | in the target's device pixels |
|---|---|---|---|---|
| gradient-conic | 1, 8737 | 1, 8737 | 1, 8737 | 0, 0 |
| gradient-conic-from (from 45deg at 30% 40%) | 45, 4080 | 11, 3496 | 11, 3496 | 1, 1 |
| gradient-conic-scale (under scale(1.2, 0.8)) | 1, 3322 | 3, 3567 | 1, 3322 | 1, 1 |

Every other row was unchanged. Along the way:

- At the texture's origin, the renderer's pixels were a level off WebKit's across the box, and
  the antialiased seam where the last stop meets the first lay a fraction of a pixel apart. A
  center rounded to a quarter target pixel, then to an eighth of a CSS pixel, moved the seam
  closer but explained neither.
- Offline, the same conic drawn into contexts of other sizes changed its pixels. It kept them
  while the box kept its distance from the context's left and bottom edges. The seam's largest
  difference grew steadily with that distance, by about 10 levels every 5 pixels across and
  every 10 down, with no period. Core Graphics' angles therefore depend on where the pixels lie among the context's
  device pixels, counted from its bottom left, its device origin.
- Drawn in a context whose device pixels are the target's, the rows matched WebKit's within a
  level on one pixel, without any rounding of the center. WebKit draws the gradient in its
  layer, whose device pixels here are the target's.
- A Core Graphics conic gradient leaves an alpha of 254, which both WebKit's pixels and the
  renderer's show over white.

**Formal check.**

- **Wire.** Version 15 adds bit 7 to an item's flags, conic: the gradient's floats are its
  center, its starting angle in radians and 0, and its locations are fractions of a turn. It
  decodes into `conic`, which takes one of the item's reserved bytes. An item both radial and
  conic is rejected.
- **Capture.** A conic gradient under the conditions of a linear one is sent when every stop is
  opaque `rgb()`, in degrees or percent from 0 to 1 turn. It may start `from` an angle in
  degrees, and its center is read as a radial one's. WebKit interpolates translucent stops
  premultiplied through `kCGGradientInterpolatesPremultiplied`, an option that Core Graphics
  exports but doesn't publish. Conic gradients have no shading to stand in for it, so those
  aren't sent.
- **Renderer.** Under a translation and scale, a conic texture is drawn in a context from the
  target's left edge to its bottom, so its device pixels are the target's, and cut out at the
  texture. The context is turned a quarter turn back about the center and scaled to the box's
  aspect. The renderer passes the target's height to the gradients for it. Under other
  transforms the conic is drawn at the texture's origin.
- **Not covered.**
  - Translucent stops, and conic gradients under a rotation or skew.
  - A target that WebKit draws in tiles or layers whose device pixels aren't the canvas's.

**Change.**

- The wire format, capture and gradient textures carry and draw conic gradients.
- A wire test decodes the flag and rejects it with the radial one. A capture test checks the
  center, starting angle and stops, and that translucent stops send none. A renderer test
  matches a conic gradient with Core Graphics drawn in the target's pixels exactly.
- The yardstick gains three rows. gradient-conic matches exactly, and the other two are at
  (1, 1).

**Result.** Confirmed. Conic gradients of opaque stops match WebKit, once drawn where they lie
among the target's device pixels.

**Concern for the next iteration.** The dither of gradients that WebKit draws through a pattern
(H123, H124) might likewise depend on where the pattern's tile lies among device pixels.

### H126: the pattern's dither from the tile's place

**Hypothesis.** Inside a border, WebKit draws a gradient through a pattern of its padding box,
and its pixels differ from Core Graphics' by up to 2 levels for gradient-border (H123) and 3
for gradient-radial-border (H124). Core Graphics' conic gradients depend on where they lie
among a context's device pixels (H125). If the tile's gradient did likewise, filling it at
some place in a larger context would give WebKit's pixels.

**Measurement.** In the padding boxes of the two rows, WebKit's pixels against the renderer's:

| row | mean difference per channel | channel values off by 1 or less | by 2 or 3 |
|---|---|---|---|
| gradient-border | −0.13 to −0.06 | 20328 | 1176 |
| gradient-radial-border | −0.007 to 0.008 | 20288 | 1216 |

Both are noise about the same gradient, and neither is smoother than the other. For the radial
row, an offline Core Graphics fill of the tile reproduced the renderer's pixels exactly. Of
WebKit's 7168 pixels it matched at most 1305, wherever the tile lay in contexts of
128 × 56, 140 × 68, 256 × 64 or 1280 × 112 pixels, at offsets of 0, 6 or 22 pixels, and drawn
in device or CSS pixels. The renderer's pixels resampled at offsets of a quarter pixel to
three quarters, in either direction, matched WebKit's worse than unshifted ones, at most 18%.

**Formal check.** Linear gradients' dither didn't depend on the context or place either
(H123), and both rows' unbordered counterparts match WebKit exactly where they lie. What
differs is the buffer WebKit fills the tile in. A bitmap context doesn't reproduce it, wherever
the tile lies, so it is filled by some other rasterizer, such as an accelerated one that
Core Graphics doesn't make public.

**Change.** None.

**Result.** Refuted. The dither inside a border doesn't come from the tile's place.

**Concern for the next iteration.** The rows left are at most 5 levels apart, except
xf-emoji-rotate (38), xf-text-scale (12) and xf-decorations-scale (11). Of the gradients the
capture drops, there remain repeating gradients and conic gradients of translucent stops.

### H127: repeating gradients as their stops repeated

**Hypothesis.** The capture drops repeating linear gradients. WebKit's `Gradient::paint` has a
repeat spread for Core Graphics that draws each period of the line on its own, without
extending, in a context turned to the line. Sending one period and a byte that marks it
repeating, and drawing it that way, would match WebKit.

**Measurement.** Three new rows of 70 × 34 CSS pixels: 45deg from rgb(255,220,0) to
rgb(0,0,255) at 10px; 90deg through three colors at 10%, 20% and 30%; and −30deg from
rgba(0,0,255,0.6) to rgba(255,0,0,0.2) at 7px on white. The largest difference and the
number of values that differ:

| row | periods drawn on their own | stops repeated in the capture |
|---|---|---|
| gradient-repeating | 251, 9307 | 0, 0 |
| gradient-repeating-axis | 14, 9138 | 0, 0 |
| gradient-repeating-translucent | 150, 8972 | 1, 1 |

Drawn by periods, WebKit's seams took the period's end color where the renderer's took its
start, and WebKit's ramp moved in steps of about two device pixels where the renderer's moved
every pixel.

**Formal check.** WebKit doesn't reach the repeat spread for CSS. Its `StyleGradient` repeats a
repeating gradient's stops, in floats, over the whole line before painting: copies of the
stops before the first one back past 0, and after the last on past 1, the last stop's color
again where the first begins and the first's where the last ends. The line is then lengthened
to the outer stops, and one ordinary gradient is painted with many stops. The seam falls
between two stops at one location, and the steps come from Core Graphics' sampling of a
gradient of many stops. Neither needs anything of the renderer: a linear gradient whose stops
lie outside 0 to 1 is already lengthened to them (H113).

**Change.** The capture accepts `repeating-linear-gradient(` and sends it as a linear gradient
whose stops are repeated as WebKit repeats them, with `Math.fround` where WebKit computes in
floats. A period of no length, a solid color in WebKit, and one that would need more than 1024
repeated stops send nothing. The wire format, the renderer and the version are unchanged; the
byte and the drawing by periods of the first attempt were dropped.

**Result.** Confirmed for the second hypothesis, refuted for the first. The two opaque rows
match exactly and the translucent one differs by a level in one value. gradient-conic-scale,
untouched by this change, also matched exactly in three runs, and its baseline was tightened.

**Concern for the next iteration.** Repeating radial and conic gradients are still dropped;
WebKit repeats a radial one's stops out to the box's farthest corner. Conic gradients of
translucent stops are dropped too. The other rows are as H126 left them.

### H128: repeating radial gradients cut at the center

**Hypothesis.** WebKit's `StyleGradient` repeats a repeating radial gradient's stops as it
repeats a linear one's (H127), with two differences. The stops go on past the distance to the
box's farthest corner over the horizontal radius, not past 1. Then the stops before 0 are moved
to 0 in the color between the last of them and the first stop after, and both radii are
multiplied by the last stop's location. Doing the same in the capture, and sending the result
as an ordinary radial gradient (H124), would match WebKit.

**Formal check.** The distance is Euclidean from the center, whatever the ellipse's ratio, so
an ellipse is padded with its last color beyond the corner only where WebKit pads it too. The
color at 0 is interpolated in floats; when the first stop at or after 0 lies exactly at 0,
WebKit keeps the earlier stops' colors and only moves them. The renderer's color parser accepts
`color(srgb r g b)` with fractional channels, so the interpolated color travels exactly. The
radial path already lengthens the radii to a last stop past 1 and rejects a stop below 0, and
the expanded stops satisfy both.

**Change.** The capture accepts `repeating-radial-gradient(`. Its stops are repeated as in
H127 out to the farthest corner, with `Math.fround` where WebKit computes in floats, and the
stops before the center are cut to it. A cut that needs a color between translucent stops sends
nothing. Repeating conic gradients are still dropped. The wire format and the renderer are
unchanged.

**Measurement.** Three new rows of 70 × 34 CSS pixels: a circle at 30% 40% from
rgb(255,220,0) to rgb(0,0,255) at 8px; the default ellipse through three colors at 10%, 20% and
30%, whose first stop lies past the center; and a 12px circle at 20px 10px from 4px to 10px. The
capture dropped all three before this change, leaving their boxes blank; no measurement of that
was taken.

| row | largest difference, values that differ |
|---|---|
| gradient-repeating-radial | 0, 0 |
| gradient-repeating-ellipse | 0, 0 |
| gradient-repeating-radial-cut | 0, 0 |

**Result.** Confirmed. All three rows match WebKit exactly.

**Concern for the next iteration.** The capture still drops repeating conic gradients and
conic gradients of translucent stops. The other rows are as H126 left them.

### H129: conic stops cut to a turn

**Hypothesis.** WebKit's `StyleGradient` repeats a repeating conic gradient's stops over one
turn, as it repeats a linear one's (H127). It then moves stops before 0 to 0 and stops after 1
to 1, each in the color between the stops on either side of that end, interpolated in floats.
Unlike a radial gradient's cut (H128), the conic one interpolates even when the stop at the
end lies exactly on it, and the same cut applies to a conic gradient that isn't repeating but
whose stops reach outside a turn. Doing the same in the capture would match WebKit.

**Formal check.** The cut leaves every stop within 0 to 1, which the conic path requires
(H125). The interpolated colors travel as `color(srgb r g b)`, which the renderer parses
exactly (H128). A color interpolated at the end where a stop lies on it is that stop's color,
so the cut changes the stops' colors only where WebKit's does. The capture's former refusal of
stops outside a turn is no longer needed.

**Change.** The capture accepts `repeating-conic-gradient(` and repeats its stops over the turn.
For it and any conic gradient whose stops reach past 0 or 1, the stops are cut to the turn's
ends as WebKit cuts them. The cut of H128 and this one share one function, with the radial
rule of keeping colors when the stop lies on 0. Translucent conic stops are still dropped.

**Measurement.** Three new rows of 70 × 34 CSS pixels: a repeating conic from 10deg at 40% 60%,
from rgb(255,220,0) at 10deg to rgb(0,0,255) at 50deg; a repeating one through three colors at
5%, 12% and 17%; and a conic one whose stops lie at −40deg, 200deg and 420deg. The capture
dropped all three before this change; no measurement of that was taken.

| row | largest difference, values that differ |
|---|---|
| gradient-repeating-conic | 1, 2 |
| gradient-repeating-conic-three | 0, 0 |
| gradient-conic-outside | 0, 0 |

The two values of gradient-repeating-conic are single pixels well away from the center, each a
level apart. The repeating radial rows of H128 stayed exact.

**Result.** Confirmed. Two rows match WebKit exactly and the third differs by a level in two
values.

**Concern for the next iteration.** Of the gradients the capture drops, conic gradients of
translucent stops remain, which WebKit interpolates through a private option. The other rows
are as H126 left them.

### H130: translucent conic stops from two opaque passes

**Hypothesis.** WebKit interpolates a conic gradient's translucent stops premultiplied, through
an option Core Graphics doesn't publish (H125), and the capture dropped them. Interpolating
premultiplied colors is interpolating each premultiplied channel and the alpha linearly. Two
conic gradients of opaque stops interpolate any channels linearly: one of the stops'
premultiplied colors, and one whose gray is their alpha. Drawn in the same frame as an opaque
conic (H125), their pixels together would be WebKit's premultiplied pixels, without the private
option.

**Formal check.** Both passes are drawn by the same `CGContextDrawConicGradient` call at the
same place, so each pixel's angle, and the location it samples, is the same in both. An opaque
conic comes out at an alpha of 254, and its channels are premultiplied by it (H125). The color
channels and the alpha are scaled alike, and if WebKit's option also scales by 254, the two
passes' channels are WebKit's as they are. The colors are clamped to the alpha so the pixels
stay premultiplied.

**Change.** The capture sends conic gradients' `rgba()` stops; cuts at a turn's ends (H129)
still need opaque stops. The renderer draws translucent conic stops, in the target-aligned
frame, as the two passes and takes the colors from the first pass and the alpha from the
second's gray.

**Measurement.** Two new rows of 70 × 34 CSS pixels: from 30deg at 40% 45%, rgba(0,0,255,0.7),
rgba(255,0,0,0.1) at 40%, rgb(0,160,0) at 70% and rgba(0,0,255,0.7) again, on white; and from
rgba(255,220,0,0) through rgb(220,20,60) at 50% to rgba(0,0,255,0.4). The capture dropped both
before; no measurement of that was taken. Unpremultiplying each pass by its own alpha before
combining them, so that an opaque pass's 254 becomes 255, was tried as well.

| row | channels as drawn | each pass unpremultiplied |
|---|---|---|
| gradient-conic-translucent | 1, 5329 | 2, 7520 |
| gradient-conic-transparent | 0, 0 | 1, 6797 |

Of gradient-conic-translucent's differing values as drawn, about four in five are a level
lighter than WebKit's, the rest a level darker. They lie all around the turn, densest between
0.7 and 0.1 alpha.

**Result.** Partly confirmed. The transparent row matches WebKit exactly, so WebKit's option
keeps the 254 scaling and interpolates as the two passes do. The translucent row is within a
level but lighter in much of it, which the passes' separate 8-bit rounding of colors and
alpha may cause, and which wasn't settled.

**Concern for the next iteration.** Translucent conic stops under rotation or skew, drawn at
the box's origin, aren't drawn. The rows left are at most 5 levels apart, except
xf-emoji-rotate (38), xf-text-scale (12) and xf-decorations-scale (11).

### H131: translucent conic stops under rotation

**Hypothesis.** Under rotation or skew, a conic gradient is drawn at its box's origin and the
texture is transformed (H125), and that path didn't draw translucent stops (H130). The two
opaque passes of H130 don't depend on where the gradient is drawn, only on both passes being
drawn alike. Applying them to the texture of either path would draw translucent stops under
rotation as well as opaque ones are drawn there.

**Formal check.** The two passes call the same drawing with stops that differ only in their
colors, so their pixels sample the same locations. Moving the combination from the
target-aligned drawing up to where a gradient's pixels are made covers both paths with one
function.

**Change.** The renderer makes any conic gradient of translucent stops from two passes of its
own pixels, whichever path draws them. The target-aligned path now draws opaque stops only, as
the other did.

**Measurement.** Two new rows: a 60 × 24 CSS pixel box under rotate(12deg) with the four stops
of gradient-conic-translucent at 40% 45%, and the same box with those stops made opaque.
Neither was measured before; the translucent one was dropped by the renderer.

| row | largest difference, values that differ |
|---|---|
| gradient-conic-rotate | 69, 5936 |
| gradient-conic-translucent-rotate | 64, 5772 |

Of gradient-conic-rotate's 5936 differing pixels, 5546 are within 4 levels. The 279 that
differ by more than 20 lie along the rotated box's edges.

**Result.** Confirmed as stated: translucent stops under rotation are drawn as closely as
opaque ones there. Neither is close to WebKit at the edges.

**Concern for the next iteration.** A rotated gradient's edges are up to 69 levels off, while a
rotated box's are within 2 (xf-rotate-box). The gradient's texture is the box at its scale with
no margin, so its edges' coverage may come from sampling past the texture rather than from the
box's coverage. The rows left otherwise are as H130 left them.

### H132: a rotated gradient's edges covered twice

**Hypothesis.** A gradient under rotation or skew is drawn by the image pipeline, whose edges
are linear ramps a target pixel wide, as WebKit resamples a rotated image (H67). H131 found
those edges up to 69 levels off. WebKit paints a gradient background as a fill, not an image,
and a rotated box's fill is within 2 levels when covered by area (H65, xf-rotate-box). Covering
a gradient's edges by area would bring them as close.

**Measurement.** A new row, gradient-rotate: a 60 × 24 CSS pixel box under rotate(−9deg) with
linear-gradient(70deg, rgb(255,220,0), rgb(0,0,255)), with the conic rows of H131:

| row | linear ramps | area | area squared | area through itself, Core Graphics' rounding |
|---|---|---|---|---|
| gradient-rotate | not run | 67, 4903 | 8, 4822 | 9, 4826 |
| gradient-conic-rotate | 69, 5936 | 67, 5922 | 43, 5824 | 43, 5842 |
| gradient-conic-translucent-rotate | 64, 5772 | 62, 5754 | 31, 5629 | 31, 5648 |

Covered by area, the edges were still more covered than WebKit's on every side, while a rotated
box's are not. Squaring the area took the largest edge differences from 67 to 8.

**Formal check.** WebKit doesn't fill a gradient's path with the gradient. It clips to the
background's box, then draws the gradient over the clip, and the box's path is filled through
it, so an edge pixel is covered by the fill's area through the clip's: Core Graphics' 8-bit clip
coverage times the fill's, each its area, which is the area squared. The shaders already compute
a coverage through a clip as Core Graphics does (H111); using it here gives the last column.
That is a level off the plain square at most, and it follows Core Graphics' arithmetic, so it
is kept.

**Change.** Under rotation or skew, a gradient item's edges in the image pipeline are its box's
area coverage through itself, instead of the image's ramps.

**Result.** Confirmed. In gradient-rotate, 4505 of the differing values are inside the box,
by 1 to 3 levels, and 321 are at its edges, all but 25 within 4 levels. The conic rows' larger
differences are inside the box: 9 values at the conic's center differ by 10 or more.

**Concern for the next iteration.** A rotated gradient's inside is its texture at the box's
scale, resampled, where WebKit draws it in device pixels; resampling costs a level or two, and
around a conic's center more. Drawing it in the target's pixels, as under a translation and
scale (H125), would avoid that.

### H133: rotated gradients drawn in the target's pixels

**Hypothesis.** Under a rotation or skew, a gradient's texture is its box at its scale, and the
image pipeline resamples it through the item's transform (H132). WebKit draws it in device
pixels through the transform instead, and under a translation and scale drawing it in the
target's pixels matches WebKit exactly (H113, H125). Drawing a rotated gradient the same way,
through the item's map, would match WebKit inside the box as well as at its edges.

**Formal check.** A texture covering the target pixels the rotated box touches, drawn without
the item's transform, holds the gradient as Core Graphics draws it in device pixels. Its edges
come from Core Graphics too: WebKit clips to the background's box and then fills the box
through a second clip, so clipping the context to the box twice gives the coverage H132
modeled in the shader. A conic gradient keeps its target-aligned frame (H125), with the map in
place of its offset.

**Change.** The renderer's key for a gradient under a rotation or skew carries the item's linear
map in device pixels and its offset in the texture, its line and box in the item's own
coordinates. Its texture covers the target pixels the transformed box touches, is drawn through
the map and clipped to the box twice, and is placed without the item's transform, as under a
translation and scale. The image pipeline's gradient edge coverage of H132 is no longer
reached and was removed. A renderer test compares a rotated linear gradient with Core Graphics'
drawing of it through the map.

**Measurement.**

| row | H132 | in the target's pixels |
|---|---|---|
| gradient-rotate | 9, 4826 | 0, 0 |
| gradient-conic-rotate | 43, 5842 | 1, 1 |
| gradient-conic-translucent-rotate | 31, 5648 | 1, 3121 |

No other row changed.

**Result.** Confirmed. The rotated linear gradient matches WebKit exactly, the rotated conic but
for a level in one value, and the translucent one within a level, as it is unrotated (H130).

**Concern for the next iteration.** The rows left are at most 5 levels apart, except
xf-emoji-rotate (38), xf-text-scale (12) and xf-decorations-scale (11).

### H134: the scaled rows' glyph bottoms

**Hypothesis.** xf-text-scale (12 levels, 16 values) and xf-decorations-scale (11, 12) share
their stray pixels; the decorations themselves match. Nearly all lie on the bottom rows of flat
glyph bottoms, where LDTX covers a pixel about 9/255 more than WebKit and the pixel above fully
where WebKit leaves 1/255, as if the baseline were a few hundredths of a device pixel lower.
Two causes were tried:

1. Each glyph is rasterized on its own, moved by whole device pixels (H71). If Core Graphics
   quantized a glyph's origin in text space under a non-uniform scale, the move would change
   its phase. Rasterizing the scaled rows' glyphs unmoved would then remove the strays.
2. The capture resolves the transform origin against the border box snapped to device pixels.
   If WebKit resolved it against the box in layout units, the scaled baseline would sit a
   fraction of a pixel off. Resolving it against the unsnapped box would remove the strays.

**Measurement.**

| experiment | xf-text-scale | xf-decorations-scale | other rows |
|---|---|---|---|
| none | 12, 16 | 11, 12 | |
| glyphs unmoved | 12, 16 | 11, 12 | unchanged |
| unsnapped reference box | 12, 16 | 11, 12 | xf-text-rotate 2, 148 → 5, 1232; xf-decorations-rotate 8, 730 → 8, 1333; xf-text-rotate-opacity 2, 134 → 3, 1085 |

**Formal check.** Unmoved rasters change no pixel, so Core Graphics quantizes in device space
and the move keeps the phase. The scaled rows' boxes are already whole device pixels, so the
reference box doesn't move them, while the rotated rows show that WebKit does snap it. With H74,
which found the baseline already on a whole pixel, neither the glyphs' phase nor their place
explains the strays; what remains is how Core Graphics scales the outlines vertically.

**Change.** None.

**Result.** Refuted, both.

**Concern for the next iteration.** xf-emoji-rotate (38) remains the largest difference.

### H135: gradients in rounded boxes

**Hypothesis.** The capture drops a gradient background whenever its box has a rounded corner,
which is common in widgets. WebKit paints a rounded background by clipping to the box's rounded
path and then filling the box with the gradient. Sending the gradient with its corner radii and
clipping its texture to the same path in Core Graphics would match WebKit, now that every
gradient texture is drawn in the target's pixels (H133).

**Measurement.** Six new rows: a 70 × 34 CSS pixel box with 10px corners and a 120deg linear
gradient; one with corners of 16px, 4px, 0 and 9.5px and a radial gradient; a 60 × 28 box with
8px corners and a gradient to rgba(0,0,255,0.5) under translate(3.3px, 0.7px) scale(1.15), and
the same under scale(1.1, 1.2); a 60 × 24 box with 12px 3px corners under rotate(8deg); and
the scaled box without corners, as a control. All but the control were dropped before.

| row | own box as an overflow clip | rounded path, then the box | box, rounded path, box |
|---|---|---|---|
| gradient-round | 0, 0 | 0, 0 | 0, 0 |
| gradient-round-corners | 0, 0 | 0, 0 | 0, 0 |
| gradient-round-scale | 122, 4021 | 1, 3660 | 1, 3660 |
| gradient-round-scale-xy | 162, 3779 (as an ellipse, dropped later) | 1, 3492 | 1, 3492 |
| gradient-round-rotate | not sent | 38, 235 | 1, 33 |
| gradient-translucent-scale | | | 1, 3780 |

The first attempt sent the gradient's own box as a rounded overflow clip, which the renderer
already draws (H110). It matched the unscaled rows, but the renderer's clips lie on whole
device pixels (H108) and have circular corners. The scaled box lies between pixels, so its top
edge was 41 levels too dark, and under a non-uniform scale WebKit's corners are ellipses.

**Formal check.** Items already carry their own corner radii on the wire (H112), so the capture
sends a rounded gradient's radii without a wire change. The radii must be circular, fit the box
without CSS scaling them down, and come without a border, where the background fills the
rounded box itself. The renderer builds the box's path as WebKit does,
`WebWidgetShadows.roundedPath`, in the item's units, and scales it to the texture's, so a
non-uniform scale gives elliptical corners. Under a rotation the straight edges were too dark
with one rectangle clip and the rounded one, as the square edges of H132 were with one clip.
WebKit clips to the background's rectangle, then to its rounded path, then fills the
rectangle through a third clip, and three clips match. The control row differs as the scaled
rounded rows do, so their one-level values come from a translucent gradient under a scale, not
from the corners.

**Change.** The capture sends a smooth gradient in a box with circular corners that fit, and
no border, with its radii. The renderer clips its texture to the box, the rounded path and the
box again. A capture test checks the radii sent and the three cases not sent.

**Result.** Confirmed. Unscaled rounded gradients match WebKit exactly, rotated ones but for a
level in 33 values, and scaled ones as square scaled gradients of translucent stops do.

**Concern for the next iteration.** A gradient of translucent stops under a translation and
scale differs from WebKit by a level in most of its values (gradient-translucent-scale), while
unscaled it matches exactly (gradient-translucent). xf-emoji-rotate (38) remains the largest
difference.

### H136: translucent gradients under a scale

**Hypothesis.** A gradient of translucent stops under a translation and scale differs from
WebKit by a level in most of its values (gradient-translucent-scale, 1, 3780) because the
renderer draws it in a frame other than WebKit's: either the texture should be framed in the
target's pixels, as rotated gradients are (H132), or the scale should go through the context's
transform rather than into the line.

**Measurement.**

| row | before | framed in the target's pixels | through the context's transform |
|---|---|---|---|
| gradient-translucent | 0, 0 | 1, 5177 | 0, 0 |
| gradient-radial-side | 0, 0 | 1, 1722 | 0, 0 |
| gradient-translucent-scale | 1, 3780 | 1, 3780 | 1, 3780 |
| gradient-round-scale | 1, 3660 | 1, 3660 | 1, 3660 |

An offline probe drew the row with Core Graphics' own premultiplied gradient, reached through
its private options only in the probe, under the row's exact transform and clip. It matched
the renderer in every value and differed from WebKit by a level in 7,450 values. Moving the
bitmap's origin by 0 to 63 pixels on each axis, or clipping once or twice, changed nothing.
Both renderings dither each row into about four values, in different phases.

**Formal check.** The renderer's ramp already equals Core Graphics' premultiplied gradient for
this geometry, at every bitmap offset, so neither its frame nor its transform explains the
difference. WebKit's value comes from something outside the gradient call, such as the layer
or buffer it draws a scaled element into, which the capture does not see.

**Change.** None. Both variants were reverted.

**Result.** Refuted. The one-level differences of translucent gradients under a scale remain
in their baselines.

**Concern for the next iteration.** xf-emoji-rotate (38) remains the largest difference,
followed by xf-text-scale (12) and xf-decorations-scale (11).

### H137: a rotated emoji's run origin in the text matrix

**Hypothesis.** WebKit draws each run of glyphs in one font from a text position in the text
matrix, with the glyphs' positions relative to it, while the renderer puts the whole offset into
the positions (H39). A color bitmap glyph is resampled by where its offset lies, so under a
rotation the emoji's few large differences in xf-emoji-rotate (38, 174) may come from that
split.

**Measurement.** An offline probe drew each emoji alone under the row's rotation and scale and
swept its position. Within the smiling face no position matched WebKit closer than the
renderer's. Within the party popper, the 38-level pixel was the only one far off, and a shift of
four thousandths of a device pixel brought it down to 15 levels. That shows how sharply a
rotated bitmap glyph depends on its position. With the run's start moved into the text matrix
for color glyphs, as largest difference and pixels that differ:

| row | before | run origin in the text matrix |
|---|---|---|
| xf-emoji-rotate | 38, 174 | 146, 2785 |

Every other row was unchanged.

**Formal check.** Core Graphics resamples a color bitmap glyph by the text matrix's
translation and its glyph position differently, as H39 found without a rotation. The renderer's
split, origin in the positions, is already the closer one under a rotation too. The remaining
pixels sit on sharp edges inside the party popper, where thousandths of a pixel decide a value,
so they need the glyph's device position as WebKit computes it, not a different call.

**Change.** None. The variant was reverted.

**Result.** Refuted.

**Concern for the next iteration.** xf-emoji-rotate (38) remains the largest difference,
followed by xf-text-scale (12) and xf-decorations-scale (11).

### H138: a survey of common CSS still not compared

**Hypothesis.** The remaining differences of the compared rows are small, and H137, H136 and
H134 found no cause for them in the renderer. As in H77, common CSS that no row draws may hide
larger gaps: generated content, list markers, borders with a color per side, blurred text
shadows, filters and clip paths.

**Measurement.** Seven rows were added at the end of the list. As largest difference and pixels
that differ:

| row | CSS | result |
|---|---|---|
| survey-before-text | `::before { content: 'Hi ' }` in red | 255, 411 |
| survey-before-box | `::before` as a 10 × 10 blue inline block | 255, 400 |
| survey-list-marker | a `ul` item's disc | 255, 120 |
| survey-border-colors | `border: 4px solid` with four side colors | 255, 1480 |
| survey-text-shadow-blur | `text-shadow: 2px 2px 3px` | 137, 5107 |
| survey-filter-blur | `filter: blur(2px)` on a box | 177, 3808 |
| survey-clip-path | `clip-path: circle(14px)` | 255, 2452 |

Every other row was unchanged.

**Formal check.**

- **Generated content.** Neither the `::before` text nor its box is drawn: the capture walks
  DOM nodes, and generated content and markers have none.
- **Side colors.** The whole border is drawn in the top side's color, as H77 found; WebKit
  meets the sides on diagonals.
- **Text shadow.** A blurred text shadow is not drawn at all, while a hard one is
  (css-text-shadow).
- **Filter and clip path.** The box is drawn unfiltered and unclipped.

**Change.** The yardstick gains the seven rows at the baselines above. No other code changed.

**Result.** Confirmed: each feature is missing from the display list, and each is a larger
difference than any compared row.

**Concern for the next iteration.** Of the seven, the blurred text shadow can reuse the blurred
box shadows' machinery (H114), and the side colors need only the capture and diagonal joins.
Generated content needs a way to measure text without a DOM node.

### H139: blurred text shadows

**Hypothesis.** H138 found a blurred text shadow not drawn at all (survey-text-shadow-blur,
137, 5107): the capture sends text shadows only when none is blurred (H86). WebKit paints a
blurred text shadow as Core Graphics' own shadow of the glyphs, so a copy of the line sent with
its blur and drawn as that shadow, without the glyphs, would match.

**Measurement.** As largest difference and pixels that differ, survey-text-shadow-blur:

| variant | result |
|---|---|
| not drawn | 137, 5107 |
| Core Graphics shadow, one draw per cluster | 8, 588 |
| the same, blur × 0.9, or glyphs filled black | 8, 588 |
| one draw per run of glyphs in one font | 0, 0 |

Every other row was unchanged. An offline probe drew the row in Core Graphics with the shadow
set and the text drawn once, and matched WebKit exactly; so did a shadow drawn on its own into
an alpha-only bitmap, composited at the color's alpha, with the glyphs over it. Core Graphics
quantizes the blur, so 0.9 of it drew the same pixels, and the glyphs' fill doesn't reach the
shadow. The renderer's remaining differences lay beside the glyphs, where neighboring glyphs'
shadows overlap: drawn a cluster at a time, each glyph's shadow was blurred on its own and the
shadows composited over each other, lighter than the blur of the glyphs together.

**Formal check.**

- **Wire.** Version 15 is unchanged in layout. A text item's style gains bit 2, blurred, with
  the blur in CSS pixels as an f32 after the word spacing, decoded into `shadow[0]` and
  rejected unless it lies in (0, 1000].
- **Capture.** Each text shadow is sent as before, the last listed first, moved by its offset,
  with its blur when it has one. Blurred shadows are sent only under a translation; under any
  other transform, as before, none of an element's shadows are.
- **Renderer.** A blurred line is rasterized apart from the glyph atlas into one coverage
  slice: an alpha-only bitmap padded by twice the blur, its shadow set to the blur in raster
  pixels, with the glyphs drawn a run at a time, as WebKit draws them, far enough beside the
  bitmap that only the shadow, moved back by the same distance, falls on it. The line's color
  is then composited through it as through any coverage. A blurred line under any other
  transform draws nothing.
- **Not covered.** Blurred text shadows under a scale, rotation or skew, and lines of several
  fonts, where WebKit's runs and the renderer's could break differently.

**Change.**

- The wire format, capture and rasterizer carry and draw blurred text shadows.
- A wire test decodes a blur and rejects out-of-range ones and an unknown style bit. The capture
  test checks a blurred shadow's blur and offset, and that none is sent under a rotation. A
  renderer test checks that a blurred line is soft and spreads past its glyphs, and that a
  rotated one draws nothing.
- survey-text-shadow-blur leaves the baselines.

**Result.** Confirmed. Blurred text shadows match WebKit exactly.

**Concern for the next iteration.** Of H138's rows, per-side border colors need only the
capture and diagonal joins; generated content needs text measured without a DOM node.

### H140: borders whose sides differ in color

**Hypothesis.** H138 found a border whose four sides have their own colors drawn wholly in the
top side's (survey-border-colors, 255, 1480). In WebKit's image the sides meet on their
corners' diagonals, and each diagonal pixel is half one side over half the other: the top or
bottom side first, then the left or right one, at every corner. A mitered border (H120) already
covers those pixels twice at half coverage, so the same border with a color per side would
match.

**Measurement.** As largest difference and pixels that differ:

| row | before | after |
|---|---|---|
| survey-border-colors | 255, 1480 | 0, 0 |

Every other row was unchanged. The four diagonal pixels matched only the horizontal side
composited first: red then yellow, red then green, blue then yellow and blue then green, each
at half coverage over the background.

**Formal check.**

- **Wire.** Version 15 keeps its number. A mitered box is followed by three color strings, its
  right, bottom and left sides', its border being the top side's; a missing one is rejected.
  They decode into a new `sideColors` field, which frame embedding offsets as it does the other
  strings and the Metal structure mirrors. Double borders and outlines send their one color
  three times.
- **Capture.** A square border with solid sides of one width, all of opaque colors that differ,
  under a translation, is sent as one mitered box with its background and side colors. Others
  are sent as before.
- **Renderer.** A mitered box's ring pixels take their side's color: in a corner square, the
  side whose half of the diagonal they lie in, and on the diagonal the horizontal side's, then
  the vertical side's, at half coverage each.
- **Not covered.** Side colors on borders of different widths, where the diagonals cross
  pixels off their centers; rounded, dashed, double or translucent ones; and any other
  transform.

**Change.**

- The wire format, capture and box shader carry and draw a border's side colors.
- A wire test decodes them and rejects missing ones. A capture test checks the colors sent, and
  that a rounded or rotated border is sent as before. A renderer test checks each side's color
  and the four diagonals.
- survey-border-colors leaves the baselines.

**Result.** Confirmed. Square borders of one width with their own side colors match WebKit
exactly.

**Concern for the next iteration.** Of H138's rows, generated content (`::before` text and
boxes, list markers) and filters and clip paths remain.

### H141: clip paths as rounded clips

**Hypothesis.** H138 found `clip-path: circle(14px)` not applied at all (survey-clip-path, 255,
2452). WebKit clips to a basic shape's path as it clips to a rounded overflow box, through Core
Graphics' clip, and a circle or an inset rectangle with one corner radius is such a box. Sent as
a rounded clip in the element's coordinates, which the renderer already draws (H108, H110), it
would match, for the element's own items and its descendants alike.

**Measurement.** Two rows were added: an inset with a radius over a child that overflows it, and
an off-center circle given in percentages over white text. As largest difference and pixels that
differ:

| row | before | after |
|---|---|---|
| survey-clip-path | 255, 2452 | 0, 0 |
| clip-path-inset | | 0, 0 |
| clip-path-circle-at | | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** A computed `circle(r px at x y)`, its center in pixels or percentages of the
  border box and its center by default, or `inset(...)` of one to four pixel lengths with an
  optional single `round` radius, shrunk to fit, becomes a clip entry in the element's
  coordinates. It joins both the clips of the element's own items and those of its
  descendants, so the existing clip code cuts or carries them. Other shapes are ignored.
- **Wire and renderer.** Unchanged.
- **Not covered.** Ellipses, polygons, paths, per-corner or elliptical inset radii, reference
  boxes other than the border box, and clip paths under a rotation or skew, where clips are
  sent only as their bounding boxes.

**Change.**

- The capture sends circle and inset clip paths as rounded clips.
- A capture test checks the clips sent for a circle, an inset and its child, and none for a
  polygon. Two comparison rows are added, and survey-clip-path leaves the baselines.

**Result.** Confirmed. Circle and inset clip paths match WebKit exactly.

**Concern for the next iteration.** Of H138's rows, generated content (`::before` text and
boxes, list markers) and the blur filter remain.

### H142: inline ::before text

**Hypothesis.** H138 found `::before` text not drawn (survey-before-text, 255, 411): the capture
walks DOM nodes, and generated content has none to measure. When the pseudo-element draws only
a string inline, in the element's font, WebKit lays it out before the element's first text, so
it starts at the element's content edge and ends where that text starts. Sent as a typeset line
from that edge, which the renderer lays out with CoreText as WebKit does, it would match.

**Measurement.** Two rows were added: a block whose `::before` is `Note: ` in Helvetica, and a
span whose `::before` is an arrow and two spaces in bold system-ui. As largest difference and
pixels that differ:

| row | before | after |
|---|---|---|
| survey-before-text | 255, 411 | 0, 0 |
| before-text-block | | 0, 0 |
| before-text-arrow | | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** An element whose first child is text, and whose `::before` content is one
  quoted string without escapes, displayed inline and unpositioned, with the element's text
  style, no transform of its case, spacing, margins, padding, borders or background, and an
  opaque or translucent color, sends the string as a typeset line in that color before the
  text. The line starts at an inline element's first box after its border and padding, or at
  a block's content edge when its text starts there, and takes the top and height of the
  text's first line. Its width is the string's advance on a canvas in the element's font, and
  it is sent only when that advance ends within a pixel of where the text starts, which checks
  the layout guessed.
- **Wire and renderer.** Unchanged.
- **Not covered.** `::after`, generated content that is a box, an image, a counter or an
  attribute, strings in another font or with escapes, strings that wrap, and elements whose
  first child is not text.

**Change.**

- The capture sends inline `::before` text as a typeset line.
- A capture test checks the line sent and that a string in another font is not. Two comparison
  rows are added, and survey-before-text leaves the baselines.

**Result.** Confirmed. Inline `::before` strings match WebKit exactly.

**Concern for the next iteration.** Of H138's rows, a `::before` box, list markers and the blur
filter remain.

### H143: inline-block ::before boxes

**Hypothesis.** H138 found a `::before` inline-block with a size and a background not drawn
(survey-before-box, 255, 400). An empty inline-block sits with its bottom margin edge on the
line's baseline and starts at the element's content edge, as a `::before` string does (H142), so
it can be placed from the line of the element's first text without a DOM node: its left after
its left margin, and its bottom on the baseline.

**Measurement.** Two rows were added: a 7 × 7 box with margins on all sides before Helvetica in a
block, and a 12 × 4 box before Times in a span. As largest difference and pixels that differ:

| row | baseline from | result |
|---|---|---|
| survey-before-box | the text's top plus its rounded ascent | 255, 40 |
| survey-before-box | the text's bottom less its descent | 0, 0 |
| before-box-helvetica | the same | 0, 0 |
| before-box-times | the same | 0, 0 |

Every other row was unchanged. With the ascent, the box sat a device pixel high in both of its
rows' edges; the renderer already places text by the descent above its bottom, and so does
WebKit's baseline.

**Formal check.**

- **Capture.** An element whose first child is text, and whose `::before` has empty content,
  is an unpositioned, unfloated, untransformed inline-block on the baseline, has a width and
  height in pixels, an opaque background and no border, padding or radius, is sent as a box
  before the text. It starts at the content edge, as in H142, after its left margin, and its
  bottom margin edge lies the font's descent, read on a canvas at a thousand times the size,
  above the bottom of the text's first line. It is sent only when its right margin ends within
  a pixel of where the text starts.
- **Wire and renderer.** Unchanged.
- **Not covered.** Boxes with borders, radii, images or content, other vertical alignments,
  boxes taller than the line's ascent, which move the baseline, and `::after`.

**Change.**

- The capture sends inline-block `::before` boxes.
- A capture test checks the box sent, its order before the text, and that a rounded one is not.
  Two comparison rows are added, and survey-before-box leaves the baselines.

**Result.** Confirmed. Empty inline-block `::before` boxes match WebKit exactly.

**Concern for the next iteration.** Of H138's rows, list markers and the blur filter remain.

### H144: disc list markers

**Hypothesis.** H138 found an outside list marker not drawn (survey-list-marker, 255, 120).
WebKit draws a disc not as the "•" character but as a filled circle placed from the font's
ascent, so it can be sent as a round box from the item's content edge and the baseline of its
first text, as H143 places a `::before` box.

**Measurement.** Sending the marker as the text "• " ending at the content edge, as H142 sends a
`::before` string, made survey-list-marker worse (255, 167). An offline probe matched WebKit's
disc exactly with Core Graphics filling an ellipse whose diameter is (ascent × 2/3 + 1) / 2 in
layout units of a 64th of a pixel, 15.46875 being the system font's ascent at 16 pixels. Three
rows were added: Helvetica at 12 pixels, Times at 24 in blue, and the system font at 21. Fitting
each row's disc put its left edge at the content edge less two-thirds of the ascent in whole
pixels, less 7, and its top at the baseline less the ascent plus 3 (ascent − ascent × 2/3) / 2.
The fits for Helvetica and Times needed WebKit's ascent for them, raised by 15% of the font's
height rounded to a whole pixel. As largest difference and pixels that differ:

| step | survey-list-marker | list-disc-helvetica | list-disc-times | list-disc-sys-21 |
|---|---|---|---|---|
| the text "• " | 255, 167 | 255, 106 | 255, 388 | 255, 268 |
| a round box, 8 pixels to the right | 255, 229 | 255, 141 | 255, 424 | 255, 378 |
| a round box in place | 130, 51 | 119, 35 | 168, 62 | 124, 64 |
| under a map moved to it | 102, 45 | 124, 36 | 181, 70 | 143, 62 |
| a unit circle scaled to the disc | 0, 0 | 69, 32 | 114, 61 | 11, 53 |
| the ascent at the size | 146, 54 | 71, 32 | 10, 51 | 89, 58 |
| the raised ascent told by sizes | 0, 0 | 7, 27 | 10, 51 | 11, 53 |

Every other row was unchanged. A round box snaps to device pixels, and under a translation its
snapped size still loses the disc's fraction, so the disc is sent as a unit circle under a map
of its diameter. The canvas reports the ascent rounded to a whole pixel at any size, so the
ascent is read at a thousand times the size, where WebKit's raised fonts lack the rounding of
their raise. Whether a font is raised is told by which of the two ascents rounds to the canvas's
at every size from 9 to 40. The remaining differences fit a disc within a 64th of a pixel of the
one sent.

**Formal check.**

- **Capture.** A list item whose first child is text, with an outside disc marker, no marker
  image, left-to-right direction, a marker in the item's font and an opaque color, and first
  text within a pixel of its content edge, sends its marker before the text as a box of size 1
  with radius 0.5. Its map is the item's, scaled by the diameter and moved to the disc's left
  and top. The ascent is the canvas's at a thousand times the size, with the raise rounded when
  the font is raised; a font that fits neither model sends no marker.
- **Wire and renderer.** Unchanged.
- **Not covered.** Circle, square and numbered markers, inside markers, marker images, markers
  styled through `::marker` beyond their color, right-to-left items, items whose first child is
  not text, and markers under an overflow clip, which the disc's own map leaves uncut.

**Change.**

- The capture sends disc list markers.
- A capture test checks the disc sent, its order before the text, and that a decimal marker is
  not. Three comparison rows are added, and survey-list-marker leaves the baselines.

**Result.** Confirmed. A disc matches WebKit exactly in the system font at 16 pixels, and lies
within a 64th of a pixel of WebKit's in the other three rows.

**Concern for the next iteration.** Of H138's rows, the blur filter remains.

### H145: blur filters

**Hypothesis.** H138 found a box under `filter: blur(2px)` drawn sharp (survey-filter-blur, 177,
3808). If WebKit blurs a filtered box by a Gaussian in device pixels, a lone box of one color can
be sent as a new item that the renderer blurs into a texture as it does a shadow (H114), with
no layer of the element's content.

**Measurement.** The survey row's edge fit a discrete Gaussian of deviation 4 device pixels,
cut off at 8 and normalized, within half a level; ShadowBlur's three box blurs did not fit.
Three rows were added: a red box blurred by 0.75 pixels, a green one by 5.5, and a black one at
fractional pixels blurred by 3. Fifteen temporary rows, blurring a box by 0.25 to 10 pixels,
fit Gaussians whose deviation in device pixels was not twice the blur: 2 for every blur up to
1.25, then 3, 5, 6, 7, 8, 8, 9, 11, 13, and about 15 and 19. That is half of WebKit's FEGaussianBlur kernel
size, max(2, ⌊blur × 3√(2π)/4 + 0.5⌋) in CSS pixels, scaled to device pixels, though a triple
box blur of that size missed by up to 8 levels, and the Gaussian was again cut off at twice its
deviation. As largest difference and pixels that differ:

| step | survey-filter-blur | filter-blur-small | filter-blur-large | filter-blur-offset |
|---|---|---|---|---|
| a sharp box | 177, 3808 | — | — | — |
| a Gaussian of the blur | 1, 176 | 29, 1720 | 11, 10940 | 1, 392 |
| of half WebKit's kernel size | 1, 176 | 2, 428 | 2, 2608 | 1, 392 |
| the horizontal pass in 8 bits | 1, 36 | 1, 412 | 2, 1962 | 1, 208 |
| the vertical pass in 8 bits | 1, 220 | 2, 476 | 2, 2900 | 1, 496 |

Every other row was unchanged. With an 8-bit horizontal pass, the blurs at 8 and 10 pixels
still differed by 2 levels in their fits, which the comparison rows don't reach.

**Formal check.**

- **Capture.** An element whose filter is one blur of up to 1000 pixels, with an opaque
  background color and no background image, box shadow, border, radius, child element, text or
  generated content, under a map without scale, rotation or skew, is sent as a blur item in
  place of its box, with its color and the deviation WebKit blurs it by.
- **Wire.** Version 15 keeps its number. Item kind 6, blur, carries a fill color and a deviation
  in CSS pixels, greater than 0 and at most 1000, held in `shadow[0]`; a missing color or a
  deviation out of range is malformed.
- **Renderer.** A blur item is drawn as a shadow is, into a texture on whole target pixels
  without the item's transform, covering the box snapped to target pixels grown by twice the
  deviation in target pixels, rounded up. Its coverage is the product of each axis's coverage of
  the snapped box convolved with the cut, normalized Gaussian, the horizontal pass rounded to 8
  bits, times the premultiplied color.
- **Not covered.** Filtered elements with content, borders, radii, shadows or images, other
  filter functions and lists of them, filters under a scale, rotation or skew, and filters on
  the root.

**Change.**

- The capture sends a lone box under a blur filter as a blur item.
- The wire decodes item kind 6, and the renderer draws it from the shadow textures.
- A wire test decodes a blur item and rejects malformed ones; a capture test checks the
  deviations sent and that rounded or filled boxes are not; a renderer test checks a blurred
  edge's values. Three comparison rows are added, and survey-filter-blur's baseline is
  tightened.

**Result.** Confirmed. A lone box under a blur filter is drawn within 2 levels of WebKit's.

**Concern for the next iteration.** H138's survey rows are all drawn. The largest remaining
differences are rotated emoji (xf-emoji-rotate), scaled text (xf-text-scale) and scaled
decorations (xf-decorations-scale).

### H146: a second survey of common CSS

**Hypothesis.** H138's seven rows are all drawn now (H139 to H145), and the largest remaining
differences, rotated emoji and scaled glyph bottoms, were refuted in H137 and H134 as sharp
edges that hundredths of a pixel decide. More common CSS that no row draws may hide larger gaps:
`::after`, numbered markers, three-dimensional border styles, side colors on rounded borders,
the drop shadow filter, blurred inset shadows, text strokes, wavy underlines and blend modes.

**Measurement.** Nine rows were added. As largest difference and pixels that differ:

| row | CSS | result |
|---|---|---|
| survey-after-text | `::after { content: ' ok' }` in green | 255, 515 |
| survey-list-decimal | an `ol` item's number | 255, 147 |
| survey-border-inset | `border: 4px inset` | 84, 2176 |
| survey-border-round-colors | four side colors on an 8-pixel radius | 255, 1422 |
| survey-drop-shadow | `filter: drop-shadow(3px 3px 2px)` | 119, 2144 |
| survey-inset-shadow-blur | `box-shadow: inset 0 0 6px` | 174, 3264 |
| survey-text-stroke | `-webkit-text-stroke: 1px` | 255, 2538 |
| survey-wavy-underline | `text-decoration: underline wavy` | 255, 686 |
| survey-blend-multiply | `mix-blend-mode: multiply` | 255, 3200 |

Every other row was unchanged.

**Formal check.**

- **Generated content and markers.** H142 to H144 send only `::before` and disc markers; an
  `::after` string and a decimal marker are not drawn.
- **Borders.** An inset border is drawn in its color, rgb(0, 120, 200), while WebKit draws its
  top and left sides darker, rgb(0, 70, 116), and its bottom and right lighter, rgb(0, 153,
  255). Side colors are sent only for a square border (H140); a rounded one is drawn in the
  top side's color.
- **Shadows and filters.** A blurred inset shadow and a drop shadow filter are not drawn; the
  box under the drop shadow is.
- **Text.** The stroke is not drawn around the glyphs, and a wavy underline is not drawn
  (H117's limitation).
- **Blending.** The box is drawn over the background without multiplying.

**Change.** The yardstick gains the nine rows at the baselines above. No other code changed.

**Result.** Confirmed: each feature is drawn differently from WebKit, and each difference is
larger than those of the rows compared before.

**Concern for the next iteration.** `::after` text can follow H142's `::before` text from the
end of the element's last line, and a decimal marker H144's disc, as text ending before the
content edge. The blend mode, an inset border and a drop shadow are each one formula or one
shadow item away.

### H147: inset and outset borders

**Hypothesis.** H146 found an inset border drawn in its color (survey-border-inset, 84, 2176),
while WebKit draws its top and left sides darker and its bottom and right lighter. WebKit shades
an inset or outset side with `Color::dark()` or `Color::light()`, which scale each channel by
(v − 0.33) / v or min(1, v + 0.33) / v, v being the largest channel. It leaves a color dark
enough unshaded when darkening and one light enough when lightening. So an inset or outset
border can be sent as H140's mitered box with its sides shaded.

**Measurement.** Three rows were added: a 5-pixel outset border in brick red over a light
background, a 3-pixel inset one in near-black, and a 4-pixel outset one in near-white lavender.
As largest difference and pixels that differ:

| step | survey-border-inset | border-outset | border-inset-dark | border-outset-light |
|---|---|---|---|---|
| shaded sides | 63, 16 | 56, 20 | 63, 12 | 24, 16 |
| sides of one color joined | 0, 0 | 0, 0 | 0, 0 | 0, 0 |

Every other row was unchanged. The shaded colors matched WebKit's on every side, rounded to 8
bits. The remaining pixels lay on the two diagonals between sides of one color, which the
renderer painted as a seam of two half coverages and WebKit filled. WebKit mitres a join only
between sides of different colors, so the renderer now joins sides of one color, unless all
four are one color, as a double border's rings are sent and as H120 found WebKit seams them.

**Formal check.**

- **Capture.** A square border of one width under a translation whose sides are solid, inset
  or outset in `rgb()` colors is sent as a mitered box with each side's color. An inset side is
  darkened on the top and left and lightened on the bottom and right, an outset one the other
  way round. Darkening skips a color whose relative luminance is at most 0.014443844, and
  lightening skips one whose relative luminance is at least 0.83077; black lightens to
  rgb(84, 84, 84), as `Color::light()` gives it, which no row compares. A border whose shaded sides are all one color is sent as before.
- **Wire.** Unchanged.
- **Renderer.** On a mitered box's diagonal between two sides of one color, the pixel takes
  that color without a seam, unless all four sides are one color.
- **Not covered.** Groove and ridge borders, inset and outset borders with radii or of
  different widths, and borders under a scale, rotation or skew.

**Change.**

- The capture shades inset and outset sides and sends them as side colors.
- The renderer joins mitered sides of one color.
- A capture test checks the shaded colors of an inset border and of a black outset one; a
  renderer test checks a joined corner and a seamed one. Three comparison rows are added, and
  survey-border-inset leaves the baselines.

**Result.** Confirmed. Inset and outset borders match WebKit exactly.

**Concern for the next iteration.** Of H146's rows, `::after` text and the decimal marker can
follow H142 and H144; side colors on rounded borders, the drop shadow, blurred inset shadows,
text strokes, wavy underlines and the multiply blend mode remain.

### H148: inline ::after text

**Hypothesis.** H146 found an `::after` string not drawn (survey-after-text, 255, 515). WebKit
lays an inline `::after` string out right after the element's last text, so it can be sent as
H142 sends a `::before` string: a typeset line in the element's font, starting where the line
of the last text ends.

**Measurement.** Two rows were added: " (new)" in red after a Helvetica block, and " — end" in
blue after an italic Times span. As largest difference and pixels that differ:

| step | survey-after-text | after-text-block | after-text-times |
|---|---|---|---|
| none | 255, 515 | 255, 927 | 255, 818 |
| only after text not typeset | 255, 515 | 255, 927 | 255, 818 |
| after any text line | 0, 0 | 0, 0 | 0, 0 |

Every other row was unchanged. The first variant sent nothing, because the capture marks plain
lines typeset too; the check was meant only to skip generated lines, which come later.

**Formal check.**

- **Capture.** An element whose last child is text, and whose `::after` draws only a string in
  its font, as H142 requires of a `::before`, sends the string as a typeset line in the
  pseudo-element's color. It starts at the end of the element's last line of text, on that
  line, in left-to-right text that doesn't preserve white space. An inline element's last box
  must end, less its right border and padding, within a pixel of the string's end; a block
  must align its text left and keep the string before its content edge. Neither string is
  sent when the element or the pseudo-element has a text shadow or a decoration, which would
  paint the string too.
- **Wire and renderer.** Unchanged.
- **Not covered.** `::after` strings that wrap, follow an element child, are centered or right
  aligned, or carry their own font, box or decorations.

**Change.**

- The capture sends inline `::after` strings, sharing H142's checks.
- A capture test checks the line sent and that a decorated or overflowing one is not. Two
  comparison rows are added, and survey-after-text leaves the baselines.

**Result.** Confirmed. Inline `::after` strings match WebKit exactly.

**Concern for the next iteration.** Of H146's rows, the decimal marker can follow H144 as text
ending before the content edge.

### H149: decimal list markers

**Hypothesis.** H146 found an ordered list's number not drawn (survey-list-decimal, 255, 147).
WebKit draws a decimal marker as the text of the number and its suffix ". " in the item's font.
So it can be sent as a typeset line ending at the item's content edge, as H142 sends a
`::before` string ending where the text starts.

**Measurement.** Two rows were added: two items numbered 9 and 10 in Helvetica at 14 pixels,
the second in blue, and one item in Times at 20. Three temporary rows, lists of three items from
1, 8 and 98 in Helvetica, located the offsets. As largest difference and pixels that differ:

| step | survey-list-decimal | list-decimal-helvetica | list-decimal-times |
|---|---|---|---|
| the text ending at the content edge | 255, 217 | 137, 167 | 0, 0 |
| in tabular figures | 255, 269 | 137, 167 | 0, 0 |
| ending where measured | 0, 0 | 137, 167 | 0, 0 |

Every other row was unchanged. In the system font WebKit's "1" was wider than the line's: the
user agent style gives `::marker` `font-variant-numeric: tabular-nums`, so the marker's digits
take the font's tabular figures. Helvetica's and Times' figures are tabular already. The canvas
can't measure tabular figures, so the capture measures the line without them, and the renderer
moves a tabular line so that it ends where the capture measured it to end.

In Helvetica, WebKit placed every marker of one or three digits a quarter pixel further right
than the line ending at the content edge, and every marker of two digits exactly there. The
offset didn't follow the number's value, the item's place in the list or the fraction of the
line's width. It stays unexplained.

**Formal check.**

- **Capture.** An outside decimal marker of a list item whose first text starts at its content
  edge, in an `ol` that isn't reversed, sets no `value` on its items, and resets and increments
  no counter of its own, is sent before the text as a typeset line of the item's ordinal and
  ". ". Its color is the marker's, and its font the item's, compared as H144 compares it. The
  line ends at the content edge, measured on a canvas, and is marked tabular.
- **Wire.** Version 15 keeps its number. A text item's style gains bit 3, tabular, decoded into
  the item's `tabular` field, which takes the struct's padding byte; a style above 15 is
  malformed.
- **Renderer.** A tabular line is laid out with the font's `tnum` feature, keyed by its width,
  and moved so that its advance ends at its item's right edge.
- **Not covered.** Other numbering styles, reversed lists, items with values, counters set by
  CSS, inside markers, and the quarter pixel of one- and three-digit markers in Helvetica.

**Change.**

- The capture sends decimal markers as tabular typeset lines.
- The wire carries the tabular bit, and the renderer lays tabular lines out with tabular
  figures, ending where measured.
- A wire test decodes the bit and rejects the next one; a capture test checks the markers'
  text, colors and ends and that a reversed list's isn't sent. Two comparison rows are added,
  list-decimal-helvetica at a baseline, and survey-list-decimal leaves the baselines.

**Result.** Confirmed for the system font and Times, which match WebKit exactly. Partly refuted
for Helvetica, whose one-digit marker sits a quarter pixel off.

**Concern for the next iteration.** Of H146's rows, side colors on rounded borders, the drop
shadow, blurred inset shadows, text strokes, wavy underlines and the multiply blend mode remain.

### H150: boxes blending by multiplying

**Hypothesis.** H146 found an element with `mix-blend-mode: multiply` drawn as if it blended
normally (survey-blend-multiply, 255, 3200). WebKit composites such an element in Core Graphics
with the multiply blend mode, which for an opaque source over a destination of any alpha gives
the source times one less the destination's alpha, plus the source times the destination, in
8-bit components. Boxes already read the canvas pixel under them in the shader, so a lone
opaque box can be multiplied there without a layer.

**Measurement.** Two rows were added: a purple box multiplied half over a green box and half over
the clear canvas, and a blue box at fractional offsets and sizes multiplied over a yellow
background. As largest difference and pixels that differ:

| step | survey-blend-multiply | blend-multiply-over-box | blend-multiply-frac |
|---|---|---|---|
| before | 255, 3200 | not measured | not measured |
| multiplied in the shader | 0, 0 | 0, 0 | 0, 0 |

Every other row was unchanged. The fractional row's edges match too, so where the box covers a
pixel only in part, multiplying the fill first and then compositing it with the pixel's coverage
gives WebKit's result.

**Formal check.**

- **Capture.** A box whose element has `mix-blend-mode: multiply`, an opaque background color and
  no background image, border, shadow, opacity below 1, filter, child element, text or generated
  content is marked to multiply.
- **Wire.** Version 15 keeps its number. A box's flag bit 6, which only gradients used for
  radial, means multiply, decoded into the item's new `blend` field, 1 for multiply; the struct's
  padding grows to keep its size a multiple of 4.
- **Renderer.** The box fragment shader replaces a multiplying opaque fill with the 8-bit product
  of the fill and the canvas pixel under it, weighted by that pixel's alpha, before its coverage
  composites it as any other box.
- **Not covered.** Other blend modes, translucent fills, and elements with borders, content or
  descendants, which need a layer blended as a whole.

**Change.**

- The capture marks lone opaque boxes that multiply, the wire carries the mark in the box's
  flags, and the shader multiplies them.
- A wire test decodes the bit for a box and a gradient, a capture test checks that only a lone
  multiplying box is marked, and a renderer test multiplies a box over white and over blue. Two
  comparison rows are added, and survey-blend-multiply leaves the baselines.

**Result.** Confirmed. Multiplied boxes match WebKit exactly.

**Concern for the next iteration.** Of H146's rows, side colors on rounded borders, the drop
shadow, blurred inset shadows, text strokes and wavy underlines remain.

### H151: drop shadow filters

**Hypothesis.** H146 found a box's `filter: drop-shadow()` not drawn (survey-drop-shadow, 119,
2144). WebKit draws a drop shadow as the element's alpha offset, filled with the shadow's color
and blurred as its blur filter blurs. For a lone opaque square box, that's the box offset and
filled with the color, which H145's blurred box already draws, under the box itself.

**Measurement.** Three rows were added: a box with a shadow of 6 pixels' blur in blue, one of 1
pixel in translucent red offset left, and one without blur. As largest difference and pixels
that differ:

| step | survey-drop-shadow | drop-shadow-large | drop-shadow-small | drop-shadow-sharp |
|---|---|---|---|---|
| before | 119, 2144 | not measured | not measured | not measured |
| the shadow sent as H145's blurred box | 1, 244 | 2, 4388 | 1, 163 | 0, 0 |

Every other row was unchanged. The blur's length is used as H145 uses a blur filter's, and the
differences left are of the size H145's Gaussian fit leaves on its rows.

**Formal check.**

- **Capture.** A box that H145 can blur, whose filter is one drop shadow instead, is sent as its
  shadow, then itself: a blurred box at the shadow's offset in its color, with the deviation H145
  derives from the shadow's blur, or a plain box when the shadow has no blur.
- **Wire.** Unchanged.
- **Renderer.** Unchanged; the shadow is drawn as any blurred box.
- **Not covered.** Drop shadows of anything but a lone opaque square box, several shadows, and a
  drop shadow combined with another filter.

**Change.**

- The capture shares H145's check for a box a filter can be drawn on, and sends drop shadows.
- A capture test checks a blurred and a sharp shadow and that a box with content gets none.
  Three comparison rows are added, two at baselines, and survey-drop-shadow's baseline drops.

**Result.** Confirmed within H145's Gaussian fit: the sharp shadow matches WebKit exactly, the
blurred ones within 2 levels.

**Concern for the next iteration.** Of H146's rows, side colors on rounded borders, blurred
inset shadows, text strokes and wavy underlines remain.

### H152: blurred inset shadows

**Hypothesis.** H146 found a blurred inset box shadow not drawn (survey-inset-shadow-blur, 174,
3264). WebKit draws one with `ShadowBlur::drawInsetShadow`, clipped to the padding box: the
area outside the hole, the padding box moved by the offset and shrunk by the spread, filled and
blurred as an outer shadow is (H114), masking the shadow's color. It tiles a blurred template
of the hole's edges when the template fits in the hole, and otherwise blurs a layer of the hole
grown by the blur's edge.

**Measurement.** Two rows were added: a translucent red shadow with an offset and a spread over
a light background, and a black one of 12 pixels' blur inside a bordered transparent box. As
largest difference and pixels that differ:

| step | survey-inset-shadow-blur | inset-shadow-blur-offset | inset-shadow-blur-border |
|---|---|---|---|
| before | 174, 3264 | not measured | not measured |
| a blurred layer, its color in the texture | 1, 1932 | 3, 3180 | 0, 0 |
| the color filled through the mask in the shader | 1, 1664 | 3, 3180 | 0, 0 |
| the template tiled where it fits | 1, 1652 | 3, 3184 | 0, 0 |
| the colored template composited as a layer | 3, 1964 | 3, 3209 | 0, 0 |

Every other row was unchanged. The bordered row's template doesn't fit its hole, and it matches
exactly. The others differ by a level, three in the translucent shadow's red, from one target
pixel to the next within a CSS pixel, where Core Graphics scales the CSS pixel template or layer
to the target. Compositing the colored template as a layer instead was worse. The rounding of
that scaled drawing stays unexplained, and filling through the mask is kept.

**Formal check.**

- **Capture.** An inset shadow with a blur, in a square padding box, is sent as a shadow item
  over the padding box with its color, blur, offset and spread, and marked inner. Inset shadows
  without blur are sent as before (H89).
- **Wire.** Version 15 keeps its number. A shadow's flag bit 6 means inner, decoded into the
  item's new `inner` field from the struct's padding.
- **Renderer.** An inner shadow's texture spans the padding box and holds its mask: full outside
  the hole grown by the blur's edge, and inside it the tiled template or the blurred layer, an
  inverted copy of the outer shadow's, whose center isn't drawn. A mask pipeline fills the
  item's color through it over the canvas pixel, as Core Graphics fills a path (H51).
- **Not covered.** Rounded padding boxes, shadows under a transform other than a translation
  and scale, and the scaled template's rounding.

**Change.**

- The capture sends blurred inset shadows; the wire carries the inner bit; the shadow
  rasterizer draws inner masks, tiled or from a layer, and the renderer fills them in a new
  mask pipeline.
- A wire test decodes the bit, a capture test checks a shadow's box and values, and a renderer
  test checks the fade inside the box. Two comparison rows are added, one at a baseline, and
  survey-inset-shadow-blur's baseline drops.

**Result.** Partly confirmed: a shadow whose template doesn't fit matches WebKit exactly, and
the others are within 3 levels.

**Concern for the next iteration.** Of H146's rows, side colors on rounded borders, text strokes
and wavy underlines remain, with the scaled template's rounding.

### H153: stroked text

**Hypothesis.** H146 found `-webkit-text-stroke` not drawn (survey-text-stroke, 255, 2538).
WebKit draws stroked text in Core Graphics' fill and stroke mode: the glyphs filled in the text
color, then stroked with the stroke's width in its color. So the line can be sent twice, filled
and then stroked, and the rasterizer can stroke glyphs as Core Graphics does.

**Measurement.** Two rows were added: white Times at 32 pixels with a red stroke of 2, and blue
Helvetica at 18 with a black stroke of a half pixel. As largest difference and pixels that
differ:

| step | survey-text-stroke | text-stroke-wide | text-stroke-thin |
|---|---|---|---|
| before | 255, 2538 | not measured | not measured |
| the line, then a stroked copy | 137, 461 | 2, 54 | 193, 1109 |
| the line filled without font smoothing | 64, 324 | 2, 54 | 150, 720 |
| both at their exact subpixel positions | 2, 38 | 2, 54 | 18, 444 |

Every other row was unchanged. Where a stroke's edge crossed a stem, WebKit's pixels showed the
stroke alone over the page, without the fill's color: its fill was thinner, and half a device
pixel off ours. Without font smoothing, which smoothing thickens by the color, and without
subpixel quantization, the fill lands where WebKit's does. Core Graphics' fill and stroke mode
seems to draw the glyphs' outlines as paths. In the thin row, a few levels remain where the
stroke's sides meet inside narrow stems.

**Formal check.**

- **Capture.** A text line whose element has a stroke width above 0 and up to 1000 pixels and an
  `rgb()` or `rgba()` stroke color is sent marked unsmoothed, then copied over it marked stroked,
  in the stroke's color, with the stroke's width. Inline `::after` text isn't sent after a
  stroked copy.
- **Wire.** Version 15 keeps its number. A text item's style gains bit 4, stroked, whose width
  follows the blur and is decoded into `shadow[1]` in (0, 1000], and bit 5, unsmoothed, decoded
  into the item's new `unsmoothed` field; a style above 63 is malformed.
- **Renderer.** A stroked or unsmoothed line is keyed by its stroke width and smoothing, kept off
  the atlas, and rasterized glyph by glyph without the raster cache and without subpixel
  quantization: a stroked one in Core Graphics' stroke mode with the width in CSS pixels, an
  unsmoothed one without font smoothing.
- **Not covered.** Stroke colors other than `rgb()` and `rgba()`, `-webkit-text-fill-color`,
  strokes on text shadows, decorations and generated text, and the stems of thin strokes.

**Change.**

- The capture sends stroked text as two lines, the wire carries both bits, and the text
  rasterizer strokes and unsmooths lines.
- A wire test decodes the bits and rejects bad widths and the next bit, a capture test checks
  the two lines, and a renderer test checks that a stroke reaches past the fill and that an
  unsmoothed line draws. Two comparison rows are added at baselines, and survey-text-stroke's baseline
  drops.

**Result.** Confirmed within a few levels: wide strokes and the system font's are within 2, and
a half-pixel stroke within 18 where its sides meet.

**Concern for the next iteration.** Of H146's rows, side colors on rounded borders and wavy
underlines remain, with the scaled inset shadow template's rounding.

### H154: rounded borders of four colors

**Hypothesis.** H146 found a rounded border's sides drawn in the top side's color
(survey-border-round-colors, 255, 1422). WebKit paints each side as the whole border ring
clipped to the side's polygon: the outer corners, and points on the corners' diagonals where
they meet the lines through the inner corners' tangent points, half the inner radius inside the
inner edges. Where neither neighbor shares its color, the clip is antialiased. With one width
the diagonals bisect the corners at 45°, so a pixel's coverage of a side is the ring's times its
area on the side's side of each diagonal.

**Measurement.** Two rows were added: a box wider than tall with a 7 pixel border and a radius
of 14, so that its bottom diagonals cross the top side, and a thin border of 2 with a radius of
6. As largest difference and pixels that differ:

| step | survey-border-round-colors | border-round-colors-wide | border-round-colors-thin |
|---|---|---|---|
| before | 255, 1422 | not measured | not measured |
| each side by the ring and its diagonals | 1, 1 | 140, 9 | 1, 1 |
| each polygon ending half the inner radius inside | 1, 1 | 1, 3 | 1, 1 |

Every other row was unchanged. Without the polygons' inner ends, the wide box's bottom sides
covered the middle of its top side, which WebKit's bottom polygon doesn't reach. The sides are
painted top, bottom, left and right, each through a coverage of the ring's 8 bits times the
diagonal area's.

**Formal check.**

- **Capture.** A border that H140 sends mitered may have rounded corners when all four take one
  circular radius in pixels and all four side colors differ; it is sent with that radius.
- **Wire.** Unchanged.
- **Renderer.** A mitered box with a radius, without a transform, fills each side's color, in
  WebKit's order, with the ring's coverage times the pixel's area past each of its corners'
  diagonals, where the pixel lies inside the side's polygon's inner end.
- **Not covered.** Rounded borders with sides of one color next to each other, whose clip WebKit
  doesn't antialias, elliptical or differing radii, borders of different widths, and transforms.

**Change.**

- The capture sends rounded borders of four colors mitered with their radius, and the box
  shader paints their sides through their polygons.
- A capture test checks which rounded borders are sent mitered, and a renderer test checks
  each side's color and a corner's diagonal. Two comparison rows are added at baselines, and
  survey-border-round-colors' baseline drops.

**Result.** Confirmed within a level at three pixels or fewer.

**Concern for the next iteration.** Of H146's rows, wavy underlines remain, with the scaled
inset shadow template's rounding and rounded borders whose neighboring sides share a color.

### H155: wavy underlines

**Hypothesis.** H146 found wavy underlines not drawn (survey-wavy-underline, 255, 686). WebKit's
`strokeWavyTextDecoration` strokes a path of cubic Béziers along the decoration rect's top, from
two steps before it to two after, each two steps long with control points the control distance
below and above the line. The step is the font size / 4.5 and the distance 1.5 / 16 of it, the
line moves half a pixel down for an odd thickness, and the stroke is as thick as the rect,
clipped to the rect grown by the distance above and below. Core Graphics can stroke that path
into a mask that the inset shadows' mask pipeline (H152) fills.

**Measurement.** The survey row's text has a descender, where the capture leaves underlines out
for skipped ink, so two rows without descenders were added: Helvetica at 20 pixels with the
automatic thickness, and Times at 32 with 3 pixels. As largest difference and pixels that
differ:

| step | wavy-underline-20 | wavy-underline-32 |
|---|---|---|
| on the solid underline's top, the automatic thickness unrounded | 255, 1631 | 255, 1780 |
| a CSS pixel lower, the thickness rounded up to device pixels | 123, 7 | 23, 17 |
| the clip's ends on the nearest target pixels | 1, 2 | 1, 5 |

Every other row was unchanged but text-stroke-wide, which moved from 2, 54 to 2, 56 when the
new rows above it moved it down the page. The rows' profiles across the line matched WebKit's
shape a CSS pixel too high at both sizes and thicknesses. The last column differed at each end
until the clip snapped to target pixels.

**Formal check.**

- **Capture.** A wavy underline, whose element has no other decoration line, is sent without a
  transform as a wave item: the solid underline's box moved down a CSS pixel, its thickness
  rounded up to device pixels, with the font size's step and control distance. Under a
  transform, or with skipped ink, it isn't sent; wavy overlines and line-throughs aren't either.
- **Wire.** Version 15 keeps its number. Kind 7, wave, carries its color, step and distance,
  decoded into `fill` and `shadow[0]` and `shadow[1]`; a step outside (0, 1000] or a distance
  outside [0, 1000] is malformed.
- **Renderer.** A wave under a translation and scale is drawn by Core Graphics into a mask over
  its clip in target pixels, cached with the shadows, and its color is filled through it by the
  mask pipeline.
- **Not covered.** Ink skipping, wavy overlines and line-throughs, and transforms.

**Change.**

- The capture sends wavy underlines as waves, the wire decodes kind 7, and the renderer strokes
  and fills them.
- A wire test decodes a wave and rejects bad values, a capture test checks a wave's values and
  that a wavy overline isn't sent, and a renderer test checks that the stroke stays within its
  clip. Two comparison rows are added at baselines, and text-stroke-wide's baseline moves.

**Result.** Confirmed within a level at five pixels or fewer.

**Concern for the next iteration.** H146's rows are all drawn but survey-wavy-underline, whose
descender leaves its line out, as for other underlines. The scaled inset shadow template's
rounding, rounded borders whose neighboring sides share a color, and ink skipping remain.

### H156: underlines skipping ink

**Hypothesis.** The capture leaves out an underline over text that may descend through it,
because WebKit skips the glyphs' ink there. WebKit's `findPathIntersections` walks each glyph
outline, treating every element as a straight line to its end point, and keeps the x range
where it crosses or lies between the underline's top and bottom. The ranges are dilated by the
underline's height, and the line is filled between them. The renderer has the glyph outlines
from its own layout of the text, so it can cut a marked underline into those parts.

**Measurement.** Two rows were added, Helvetica at 20 pixels with the automatic thickness and
Times at 24 with 2 pixels, with two Times probes that became rows: one without descenders and
one with the automatic thickness. As largest difference and pixels that differ:

| step | underline-skip-helvetica | underline-skip-times | underline-skip-times-thin |
|---|---|---|---|
| curves flattened, gaps cut, parts snapped as boxes | 168, 45 | 255, 468 | 255, 461 |
| decorations placed from the rounded raised ascent | 168, 45 | 171, 56 | 255, 45 |
| parts' ends left unsnapped | 110, 54 | 112, 60 | 130, 51 |
| each outline element taken as a straight line | 90, 45 | 112, 52 | 112, 42 |
| only the ends at gaps left unsnapped | 1, 42 | 1, 48 | 1, 36 |

The Times row without descenders, underline-times-plain, was 255, 454 until decorations were
placed from the rounded raised ascent, which `fontAscent` gives, and then matched exactly: the
unrounded ascent had placed Times underlines a device row high. Every other row was unchanged
but wavy-underline-20, which moved from 1, 2 to 1, 4 as the new rows moved it down the page,
and inset-shadow-blur-offset and text-stroke-wide, which moved within their baselines. The last
step's differences are a level at the gaps' edges. survey-wavy-underline is still undrawn.

**Formal check.**

- **Capture.** A solid underline without a transform over text that may descend is sent marked
  to skip ink, and placed from the rounded raised ascent, as all decorations now are. Other
  styles over such text, and underlines under a transform, are still left out.
- **Wire.** Version 15 keeps its number. A box's flag bit 5 decodes into the new `skipsInk`
  field, which takes a reserved byte of the item.
- **Renderer.** A marked box takes the first text item after it, lays it out at its baseline in
  target pixels, and finds the ink ranges of its glyph outlines between the box's top and
  bottom. It is cut into parts between the dilated ranges. A part's ends at gaps are filled by
  their area without snapping, and its other ends are snapped as a box's. Without a text item or
  ink, the box is drawn whole.
- **Not covered.** Overlines, which WebKit also cuts, wavy, dotted, dashed and double lines over
  such text, and transforms.

**Change.**

- The capture marks such underlines, the wire decodes the mark, and the renderer cuts them
  around the text's ink.
- A wire test decodes the mark, capture tests check which underlines are marked, and a
  renderer test checks the parts around two descenders. Three comparison rows are added at
  baselines, one exact row is added, and wavy-underline-20's baseline moves.

**Result.** Confirmed within a level at 48 pixels or fewer.

**Concern for the next iteration.** survey-wavy-underline needs a wave cut around ink, and
overlines over ascenders are still left out. The scaled inset shadow template's rounding and
rounded borders whose neighboring sides share a color remain.

### H157: wavy underlines over descenders

**Hypothesis.** survey-wavy-underline stayed undrawn after H155 (255, 686) because its text has
a descender, and the capture leaves out underlines that would skip ink. In WebKit's
`TextDecorationPainter::paintBackgroundDecorations`, a wavy underline goes straight to
`strokeWavyTextDecoration`; only the other styles take the branch that finds the glyphs'
intersections and skips them. A wavy underline over descenders is stroked whole, and the
glyphs, drawn after it, cover it where they cross. The capture can send it as any other wave.

**Measurement.** WebKit's survey image shows the wave unbroken except under the y's descender,
where the black glyph covers it. A row was added: Times at 24 pixels with the automatic
thickness over "Typography gap". As largest difference and pixels that differ:

| step | survey-wavy-underline | wavy-underline-descenders |
|---|---|---|
| left out over descenders | 255, 686 | not measured |
| sent whole | 0, 0 | 1, 3 |

Every other row was unchanged.

**Formal check.**

- **Capture.** A wavy underline without a transform is sent as a wave whether or not its text
  may descend through it. Wavy overlines and line-throughs, and transforms, are still left out.
- **Wire.** Unchanged.
- **Renderer.** Unchanged; the text item after the wave draws over it.
- **Not covered.** Dotted, dashed and double underlines over descenders, which WebKit draws
  through `drawLinesForText` with the skipped ranges, and WebKit's dilation of the minimum of
  the line's height and a fifth of the font's height, where H156 takes the line's height alone.

**Change.**

- The capture keeps wavy underlines over descenders.
- The capture test for waves checks a wavy underline over descenders. survey-wavy-underline's
  baseline is removed now that it matches exactly, and a comparison row is added at its
  baseline.

**Result.** Confirmed: the survey row matches exactly and the new row is a level off at three
pixels.

**Concern for the next iteration.** Every H146 survey row is now drawn. Dotted, dashed and
double underlines over descenders, the dilation's limit of a fifth of the font's height, the
scaled inset shadow template's rounding, and rounded borders whose neighboring sides share a
color remain.

### H158: skip ink's dilation and short parts

**Hypothesis.** H156 dilated each ink range by the underline's height and kept every part
between the gaps. WebKit's `paintBackgroundDecorations` dilates by the smaller of the underline
bounds' height and a fifth of the primary font's height, and `differenceWithDilation` drops
parts no longer than the dilation. The font's height is WebKit's ascent, which Times, Helvetica
and Courier raise by 15% of the ascent and descent rounded, plus its descent. These matter for
thick lines, where H156's rows, a pixel or two thick, didn't reach them.

**Measurement.** A row was added: Helvetica at 20 pixels over "gypsy jumpy" with a 6 pixel
underline. As largest difference and pixels that differ:

| step | underline-skip-thick |
|---|---|
| dilation capped at a fifth of the font's height | 169, 36 |
| parts no longer than the dilation dropped | 0, 0 |

With the cap alone, the line kept slivers two device pixels and one device pixel wide between
close descenders where WebKit draws none. Every other row was unchanged but
wavy-underline-descenders, which moved from 1, 3 to 0, 0 as the new row moved it down the page,
and inset-shadow-blur-offset, which moved within its baseline.

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** The ink ranges come with the font's height as WebKit computes it. The dilation
  is the smaller of the box's height and a fifth of that, and a part between gaps, or before the
  first or after the last, is drawn only when it is longer than the dilation. A gap starting at
  or past the line's end ends the cut, as in WebKit.
- **Not covered.** Fonts with a MATH table, whose ascent WebKit takes from OS/2, and fallback
  fonts, since the line's primary font gives the height.

**Change.**

- The renderer caps the dilation and drops short parts.
- A comparison row is added, matching exactly, and wavy-underline-descenders loses its baseline.

**Result.** Confirmed: the thick row matches exactly.

**Concern for the next iteration.** Dotted, dashed and double underlines over descenders, the
scaled inset shadow template's rounding, and rounded borders whose neighboring sides share a
color remain.

### H159: double underlines skipping ink

**Hypothesis.** The capture still leaves out double underlines over descenders. WebKit finds the
ink crossings with `computeUnderlineBoundsForText`, the first line's bounds alone, and
`computeRectsAndStrokeColorForLinesForText` fills the same segments for the second line two
thicknesses lower. Both lines can be sent marked, and the renderer can cut the second where it
cuts the first.

**Measurement.** A row was added: Helvetica at 20 pixels over "gypsy jumpy" with a double
underline. Before the change the capture left its lines out. With both lines sent and cut by
the first line's crossings, it was 1, 72 as largest difference and pixels that differ, a level
at the gaps' edges. Every other row was unchanged.

**Formal check.**

- **Capture.** A double underline without a transform over text that may descend is sent as two
  marked boxes.
- **Wire.** Unchanged.
- **Renderer.** A marked box followed directly by a marked box of the same size and map, lower
  down, is taken as a double underline: the crossings and dilation come from the first, and both
  are cut into the same parts.
- **Not covered.** Dotted and dashed underlines over descenders, whose dashes WebKit lays on a
  grid per segment, still left out.

**Change.**

- The capture marks both lines of such double underlines, and the renderer cuts them together.
- The capture test checks that both lines are marked, the renderer test that the second is cut
  as the first, and a comparison row is added at its baseline.

**Result.** Confirmed within a level.

**Concern for the next iteration.** Dotted and dashed underlines over descenders, the scaled
inset shadow template's rounding, and rounded borders whose neighboring sides share a color
remain.

### H160: dotted and dashed underlines skipping ink

**Hypothesis.** The capture still leaves out dotted and dashed underlines over descenders.
WebKit cuts them into the same parts as a solid line, and
`computeRectsAndStrokeColorForLinesForText` then lays each part's dashes on a grid of twice the
dash from the line's start. The first is cut by the part's offset into its period when that
offset is shorter than a dash, and the offset is otherwise added again, which carries the
first dash to the next period. The last is cut at the part's end when less than a dash remains.
The capture already sends the dashes on that grid, so the renderer can take the line and dash
from them.

**Measurement.** Two rows were added: Helvetica at 20 pixels over "gypsy jumpy" with a dotted
2 pixel underline, and Times at 24 over "Typography gap" with a dashed automatic one. Before
the change the capture left their lines out. As largest difference and pixels that differ:

| step | underline-skip-dotted | underline-skip-dashed |
|---|---|---|
| line ending at the last dash's end | 255, 28 | 1, 24 |
| last dash sent to the line's end | 1, 20 | 1, 24 |

The dotted line ended in the gap of its grid, past its last dash, so a part after the last
descender was shorter than the dilation and dropped where WebKit kept it with a cut dash.
Every other row was unchanged but those that move with the page within their baselines.

**Formal check.**

- **Capture.** Every dash of a dotted or dashed underline without a transform over text that may
  descend is sent marked, the last of several reaching the line's end.
- **Wire.** Unchanged.
- **Renderer.** Marked boxes of one row and height, each starting past the last, are taken as a
  dashed line from the first's start to the last's end, its dash the first's width. It is cut
  into parts as a solid line, then each part's dashes are laid out as WebKit lays them, with
  ends the part cuts unsnapped. Without a text item or ink, its dashes are laid over the whole
  line.
- **Not covered.** A dashed line of a single dash, sent unmarked when it is longer than a dash.

**Change.**

- The capture marks such dashes, and the renderer lays them out between the gaps.
- The capture test checks the marked dots, a renderer test checks the dashes laid in two
  parts, and two comparison rows are added at their baselines.

**Result.** Confirmed within a level.

**Concern for the next iteration.** Every underline style is now drawn over descenders. The
scaled inset shadow template's rounding and rounded borders whose neighboring sides share a
color remain.

### H161: rounded borders whose sides share a color

**Hypothesis.** H154 sent rounded borders with their sides' colors only when all four colors
differ, and others drew in the top side's color. WebKit's `clipBorderSidePolygon` clips each
side to the same quad either way, but without antialiasing at a corner where the neighboring
side matches in color and style, so a pixel there goes whole to the side its center lies on.
The shader can tell matching neighbors by their colors and take the diagonal's coverage as all
or nothing there. An inset or outset border, whose shaded colors match at two corners, is the
common case.

**Measurement.** Two rows were added at 7 and 5 pixels: a solid border with a blue top and
right and a green bottom and left, and an inset border of rgb(200, 120, 60). As largest
difference and pixels that differ:

| step | border-round-shared | border-round-inset |
|---|---|---|
| drawn in the top side's color | 140, 2304 | 84, 3208 |
| sides split, aliased where neighbors match | 1, 3 | 1, 1551 |
| lightened color in single precision | 1, 3 | 1, 1 |

The inset row's remaining pixels were its lightened sides, a level off in blue. WebKit's
`Color::lightened` scales the channels in single precision, where 60 / 200 of 255 is just under
76.5 and rounds down to 76, where the capture's double precision rounded up. Every other row was
unchanged but those that move with the page; wavy-underline-20 settled at 1, 2.

**Formal check.**

- **Capture.** A rounded border of one width and one circular radius under a translation is
  sent with its sides' colors whatever they are, unless all four are equal. Inset and outset
  sides are shaded in single precision.
- **Wire.** Unchanged.
- **Renderer.** At each corner of a rounded border, a side's diagonal coverage is its area when
  the neighbor differs in color and all or nothing by the pixel's center when it matches.
- **Not covered.** Neighbors equal in color but not in style, which WebKit doesn't join for
  groove and ridge, drawn solid here anyway.

**Change.**

- The capture sends rounded borders whose sides share colors and shades in single precision,
  and the shader aliases matching corners.
- Capture tests check that such borders are sent and an inset side's shade, a renderer test
  checks the joined and blended corners, and two comparison rows are added at their baselines.

**Result.** Confirmed within a level at three pixels or fewer.

**Concern for the next iteration.** The scaled inset shadow template's rounding remains, and
the H146 survey's rows are all drawn.

### H162: the blurred shadow template's rounding

**Hypothesis.** Blurred box shadows are a level off across their visible edges: shadow-spread
at 3, 1601 differs on alternating device pixels along its left and bottom edges and nowhere in
its center. The renderer draws WebKit's tiled template, colored, into a clear 8-bit texture and
composites that over the canvas, which rounds the resampled template before blending. WebKit
draws it straight over the page, where Core Graphics may resample and blend before rounding
once. The two roundings could differ on resampled pixels.

**Measurement.** An offline probe drew a colored 8-bit template scaled by two with the default
interpolation, once over an opaque white context and once into a clear context then composited
over white with 8-bit rounding. Across a 24-pixel ramp of alpha, the two matched exactly at
every pixel. Across shadow-spread's left edge, the alpha recovered from the green channel was:

| device pixel | 16 | 17 | 18 | 19 | 20 | 21 | 22 | 23 | 24 | 25 |
|---|---|---|---|---|---|---|---|---|---|---|
| renderer | 7.6 | 11.9 | 33.6 | 44.5 | 86.8 | 103.1 | 150.8 | 166.0 | 210.5 | 220.3 |
| WebKit | 7.6 | 13.0 | 33.6 | 43.4 | 86.8 | 102.0 | 151.9 | 166.0 | 209.4 | 221.4 |

Neither profile fits a two-times resampling of one template with weights of a quarter and
three quarters: the pixels left of them are nearly clear, which leaves the template's first
samples too small for the pairs that follow. The pixels pair up,
with a large step between pairs and a small one within them, and they differ by a level of
color within and across pairs alike.

**Formal check.** Not reached: no change was made.

**Change.** None; the record only.

**Result.** Refuted: compositing the resampled template in one step or two rounds alike, so the
residual lies in the template's values or in where Core Graphics samples it.

**Concern for the next iteration.** A probe should render the renderer's own template for
shadow-spread offline, sample it at the destination WebKit uses, and compare it with WebKit's
pixels, varying the template's blur and the pieces' phase. The one-digit Helvetica marker's
quarter pixel and thin stroked text remain.

### H163: the shadow template's interpolation

**Hypothesis.** After H162, the blurred shadows' residual lies in the template's values or in
how Core Graphics samples it. The renderer draws the template's pieces with the default
interpolation quality. WebKit draws its scratch buffer through `drawImageBuffer`, whose
interpolation may differ, and the alternating pattern along the edges fits a change of
resampling filter.

**Measurement.** The whole comparison ran with the shadow context's interpolation quality set
to low and then to high, against the default. Every row, among them shadow-spread at 3, 1601,
css-shadow at 2, 771 and drop-shadow-large at 2, 4388, was unchanged in both runs.

**Formal check.** Not reached: no change was kept.

**Change.** None; the record only.

**Result.** Refuted: the interpolation quality doesn't touch the residual, so Core Graphics
resamples these pieces alike at every quality, or the pieces aren't resampled where they
differ.

**Concern for the next iteration.** The template's values are left: an offline probe should
compare the renderer's blurred template with WebKit's `blurLayerImage` run on the same rectangle
at the same radius. The one-digit Helvetica marker's quarter pixel and thin stroked text remain.

### H164: the shadow template's resampling, offline

**Hypothesis.** H162 and H163 left the blurred shadows' residual in the template's values or in
where Core Graphics samples it. An offline probe can rebuild shadow-spread's left edge from
WebKit's source alone and vary one step at a time: `GraphicsContextCG` draws its own
`ShadowBlur` only into an unaccelerated context and otherwise sets a native Core Graphics
shadow, the scratch buffer is BGRA, and the page's backing store may hold more than 8 bits.

**Measurement.** Each probe drew the edge at twice its CSS size over white and read the green
channel across device pixels 15 to 27, against WebKit's 254, 248, 243, 224, 215, 175, 161, 115,
102, 62, 51, 32, 28:

| probe | pixels 15 to 27 |
|---|---|
| native shadow, `CGStyleCreateShadow2` at a radius of 8 | a smooth ramp twice as wide, no pairs |
| `ShadowBlur` template, RGBA template and destination | 254, 248, 244, 224, 214, 175, 160, 116, 102, 61, 52, 32, 28 |
| the same into a BGRA destination | 254, 247, 243, 223, 214, 174, 160, 115, 101, 61, 51, 31, 28 |
| the same into a half-float destination, before rounding | 254, 248.0, 243.7, 224.3, 214.4, 174.6, 160.5, 115.5, 101.4, 61.6, 51.7, 32.2, 27.8 |
| the template moved by up to a sixteenth of a CSS pixel | as the RGBA row |

The `ShadowBlur` probe in RGBA reproduces the renderer's row exactly, so the renderer's blur,
template and colors follow WebKit's source. The native shadow is refuted by its shape: WebKit's
pairs of device pixels show a template at CSS resolution scaled by two. Core Graphics scales it
with a kernel that isn't bilinear, the same at low, default and high quality and only nearest
at none, and it ignores phases up to a sixteenth of a CSS pixel. WebKit's odd pixels round
neither half-float value consistently: 243.7 to 243 and 214.4 to 215.

**Formal check.** Not reached: no change was made.

**Change.** None; the record only. The probes used Core Graphics' private shadow style offline
only.

**Result.** Refuted for each variant: none of the destination formats, the native shadow or the
phase reproduces WebKit's odd pixels.

**Concern for the next iteration.** WebKit draws the scratch buffer through `drawImageBuffer`,
which copies it to a native image; how that copy is drawn, for instance as a subimage of the
whole buffer, rounded up to 32 pixels, is the step left to probe. The one-digit Helvetica
marker's quarter pixel and thin stroked text remain.

### H165: a marker's box snapped to device pixels

**Hypothesis.** H149 left one- and three-digit decimal markers in Helvetica a quarter pixel right
of a line ending at the content edge, and two-digit ones exactly there. In WebKit's
`RenderListItem`, an outside marker is a block placed `-marker.logicalWidth()` from the line's
start, and its text is drawn from that block's start. If the block's width is its text's advance
snapped to device pixels, the text ends where the advance overshoots or falls short of the
snapped width. In Helvetica at 14 pixels the advance of "9. " is 15.57, of "10. " 23.35 and of
"100. " 31.14, which snap at two device pixels per CSS pixel to 15.5, 23.5 and 31: right by
0.07, left by 0.15 and right by 0.14, the pattern measured, by an amount the glyphs' subpixel
positions round to.

**Measurement.** As largest difference and pixels that differ:

| step | list-decimal-helvetica | survey-list-decimal |
|---|---|---|
| ending at the content edge, as H149 | 137, 167 | 0, 0 |
| starting the canvas width, snapped, before it, in the capture | 0, 0 | 128, 97 |
| starting the tabular advance, snapped, before it, in the renderer | 0, 0 | 0, 0 |

The canvas width is wrong for the system font, whose tabular "1" the canvas doesn't measure, so
the snap belongs in the renderer, which lays the tabular line out. Every other row was
unchanged.

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** A tabular line starts its advance, snapped to its raster's pixels, before the
  end the capture measured, rather than ending there.
- **Not covered.** Markers under a scale, whose raster pixels aren't the page's device pixels.

**Change.**

- The renderer snaps a tabular line's advance before placing it.
- A renderer test checks that a Helvetica marker ending at 40 is drawn as a line starting at
  24.5, and list-decimal-helvetica leaves the baselines.

**Result.** Confirmed: the Helvetica row matches exactly.

**Concern for the next iteration.** The blurred shadows' resampling residual and thin stroked
text remain.

### H166: the fill under a stroke, as one fill and stroke call

**Hypothesis.** H153 left thin stroked text 18 levels off over 444 pixels, where the stroke's
sides meet inside narrow stems. WebKit draws stroked text with one call to Core Graphics in its
fill and stroke mode, not a fill and then a stroke. An offline probe of blue Helvetica at 18
pixels under a black half-pixel stroke drew the glyphs filled, stroked and filled and stroked:
at one pixel the fill covered 209, the stroke 132 and the single call 248 of 255. Separate draws
give a pixel of (22, 22, 85), as ours is, and the single call (6, 6, 79), as WebKit's is. If
Core Graphics covers a pixel by the stroke and gives the fill only what fill and stroke together
cover beyond it, the fill under a stroke s, of the union u, is (u - s) / (1 - s), and that
reproduces WebKit's pixels within a level.

**Measurement.** As largest difference and pixels that differ:

| step | survey-text-stroke | text-stroke-wide | text-stroke-thin |
|---|---|---|---|
| a fill, then a stroke, as H153 | 2, 38 | 2, 56 | 18, 444 |
| the fill under the stroke, rounded to nearest | 1, 141 | 2, 54 | 1, 528 |
| the fill under the stroke, rounded up | 1, 119 | 2, 54 | 1, 244 |

Every other row was unchanged. Rounded to nearest, every remaining pixel was a level lighter
than WebKit's; rounded up, most of them match. What remains is one channel a level off, mostly
lighter, on stems and edges: the fill and the stroke are composited in two 8-bit steps, where
WebKit's single call composites them in one.

**Formal check.**

- **Capture.** A stroked line's unsmoothed fill carries the stroke's width too.
- **Wire.** Version 15 keeps its number. The fill sets the stroked bit and the unsmoothed bit,
  which the decoder already accepted together.
- **Renderer.** An unsmoothed line with a stroke width rasterizes each glyph in Core Graphics'
  stroke mode and in its fill and stroke mode, and keeps (u - s) / (1 - s) of each pixel,
  rounded up, and nothing where the stroke covers it whole. A stroked line without the unsmoothed
  mark is stroked as before.
- **Not covered.** Stroke colors with alpha, where the single call blends fill and stroke rather
  than painting one over the other.

**Change.**

- The capture sends the stroke's width on the fill, and its test expects it.
- The rasterizer draws the fill under a stroke as Core Graphics' single call does.
- text-stroke-thin's baseline falls to 1, 244 and survey-text-stroke's to 1, 119.

**Result.** Confirmed: the largest difference of thin and surveyed stroked text falls from 18
and 2 levels to 1. The survey's count rises, its two-level pixels traded for more one-level
ones.

**Concern for the next iteration.** The blurred shadows' resampling residual, and the one-level
compositing residual of stroked text, remain.

### H167: gradient stops' alpha in 8 bits

**Hypothesis.** H95 left a hard-stop gradient's translucent segment a level off at scattered
pixels, and H130 to H135 left translucent gradients a level off at thousands. In
css-gradient-stops the segment is rgba(0, 160, 0, 0.5) over rgb(255, 220, 0): WebKit's red was
127 everywhere and its green 190 or 191 in a 16-pixel pattern, about a third of them 191. That is
Core Graphics drawing an alpha of exactly 128 and a premultiplied green of 160 × 128 / 255 =
80.3, dithered, then compositing it. WebKit keeps an `rgba()` color in 8 bits per component, so
its 0.5 is 128 / 255. The renderer passed 0.5 to the shading, whose alpha of 127.5 Core Graphics
dithered instead. If gradient stops keep their alpha in 8 bits, the translucent rows match; and
if a hard-stop gradient with a translucent segment is sent as a gradient, Core Graphics dithers
it as WebKit's.

**Measurement.** As largest difference and pixels that differ:

| row | before | the segment as a gradient | alpha in 8 bits | both |
|---|---|---|---|---|
| css-gradient-stops | 1, 697 | 1, 1802 | 1, 697 | 0, 0 |
| gradient-conic-translucent | 1, 5329 | 1, 5329 | 0, 0 | 0, 0 |
| gradient-conic-translucent-rotate | 1, 3121 | 1, 3121 | 1, 1 | 1, 1 |
| gradient-translucent-scale | 1, 3780 | 1, 3780 | 0, 0 | 0, 0 |
| gradient-round-scale | 1, 3660 | 1, 3660 | 0, 0 | 0, 0 |
| gradient-round-scale-xy | 1, 3492 | 1, 3492 | 0, 0 | 0, 0 |

Every other row was unchanged. Sent as a gradient alone, the segment's 0.5 alpha dithered red
where WebKit dithers green, which made the row worse.

**Formal check.**

- **Capture.** A hard-stop linear gradient along an axis is sent as rectangles only when every
  segment is opaque or transparent. One with a translucent segment is left to the smooth
  gradient, which sends its stops as written.
- **Wire.** Unchanged; version 15 keeps its number.
- **Renderer.** A gradient's straight stop colors keep their alpha rounded to 8 bits. Opaque and
  transparent stops are unchanged. The color components are already 8-bit from the CSS.
- **Not covered.** Colors other than `rgb()` and `rgba()`, whose stops the capture doesn't send.

**Change.**

- The capture sends hard-stop gradients with a translucent segment as gradients, and a capture
  test checks one.
- The renderer rounds gradient stops' alpha to 8 bits, and a renderer test checks that half alpha
  is 128 of 255.
- css-gradient-stops, gradient-conic-translucent, gradient-translucent-scale,
  gradient-round-scale and gradient-round-scale-xy leave the baselines, and
  gradient-conic-translucent-rotate's falls to 1, 1.

**Result.** Confirmed: five rows match exactly, and about 20,000 differing pixels are gone.

**Concern for the next iteration.** Gradients under a border (gradient-border,
gradient-radial-border), dithered through a pattern, and the blurred shadows remain the largest
counts.

### H168: the bordered gradient's tile in other buffers

**Hypothesis.** H126 found that WebKit's dither inside a border doesn't come from where the tile
lies in a bitmap context. If WebKit fills the tile in another buffer, either in another color
space whose conversion to sRGB adds the noise, or at a higher depth that Core Graphics dithers
only as the tile is drawn into the 8-bit page, an offline fill in that buffer would reproduce
WebKit's pixels.

**Measurement.** Offline, gradient-border's tile of 128 × 56 device pixels was filled in each of
sRGB, Display P3, extended sRGB, linear sRGB, device RGB, generic linear RGB and ITU-R 709, in
8-bit RGBA, 8-bit BGRA and half float, and with the gradient in sRGB or the buffer's own space.
Each was then drawn into an sRGB bitmap. The half-float tiles were also drawn into 8-bit pages
of 256 × 128 to 1280 × 1024 at the box's place. Of WebKit's 7168 padding box pixels:

| tile | pixels that match | largest difference |
|---|---|---|
| the renderer | 728 | 2 |
| 8-bit sRGB, RGBA or BGRA | 671 | 3 |
| 8-bit Display P3 | 354 | 6 |
| half float, any space, or drawn into a page anywhere | 812 to 1092 | 2 (48 in generic RGB) |

Core Graphics didn't dither half-float tiles as they were drawn into 8-bit pages: the page's
size and the tile's place changed nothing. WebKit's pixels repeat every two device rows, the
strip one CSS pixel deep that H123 found, and are identical across runs. Their difference from
an undithered gradient is −2 to 2 in each channel, with no period along the strip up to 100
pixels.

**Formal check.** WebKit's dither is deterministic and confined to the strip, but no bitmap
Core Graphics makes reproduces it. That fits H126's conclusion: it comes from a rasterizer the
offline probes can't reach.

**Change.** None.

**Result.** Refuted. Neither the tile's color space, its depth nor its draw into the page gives
WebKit's dither.

**Concern for the next iteration.** Gradients under a border stay at their baselines. The
blurred shadows and the rotated rows (xf-emoji-rotate at 38 levels, the rotated borders at 4)
remain.

### H169: disc markers from the ascent in floats

**Hypothesis.** H144 left Helvetica, Times and system font discs at 21 pixels within a 64th of
a pixel of WebKit's, 7 to 11 levels off. An offline fit of Core Graphics ellipses to WebKit's
pixels, on a grid of a 256th of a CSS pixel, matched each disc within a level. Every left edge
lay on a whole pixel. The diameters held fractions of a 64th: Times's was 7.83203, a third of
an ascent of exactly 22 plus a half, where the capture's 64ths of a pixel gave 7.828125. If
WebKit computes the disc's diameter and top from the font's ascent in floats, as
`TextBoxPainter` in the WebKit source fills a `FloatRect` from `fontMetrics.ascent()`, the discs
would match.

**Measurement.** As largest difference and pixels that differ:

| step | list-disc-helvetica | list-disc-times | list-disc-sys-21 | survey-list-marker |
|---|---|---|---|---|
| in layout units, as H144 | 7, 27 | 10, 51 | 11, 53 | 0, 0 |
| diameter and offset in floats | 3, 25 | 0, 0 | 5, 48 | 1, 5 |
| the same in single precision | 3, 25 | 0, 0 | 5, 48 | 1, 5 |
| the ascent in 2048ths of the em | 3, 28 | 0, 0 | 4, 48 | 0, 0 |
| the top from the ascent unfloored | 0, 0 | 0, 0 | 7, 52 | 0, 0 |

Every other row was unchanged, text-stroke-wide moving between 54 and 56 as before. The system
font's ascent at 16 pixels is 1980 of its 2048 units to the em, exactly 15.46875, which the
canvas, measured at a thousand times the size, gave only to within a thousandth of a pixel.
Times, Helvetica and the system font all have 2048 units to the em, so a measured ratio within
the canvas's error of a 2048th is taken as that 2048th.

**Formal check.**

- **Capture.** A disc's diameter is (ascent × 2/3 + 1) / 2 and its top the baseline less the
  ascent plus 3 (ascent − ascent × 2/3) / 2, all in single precision, its left unchanged. The
  font's ascent and descent ratios, measured at a thousand times the size, are taken in 2048ths
  of the em when within 0.6 of a canvas pixel of one, and as measured otherwise. A raised font's
  unraised ascent is snapped before the raise is added.
- **Wire and renderer.** Unchanged.
- **Not covered.** The system font at 21 pixels, whose disc stays within a 64th of a pixel. The
  canvas measures the font at a size where the system font may take another optical size's
  metrics.

**Change.**

- The capture computes a disc from the ascent in floats, and font metrics in 2048ths of the em.
- The capture test checks a Helvetica disc's exact diameter.
- list-disc-helvetica and list-disc-times leave the baselines, and list-disc-sys-21's falls to
  7, 52.

**Result.** Confirmed for three of the four disc rows, which match exactly.

**Concern for the next iteration.** The system font's ascent at sizes where its optical size
changes, the blurred shadows and the rotated rows remain.

### H170: rotated boxes filled by Core Graphics

**Hypothesis.** H61 covers a rotated box by the exact area of each pixel inside it, which
missed Core Graphics' coverage by a level at a sixth of the edge pixels, and left xf-rotate-box
2 levels off at 188 pixels. If Core Graphics, filling the box through its map, reproduces
WebKit's pixels, drawing such boxes from a Core Graphics texture would match them.

**Measurement.** Offline, Core Graphics filled xf-rotate-box's 120 × 60 device pixel box,
rotated by 10 degrees, over white at centers on a grid of a 64th of a device pixel. At the
center (76, 56) it matched WebKit's pixels at all but 12, each a level lighter on the top edge.
Filling through the context's transform, through a transformed path, or in WebKit's order of
scale, place and rotation about the origin gave the same pixels, and moving or growing the top
edge by a 1024th of a pixel didn't remove the 12. Two models of Core Graphics' coverage were
then tried against its own alpha masks of four rotated rectangles: exact coverage along 4 to
256 subscanlines, quantized three ways, and a FreeType-style cell rasterizer in 24.8 fixed point.
Neither matched more than two thirds of the edge pixels at 3 and 10 degrees, so the coverage
isn't modeled; Core Graphics draws it.

In the renderer, a gradient texture under a rotation already covers the target pixels the box
touches and is filled through the item's map (H133). A plain box there now takes the same
texture, filled once with its color, without the gradient's clips. As largest difference and
pixels that differ:

| step | xf-rotate-box | xf-decorations-rotate | xf-clip-rotate |
|---|---|---|---|
| exact area, as H61 | 2, 188 | 8, 730 | 5, 185 |
| filled by Core Graphics, unsnapped | 1, 12 | 52, 59 | 5, 39 |
| its local box snapped to target pixels | 1, 12 | 1, 51 | 5, 39 |

Every other row was unchanged. Unsnapped, the rotated lines ran past WebKit's at their right
ends. The box shader snaps the local box to target pixels before the map, as WebKit snaps a
rectangle before filling it, and the texture now fills that box, keeping an underline part's
unsnapped ends at a gap (H156).

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** A box under a rotation or skew with no border, radius, corner radii, clip,
  opacity, blending or layer, whose fill is opaque, is drawn from a texture of the target pixels
  its rotated box touches. Core Graphics fills its local box, snapped to target pixels, through
  the item's map scaled to target pixels, and the texture is drawn on those pixels without the
  transform. Textures share the gradients' cache, keyed apart by a solid flag.
- **Not covered.** Rotated boxes with borders, corners, translucent fills or clips, which keep
  the shader's areas, and the dozen top-edge pixels WebKit covers a level more.
- **Cost.** Each rotated box takes a texture from the gradients' cache of 32, keyed by its
  geometry, so an animated rotation fills a new one each frame, as rotated gradients already do.

**Change.**

- The renderer fills plain rotated boxes with Core Graphics.
- The module test that compared a rotated box with Core Graphics within two levels now expects
  it exactly.
- xf-rotate-box's baseline falls to 1, 12, xf-decorations-rotate's to 1, 51 and
  xf-clip-rotate's to 5, 39.

**Result.** Confirmed. Rotated plain boxes and lines are within a level of WebKit, at about a
thousand fewer pixels.

**Concern for the next iteration.** Rotated borders and rounded boxes, which keep the shader's
areas at 3 to 4 levels, might take Core Graphics' coverage the same way.

### H171: rotated rounded boxes filled by Core Graphics

**Hypothesis.** H62 covers a rotated rounded box by its area with its arcs flattened into 32
segments, 3 levels from WebKit at 199 pixels of xf-rotate-round. H170 filled plain rotated
boxes with Core Graphics. If WebKit fills a rotated rounded box as Core Graphics fills its
rounded path through the map, the same texture with the path would match.

**Measurement.** The texture fills the box's rounded path, made in the item's units with its
radii kept in 64ths of a CSS pixel and shrunk to fit, as the box shader keeps them, and scaled
to the snapped local box on each axis. As largest difference and pixels that differ:

| row | the flattened area, as H62 | filled by Core Graphics |
|---|---|---|
| xf-rotate-round | 3, 199 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** A rotated or skewed box with no border, clip, opacity, blending or layer, and an
  opaque fill, square or rounded, is drawn from H170's texture. A rounded one fills
  `WebWidgetShadows.roundedPath` of its radii, or of its one radius on every corner, in the
  item's units, scaled to its snapped local box.
- **Not covered.** Rotated boxes with borders or translucent fills, which keep the shader's
  areas.

**Change.**

- The renderer fills plain rotated rounded boxes with Core Graphics.
- The module test that compared a rotated rounded box with Core Graphics within four levels now
  expects it exactly, and xf-rotate-round leaves the baselines.

**Result.** Confirmed: the rotated rounded box matches WebKit exactly.

**Concern for the next iteration.** Rotated borders, square and rounded, 3 to 4 levels off, and
rotated images.

### H172: rotated borders filled by Core Graphics

**Hypothesis.** H65 and H66 cover rotated borders by their sides' and rings' areas, 3 to 4
levels from WebKit at over 300 pixels in each of four rows. H170 and H171 matched plain rotated
boxes by letting Core Graphics fill them. Filling a bordered box's background and border the way
WebKit paints them, into the same texture, would match too.

**Measurement.** The texture fills the background, then a square border as its four sides (H63)
or as the even-odd ring (H64), and a rounded border as H66 describes: under an opaque border the
background's rounded path shrunk by a target pixel, keeping its radii, and the ring over it; a
translucent border with its unclipped background rectangle in a transparency layer clipped to
the rounded box. As largest difference and pixels that differ:

| step | xf-rotate-border | xf-rotate-border-translucent | xf-rotate-round-border | xf-rotate-round-border-translucent |
|---|---|---|---|---|
| areas, as H65 and H66 | 4, 331 | 3, 321 | 4, 343 | 4, 352 |
| square: four sides as one fill, or the ring | 35, 342 | 0, 0 | | |
| square: the ring for both | 35, 354 | 0, 0 | | |
| square: each side a fill of its own | 3, 331 | 0, 0 | | |
| rounded, as H66 | 3, 331 | 0, 0 | 1, 2 | 1, 1 |

The first attempt also took rotated boxes with transparent fills and no border, which some rows
use for other parts, and broke gradient-round-rotate (121 levels) and xf-img-round-rotate (100);
a transparent box is now taken only with a border. Every other row was unchanged.

An offline probe fitted eight ways of painting the opaque square border over WebKit's pixels.
Four sides filled as one path, or the ring, left 58 or more pixels at 34 levels where WebKit's
outer edge was darker. Each side filled on its own matched all but 15 pixels within 2 levels:
the background's and the sides' antialiased edges are composited one after another, and where
two sides overlap along the outer edge, twice. In the renderer the same layers are drawn into a
transparent 8-bit texture and composited onto the page once, which leaves the outer edge 1 to 3
levels lighter at 331 pixels.

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** H170's texture takes a rotated or skewed box with an opaque background, or a
  transparent one with a border, and a border of one color that isn't mitered, square or
  rounded, without a clip, opacity, blending or a layer. The border's width is snapped to target
  pixels as the box shader snaps it, and its color keeps its alpha in 8 bits.
- **Not covered.** Translucent backgrounds, mitered borders of several colors, and the opaque
  square border's compositing residual, which would need the layers composited onto the page one
  by one.

**Change.**

- The renderer fills rotated bordered boxes with Core Graphics.
- The module tests of rotated square and rounded borders tighten from four and five levels of
  Core Graphics to three and two.
- xf-rotate-border-translucent leaves the baselines, xf-rotate-border's falls to 3, 331, and the
  rounded rows' to 1, 2 and 1, 1.

**Result.** Confirmed for three of the four rows; the opaque square border is a level closer.

**Concern for the next iteration.** Rotated images (xf-img-round-rotate, 4 levels) and the
opaque square border's composite.

### H173: rotated images drawn by Core Graphics

**Hypothesis.** H67 ramps a rotated image's edges linearly over a target pixel and multiplies
them by its rounded clip's flattened area, 1 and 4 levels from WebKit at 83 and 228 pixels.
H170 to H172 matched rotated boxes and borders by letting Core Graphics fill them into a
texture. Drawing the decoded image through its map the same way would match too.

**Measurement.** The texture covers the target pixels the mapped image touches. Its context
takes the item's map times the scale, the image's local box snapped to target pixels as WebKit
snaps it, high-quality interpolation, and, for a rounded image, a clip to its rounded box with
the radius scaled as the box was. As largest difference and pixels that differ:

| step | xf-img-rotate | xf-img-round-rotate |
|---|---|---|
| ramps and areas, as H67 | 1, 83 | 4, 228 |
| square image also clipped to its box | 55, 398 | 0, 0 |
| square image unclipped | 1, 1 | 0, 0 |

Clipping a square image to its own box antialiased the clip's edge under the image's own,
darkening the edge twice; without the clip the image's edge is Core Graphics' interpolated one,
as WebKit's. Every other row was unchanged.

**Formal check.**

- **Capture and wire.** Unchanged.
- **Renderer.** A rotated or skewed image without a border, clip, opacity, blending or corners
  of several radii is drawn from a texture the resampler caches by texture, box, radius and scale,
  sharing the 32 entries' clearing rule of H47's copies; others keep H67.
- **Not covered.** Rotated images with a border, clip or opacity, and the 8-bit composite of the
  texture onto the page, which leaves xf-img-rotate a level off at a pixel.

**Change.**

- The renderer draws rotated images with Core Graphics.
- The module test of rotated images tightens from four levels of Core Graphics to one.
- xf-img-round-rotate leaves the baselines and xf-img-rotate's falls to 1, 1.

**Result.** Confirmed.

**Concern for the next iteration.** The opaque square border's composite (H172) and the
remaining outline rows under a scale.

### H174: a third survey of common CSS

**Hypothesis.** H146's nine rows are drawn now (H147 to H173), and the remaining differences are
a few levels wide or were refuted as sharp edges. More common CSS that no row draws may hide
larger gaps: filters other than blur, other blend modes, background images, `object-fit`, small
capitals, square markers, colored decorations, groove borders, outline offsets, masks, inline
SVG and vertical text.

**Measurement.** Twelve rows were added. As largest difference and pixels that differ:

| row | CSS | result |
|---|---|---|
| survey-filter-grayscale | `filter: grayscale(1)` on an orange box | 153, 3200 |
| survey-blend-screen | `mix-blend-mode: screen` over blue | 160, 3200 |
| survey-background-image | `background: url(…) 0 0/20px 15px` | 215, 7200 |
| survey-object-fit | `object-fit: cover` on an image | 0, 0 |
| survey-small-caps | `font-variant: small-caps` | 255, 1723 |
| survey-list-square | `list-style-type: square` | 255, 144 |
| survey-decoration-color | `text-decoration: underline 3px` in red | 0, 0 |
| survey-border-groove | `border: 4px groove` | 84, 2176 |
| survey-mask-gradient | `mask-image: linear-gradient(…)` | 254, 7200 |
| survey-svg-circle | an inline `svg` circle | 255, 3347 |
| survey-vertical-text | `writing-mode: vertical-rl` | 255, 1614 |
| survey-outline-offset | `outline-offset: 3px` | 0, 0 |

Every other row was unchanged, but for the wavy underlines and inset-shadow-blur-offset moving
within their baselines.

**Formal check.**

- **Already drawn.** Object fitting, decoration colors and thicknesses, and outline offsets
  match exactly.
- **Boxes.** The grayscale filter and the screen blend are drawn as the plain box, and a groove
  border in its color, as H146 found for inset borders before H147. A background image and a
  masked box aren't drawn, or not as tiles and ramps.
- **Text and markers.** Small capitals and vertical text leave the typeset path, and their
  glyphs are not where WebKit draws them; a square marker is not drawn.
- **Replaced content.** Inline SVG is skipped like other replaced content.

**Change.** The yardstick gains the twelve rows, nine at the baselines above. No other code
changed.

**Result.** Confirmed for nine of the twelve features.

**Concern for the next iteration.** The cheapest are one formula or one marker away: groove and
ridge borders from H147's shading, the grayscale filter and the screen blend as color formulas
like H150's multiply, and square markers from H144's disc. Background images and masks need a
tiled or masked image item; SVG, small capitals and vertical text are larger.

### H175: groove and ridge borders as two seamed halves

**Hypothesis.** H174 found a groove border drawn in its color, 84 levels from WebKit. WebKit's
`drawLineForBoxSide` paints a groove side as two quads, its outer half shaded as an inset side
and its inner half as an outset one, and a ridge the other way round. H147's shading, sent as
two mitered borders, would match.

**Measurement.** As largest difference and pixels that differ:

| step | survey-border-groove | border-ridge (new) |
|---|---|---|
| solid, as before | 84, 2176 | |
| the full border, then its inner half over it | 63, 24 | 56, 30 |
| the outer and inner halves, seamed at every corner | 0, 0 | 0, 0 |

The second step left only the corners' diagonals. WebKit's diagonals were lighter there even
where both sides share a color: each half of each side is its own quad, antialiased along its
diagonals, so every corner pixel on a diagonal is two half-covered sides over the background,
and the halves don't overlap. The outer half is as deep as half the width rounded up to device
pixels (`ceilToDevicePixel` of the midpoint). Every other row was unchanged.

**Formal check.**

- **Capture.** A square, opaque groove or ridge border of one width under a translation is sent
  as two mitered boxes with side colors: the background and the outer half, then a transparent
  box inset by the outer half's depth, carrying the rest. Both are marked seamed.
- **Wire.** Flag bit 7, conic for a gradient, marks a seamed box; the version stays 15. Items gain
  a `seamed` byte, in the C struct and the shader's alike, and three reserved bytes after it:
  left as tail padding, they made unchanged items compare unequal by their bytes, and the
  damage test drew in full frames it should have drawn in part, until they were named.
- **Renderer.** A seamed mitered border keeps the seam where neighbors share a color, as a double
  border's rings already do (H120).
- **Not covered.** Rounded groove and ridge borders, translucent ones, and ones of several widths
  or colors.

**Change.**

- The capture sends groove and ridge borders as two seamed halves, and the renderer seams them.
- A capture test checks both halves' colors, boxes and seams.
- survey-border-groove leaves the baselines, and the yardstick gains border-ridge, exact.

**Result.** Confirmed.

**Concern for the next iteration.** The other one-formula features of H174: the grayscale
filter, the screen blend and square list markers.

### H176: square list markers

**Hypothesis.** H174 found a square list marker not drawn (survey-list-square, 255, 144). WebKit
fills a square marker's rectangle where it fills a disc's ellipse, so H144's disc, sent as a unit
square instead of a unit circle under the same map, would match.

**Measurement.** As largest difference and pixels that differ:

| step | survey-list-square |
|---|---|
| not drawn | 255, 144 |
| the disc's rectangle as a unit square under its map | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** A list item with an outside square marker passes the disc's conditions and sends
  the disc's box with no radius.
- **Wire and renderer.** Unchanged.
- **Not covered.** Circle markers, which WebKit strokes, and the disc's other limits.

**Change.**

- The capture sends square list markers.
- The disc marker's capture test also checks a square marker, and survey-list-square leaves the
  baselines.

**Result.** Confirmed.

**Concern for the next iteration.** The screen blend, one formula like H150's multiply, and the
grayscale filter, whose gray (153 for rgb(255, 140, 0)) fits neither the sRGB nor the linear
luminance formula.

### H177: boxes blending by screening

**Hypothesis.** H174 found a screened box drawn as a plain one (survey-blend-screen, 160,
3200). WebKit's pixel there, rgb(255, 167, 160) for rgb(255, 140, 0) over rgb(0, 60, 160), is the
sRGB screen formula, the two colors added less their product. H150's multiplied box, given a
mode, would match.

**Measurement.** As largest difference and pixels that differ:

| step | survey-blend-screen |
|---|---|
| drawn as a plain box | 160, 3200 |
| screened in 8-bit steps | 0, 0 |

Every other row was unchanged, the multiplied ones among them.

**Formal check.**

- **Capture.** A lone opaque box under `screen` passes H150's conditions and is sent with blend
  mode 2; `multiply` sends 1.
- **Wire.** A box's flag bit 6 now says that a byte naming its blend mode follows its border's
  colors, 1 multiply and 2 screen; any other mode is refused. The version stays 15.
- **Renderer.** A screened opaque fill takes the fill plus the premultiplied color under it, less
  their product, rounded to 8 bits, before it is composited like any fill.
- **Not covered.** Other blend modes, and blending boxes with borders, content or opacity.

**Change.**

- The capture sends screened boxes, the wire names a box's blend mode, and the shader screens.
- The wire, capture and renderer tests check screening; survey-blend-screen leaves the
  baselines.

**Result.** Confirmed.

**Concern for the next iteration.** The grayscale filter's gray, and the larger survey rows:
background images and masks.

### H178: grayscale filters as WebKit's 8-bit matrix

**Hypothesis.** H174 found a box under `filter: grayscale(1)` drawn unfiltered (153, 3200).
WebKit's gray, 153 for rgb(255, 140, 0), fits neither the sRGB luminance (154.3) nor the linear
one (169.8). WebKit's software applier runs `vImageMatrixMultiply_ARGB8888` with the matrix in
256ths. Reading its weights from boxes of pure colors would give the exact rule, and a lone box
can then be sent in its filtered color.

**Measurement.** Five rows were added. WebKit's colors were:

| row | box | WebKit | sRGB matrix |
|---|---|---|---|
| grayscale-red | rgb(255, 0, 0) | 53 | 54.2 |
| grayscale-green | rgb(0, 255, 0) | 182 | 182.4 |
| grayscale-blue | rgb(0, 0, 255) | 17 | 18.4 |
| grayscale-mid | rgb(100, 100, 100) | 99 | 100 |
| grayscale-half | rgb(255, 140, 0) at 0.5 | 204, 146, 76 | 204.7, 147.2, 77.2 |

Each entry floored to a 256th (54, 183, 18 at full strength) and the sum floored after dividing
by 256 reproduce all of them. The source rounds the entries with `roundf`, which gives 220 for
the half's 219.55 and predicts 147 and 77 for its green and blue; WebKit's 146 and 76 need the
floor. As largest difference and pixels that differ:

| row | unfiltered | filtered color sent |
|---|---|---|
| survey-filter-grayscale | 153, 3200 | 0, 0 |
| grayscale-red | 202, 3200 | 0, 0 |
| grayscale-green | 182, 3200 | 0, 0 |
| grayscale-blue | 238, 3200 | 0, 0 |
| grayscale-mid | 1, 3200 | 0, 0 |
| grayscale-half | 76, 3200 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** A lone box of an opaque color, without a border, a shadow, opacity, blending or
  content, under a single `grayscale()` filter, is sent in the color the matrix gives, computed
  in single precision with WebKit's constants.
- **Wire and renderer.** Unchanged.
- **Not covered.** Other color filters (sepia, saturate, hue-rotate, invert, brightness,
  contrast), filter lists, and filtered boxes with borders or content, whose antialiased edges
  and glyphs the matrix would also change.

**Change.**

- The capture sends a lone box under a grayscale filter in its filtered color.
- A capture test checks full and half strength and a box with content; the yardstick gains the
  five rows, and survey-filter-grayscale leaves the baselines.

**Result.** Confirmed. Where `roundf` and the floor disagree, WebKit's pixels follow the floor;
why is not settled, but the rule holds for every row.

**Concern for the next iteration.** The other color matrix filters may follow the same rule; the
larger survey rows are background images and masks.

### H179: the other color filters through one matrix rule

**Hypothesis.** H178's rule, the matrix in 256ths floored, matched every grayscale row. WebKit
builds sepia, saturate, hue-rotate, invert, brightness and contrast as color matrices too, the
last three with intercepts. One rule may cover them all.

**Measurement.** Six rows were added, each a box of rgb(255, 140, 0) under one filter. WebKit's
colors against WebKit's matrices in floats, and against H178's rule:

| row | filter | WebKit | floats | H178's rule |
|---|---|---|---|---|
| filter-sepia | `sepia(1)` | 206, 184, 143 | 207.9, 185.0, 144.1 | 206, 184, 143 |
| filter-saturate | `saturate(0.3)` | 183, 149, 107 | 184.6, 150.1, 108.1 | 183, 149, 107 |
| filter-hue-rotate | `hue-rotate(90deg)` | 0, 209, 54 | 0, 210.5, 53.8 | 0, 209, 53 |
| filter-invert | `invert(1)` | 0, 115, 255 | 0, 115, 255 | 0, 115, 255 |
| filter-brightness | `brightness(0.5)` | 127, 70, 0 | 127.5, 70, 0 | 127, 70, 0 |
| filter-contrast | `contrast(0.5)` | 191, 134, 64 | 191.3, 133.8, 63.8 | 191, 133, 63 |

Hue-rotate's blue matches when its negative entries are truncated toward zero rather than
floored (−54.02 to −54, not −55), and contrast's when its intercept, 63.75, is rounded to 64
before it is added. With both, every row matched exactly, as did H178's six:

| row | not filtered | the rule |
|---|---|---|
| filter-sepia | 143, 3200 | 0, 0 |
| filter-saturate | 107, 3200 | 0, 0 |
| filter-hue-rotate | 255, 3200 | 0, 0 |
| filter-invert | 255, 3200 | 0, 0 |
| filter-brightness | 128, 3200 | 0, 0 |
| filter-contrast | 64, 3200 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** H178's conditions now take any one of the seven functions. The matrix is built
  in single precision with WebKit's constants, each entry truncated toward zero to a 256th, the
  8-bit color's weighted sum floored after dividing by 256, and the intercept times 255 rounded
  and added, the result clamped.
- **Wire and renderer.** Unchanged.
- **Not covered.** Filter lists, `opacity()`, `drop-shadow()` with another function, and filtered
  boxes with borders or content. The rounded intercept rests on one row.

**Change.**

- The capture sends a lone box under any of the seven color filters in its filtered color.
- The capture test also checks hue-rotate and contrast, and the yardstick gains the six rows,
  exact.

**Result.** Confirmed: one rule reproduces WebKit for the twelve filtered rows.

**Concern for the next iteration.** Filter lists, which may apply each function to an 8-bit
result in turn, and the larger survey rows: background images and masks.

### H180: color filter lists, and intercepts in single precision

**Hypothesis.** WebKit applies a filter list's functions one after another, each to the 8-bit
result of the one before, so H179's rule applied in turn would match lists.

**Measurement.** Three list rows were added over rgb(255, 140, 0). Applied in turn,
`grayscale(0.5) sepia(0.5)` and `invert(1) hue-rotate(45deg)` matched exactly, and
`brightness(0.8) contrast(1.2)` was a level off: WebKit's 218, 108, 0 against 217, 107, 0, where
the contrast's intercept, −25.5, had been rounded to −26. Rounding intercepts up instead fixed
that row, and a fourth row, `contrast(0.3)`, refuted it: WebKit's 166, 131, 89 is neither the
rule with the intercept rounded up, 165, 131, 90, nor rounded, 165, 130, 89.

WebKit's software applier explains it: `vImageMatrixMultiply_ARGB8888` takes no intercepts, so
a matrix with any falls back to single-precision arithmetic, each result stored in a clamped
byte, rounded to the nearest, halves to even. Contrast and invert take that path; the other
five functions take vImage. With it, as largest difference and pixels that differ:

| row | not filtered | in turn, H179's rule | in turn, intercepts in floats |
|---|---|---|---|
| filter-list-gray-sepia | | 0, 0 | 0, 0 |
| filter-list-invert-hue | | 0, 0 | 0, 0 |
| filter-list-bright-contrast | | 1, 3200 | 0, 0 |
| filter-contrast-low | | 1, 3200 (intercept up) | 0, 0 |
| filter-contrast | 64, 3200 | 0, 0 | 0, 0 |

Every other row was unchanged, but for the wavy underlines, which moved as they have from run to
run: wavy-underline-20 between 1 and 4 pixels and wavy-underline-descenders between none and 3,
a level off each.

**Formal check.**

- **Capture.** The filter may be a list of the seven functions. Each is applied in turn: a matrix
  without intercepts by H178's integer rule, one with intercepts in single precision, rounded
  halves to even and clamped.
- **Wire and renderer.** Unchanged.
- **Not covered.** Lists with other functions, and filtered boxes with borders or content.

**Change.**

- The capture applies filter lists in turn and computes contrast and invert in floats.
- The yardstick gains the four rows, exact. wavy-underline-20's baseline widens to 1, 4 and
  wavy-underline-descenders gains one of 1, 3, the most each has moved.

**Result.** Confirmed. The vImage path's entries still fit truncation rather than the source's
`roundf`.

**Concern for the next iteration.** Background images and masks, the largest survey rows left.

### H181: background images as tiles

**Hypothesis.** H174 found a `url()` background image not drawn (survey-background-image, 215,
7200). Repeated at a size in pixels, its tiles are images at known places, so the capture can
send each as an image item.

**Measurement.** Two rows of a 4×4 checkered image were added, tiled at 16 pixels over 64 × 32
and at 6 × 5 over 60 × 30. As largest difference and pixels that differ:

| row | not drawn | tiles as image items |
|---|---|---|
| survey-background-image | 215, 7200 | 0, 0 |
| background-checker | | 2, 2296 |
| background-checker-small | | 1, 1800 |

Every other row was unchanged. The solid image matches exactly. The checkered ones differ only
on the pixels where a tile's colors meet, inside tiles and at their joins alike, by a level or
two: the tiles are where WebKit puts them, and only their resampling differs. WebKit fills a
repeated background through a pattern of the image, which Core Graphics resamples otherwise than
the image drawn on its own that the renderer copies (H47).

**Formal check.**

- **Capture.** A box whose background is one `url()` image, repeated at a size in pixels from
  the padding box's corner, scrolling, clipped to the border box, with square corners and no
  border, whose width and height are whole numbers of tiles, at most 256, sends each tile as an
  image item after its background color, row by row.
- **Wire and renderer.** Unchanged.
- **Not covered.** Tiles a box cuts, other positions and sizes, `no-repeat`, `cover` and
  `contain`, several images, bordered or rounded boxes, and the pattern's resampling.

**Change.**

- The capture sends repeated background images as tiles.
- A capture test checks the tiles sent and a box they don't cover exactly; the yardstick gains
  the two rows at the baselines above, and survey-background-image leaves the baselines.

**Result.** Confirmed for placement. The resampling is two levels off where colors meet.

**Concern for the next iteration.** How Core Graphics resamples a pattern's tiles, probed
offline against background-checker's pixels, and tiles a box cuts.

### H182: a repeated background's resampling, offline

**Hypothesis.** H181's checkered tiles are a level or two from WebKit only where their colors
meet. WebKit fills a repeated background through a pattern, which Core Graphics may resample
otherwise than an image drawn on its own.

**Measurement.** An offline probe drew background-checker's 4 × 4 image over its 128 × 64 device
pixels and compared every pixel with WebKit's, as largest difference and pixels that differ:

| probe | result |
|---|---|
| each tile drawn as an image, at default, low, medium or high quality | 2, 2296 |
| the image tiled by Core Graphics, `draw(_:in:byTiling:)`, at each quality | 2, 2296 |
| without interpolation | 108, 3192 |
| the image in BGRA | 2, 2296 |
| the tiles moved by an eighth to a half of a device pixel | 65 to 164, 3336 or more |
| drawn into Display P3, then into sRGB | 31, 5696 |
| drawn in 16 bits per channel, rounded to 8 | 1, 1992 |
| drawn in 16 bits per channel, floored to 8 | 1, 1056 |

The renderer's pixels equal the first four probes'. Tiling, quality and channel order change
nothing, and the tiles sit where WebKit's do. Where WebKit differs, its value is a level or two
below Core Graphics' 8-bit result, and resampling in 16 bits then flooring comes nearest without
matching.

**Formal check.** Not reached: no change was made.

**Change.** None; the record only.

**Result.** Refuted for patterns, quality, channel order, phase and color space. The residual is
how WebKit's pattern rounds its resampled values, which none of the probes reproduces.

**Concern for the next iteration.** Gradient masks, the largest survey row left after background
images, and tiles a box cuts.

### H183: gradient masks as gradients of the box's color

**Hypothesis.** H174 found a box under a gradient mask drawn unmasked (survey-mask-gradient,
254, 7200). A solid box masked by a linear gradient is the gradient of the box's color whose
stops carry the mask's alphas, which H113's gradients already draw, so the capture can send it as
one.

**Measurement.** A row was added: a red box masked by a vertical gradient of three translucent
stops. As largest difference and pixels that differ:

| row | drawn unmasked | as a gradient of its color |
|---|---|---|
| survey-mask-gradient | 254, 7200 | 0, 0 |
| mask-gradient-vertical | | 1, 3555 |

Every other row was unchanged. The horizontal mask from black to transparent matches exactly.
The vertical one with translucent stops is a level off on about every other pixel, above and
below alike. A likely cause, not yet checked, is that WebKit draws the box and then multiplies
it by an 8-bit mask of the gradient's alphas, rounding twice where the renderer interpolates the
premultiplied color once.

**Formal check.**

- **Capture.** A lone box of an opaque color with square corners, no border, background image,
  shadow, filter, blending, children, text or generated content, whose mask is one
  `linear-gradient()` of `rgb()` and `rgba()` stops sized, placed, repeated, clipped and composited
  by default, is sent as a gradient item over the box in place of the box: each stop's color is
  replaced by the box's color at the stop's alpha, and the line and offsets are the mask's, worked
  out as a background gradient's are.
- **Wire and renderer.** Unchanged.
- **Not covered.** Radial, conic and repeating masks, image masks, sized or placed masks, masks
  over borders, rounded corners, text or children, and the rounding of WebKit's 8-bit mask.

**Change.**

- The capture sends a box under a linear gradient mask as the gradient of its color.
- A capture test checks the stops sent and that no box is drawn under them; the yardstick gains
  mask-gradient-vertical at the baseline above, and survey-mask-gradient leaves the baselines.

**Result.** Confirmed. Where the mask's stops are translucent, the result is a level off, likely from the mask's own rounding.

**Concern for the next iteration.** Tiles a box cuts, or the survey's small caps, SVG circle and
vertical text.

### H184: filled SVG circles as round boxes

**Hypothesis.** H174 found an SVG circle not drawn (survey-svg-circle, 255, 3347). A circle
filled with one color is a square box whose radius is half its side, which the renderer fills
with Core Graphics coverage as WebKit fills its rounded boxes (H49), so the capture can send it as
one.

**Measurement.** A row was added: two circles, one of radius 7 centered on half a pixel and one of
radius 9.5. As largest difference and pixels that differ:

| row | not drawn | as round boxes |
|---|---|---|
| survey-svg-circle | 255, 3347 | 255, 23 |
| svg-circle-small | | 0, 0 |

Every other row was unchanged. Both circles match exactly, at whole and half pixels alike. The
23 pixels left in survey-svg-circle lie on its band's last two device rows and are not the
circle's: they are the tops of survey-vertical-text's glyphs below it, which LDTX draws across
instead of down, so they reach up into the band where WebKit draws nothing.

**Formal check.**

- **Capture.** A `<circle>` whose computed fill is an opaque `rgb()` color at full fill opacity,
  without a stroke, and with no transform, filter, clip path or mask, and no `transform`
  attribute, on it or on the SVG elements up to its `<svg>`, which has no `viewBox`, is sent as a
  box over its bounding box with its radius as the corner radius, and no border. Other SVG
  elements are sent as before.
- **Wire and renderer.** Unchanged.
- **Not covered.** Strokes, view boxes and transforms, ellipses, rectangles and paths, gradient
  and translucent fills, and SVG text.

**Change.**

- The capture sends filled SVG circles as round boxes.
- A capture test checks the box sent and that a stroked circle and one under a view box are not;
  the yardstick gains svg-circle-small, which matches, and survey-svg-circle's baseline drops to
  the bleed above.

**Result.** Confirmed: filled circles match WebKit exactly.

**Concern for the next iteration.** Vertical text, which also spills into the band above it, or
SVG rectangles and ellipses by the same route.

### H185: filled SVG rectangles as boxes

**Hypothesis.** H184's route serves SVG rectangles too: a filled `<rect>` whose corners are
circular is a box with that radius.

**Measurement.** A row was added: a square rectangle at whole pixels, one rounded by 5 at a half
pixel across and a quarter pixel down, and one whose `ry` alone rounds it to a circle. As largest
difference and pixels that differ:

| row | as boxes |
|---|---|
| svg-rect | 128, 121 |

Every other row was unchanged. The rectangles at whole pixels match exactly, and so does the
rounded one across, where its half CSS pixel is a whole device pixel. Its top and bottom, a
quarter CSS pixel off the grid, are not: WebKit antialiases the half device pixel row at each,
where the renderer snaps the box to whole target pixels as it does a CSS box (H52). WebKit snaps
CSS boxes but fills SVG shapes at their exact geometry. H184's circles matched only because their
edges fall on whole device pixels.

**Formal check.**

- **Capture.** A `<rect>` under H184's conditions is sent as a box over its bounding box. Its
  corner radius is `rx` or `ry`, either standing for both when the other is `auto`, each clamped
  to half its side; a rectangle whose radii differ once clamped is not sent.
- **Wire and renderer.** Unchanged.
- **Not covered.** Elliptical corners, and fractional edges, which the renderer snaps.

**Change.**

- The capture sends filled SVG rectangles as boxes.
- A capture test checks the boxes and radii sent and that elliptical corners are not; the
  yardstick gains svg-rect at the baseline above.

**Result.** Confirmed on whole device pixels. Off them, the edges are snapped where WebKit
antialiases.

**Concern for the next iteration.** Boxes that are not snapped: SVG shapes need their exact
edges covered, as the renderer covers transformed boxes.

### H186: SVG shapes placed by a translation, unsnapped

**Hypothesis.** H185's rectangles are snapped to whole target pixels where WebKit antialiases
their fractional edges. The renderer snaps only boxes without a transform; under one, it covers
the box's exact edges (H58). An untransformed SVG shape sent at the origin of a translation to its
place would be drawn unsnapped.

**Measurement.** As largest difference and pixels that differ:

| row | snapped | placed by a translation |
|---|---|---|
| svg-rect | 128, 121 | 1, 1 |
| svg-circle-small | 0, 0 | 0, 0 |
| survey-svg-circle | 255, 23 | 255, 23 |

Every other row was unchanged. The rectangle a quarter pixel off the grid now has WebKit's half
covered rows, and one pixel of its corner is a level off. A first run drew no shape at all: the
capture's overflow clips (H96) drop an item outside them in the record's coordinates, and the
shape's box, at the origin of its own map, was outside the SVG's.

**Formal check.**

- **Capture.** An SVG shape under H184 and H185's conditions whose map is the identity is sent
  with a translation to its bounding box's corner as its map, at 0, 0. The overflow clips drop or
  cut only items under their record's own map. Others, such as these shapes, carry the clip in
  canvas pixels when it may cut them, as items under transforms of their own already did.
- **Wire and renderer.** Unchanged.
- **Not covered.** CSS boxes, which WebKit snaps, and shapes under other maps, which were never
  snapped.

**Change.**

- The capture places untransformed SVG shapes by a translation, and the overflow clips leave
  items under maps of their own to their carried clip.
- The capture tests check the translation; svg-rect's baseline drops to the pixel above.

**Result.** Confirmed: the fractional edges match.

**Concern for the next iteration.** Vertical text, the last survey row that spills into its
neighbor, or small caps.

### H187: upright vertical text from its ideographic baseline

**Hypothesis.** survey-vertical-text (255, 1614), three kana and kanji in `vertical-rl`, is drawn
three device pixels above and one left of WebKit's glyphs, which also makes the 23 pixels H184
left in survey-svg-circle above it. Each upright cluster already arrives alone at its rect, but
it is drawn as horizontal text, its baseline the font's descent (3 pixels for Hiragino) above the
rect's bottom and its origin at the rect's left. WebKit draws an upright glyph
(`fillVectorWithVerticalGlyphPositions`) from the line's ideographic baseline, at half the font's
height, which is the rect's center across, moved by the glyph's vertical translation from
`CTFontGetVerticalTranslationsForGlyphs`: for Hiragino Sans at 14 pixels, (−7, −12.32), half the
advance left and 12.32 pixels down from the rect's top.

**Measurement.** As largest difference and pixels that differ:

| row | drawn as horizontal text | upright from the ideographic baseline |
|---|---|---|
| survey-vertical-text | 255, 1614 | 128, 882 |
| survey-svg-circle | 255, 23 | 0, 0 |

Every other row was unchanged. The glyphs' rows now match WebKit's. Across, every stroke's edges
are half a device pixel right of WebKit's, by the same amount on both sides, so the whole column
is placed half a device pixel off.

**Formal check.**

- **Capture.** A line of one cluster, a kana or a Han ideograph, in `vertical-rl` or
  `vertical-lr` under `text-orientation: mixed` is sent marked upright, with its rect.
- **Wire.** Text style bit 6 marks an upright cluster, and bit 7 is rejected. The item's tail
  padding gives one byte to `upright`, so the item stays without tail padding.
- **Renderer.** An upright line is laid out with its clusters moved right by half the item's width
  plus the first glyph's horizontal translation, and with the descent that puts its baseline the
  translation's height below the item's top.
- **Not covered.** Punctuation, which WebKit draws in its vertical forms, Latin set sideways,
  `text-orientation: upright` and `sideways`, color glyphs, and how WebKit places the column
  across within a device pixel.

**Change.**

- The capture marks upright clusters, the wire carries the mark, and the rasterizer places them as
  WebKit does.
- A capture test checks which clusters are marked and a wire test the style bit; survey-svg-circle
  leaves the baselines and survey-vertical-text's drops to the column's half pixel.

**Result.** Confirmed down the column. Across it, the column is half a device pixel right of
WebKit's.

**Concern for the next iteration.** Where WebKit places the column across, probed by moving the
column by fractions of a pixel.

### H188: a vertical column's right side floored to a device pixel

**Hypothesis.** H187's column is half a device pixel right of WebKit's. WebKit may place the column
across by whole device pixels, as it snaps boxes, while LDTX places it at the rect's exact
position.

**Measurement.** Three rows of survey-vertical-text's column were added, moved right by a
quarter, a half and three quarters of a CSS pixel. On a horizontal stroke's left end, WebKit's
pixels are the same at 0 and a quarter, and the same again one device pixel right at a half and
three quarters, while LDTX's moved by half a device pixel at each step. The column's left side
falls at 21.72, 22.22, 22.72 and 23.22 device pixels and its right side, its over side in
`vertical-rl`, at 52.34, 52.84, 53.34 and 53.84. Rounding the left side or flooring the right one
both group the rows as WebKit does. Flooring the right one puts the glyphs where WebKit's are,
and the rect was moved left until its right side lay on the device pixel at or left of it. As
largest difference and pixels that differ:

| row | at the rect | right side floored |
|---|---|---|
| survey-vertical-text | 128, 882 | 0, 0 |
| vertical-text-quarter | 252, 1038 | 0, 0 |
| vertical-text-half | 128, 882 | 0, 0 |
| vertical-text-three-quarters | 252, 1038 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** An upright cluster's line and its glyphs are moved left by the distance from its
  right side to the device pixel at or left of it, before it is sent.
- **Wire and renderer.** Unchanged.
- **Not covered.** `vertical-lr`, whose over side is its left, which no row draws, and columns
  under transforms.

**Change.**

- The capture floors an upright cluster's right side to a device pixel.
- The capture test checks the right side; the yardstick gains the three rows, which match, and
  survey-vertical-text leaves the baselines.

**Result.** Confirmed: upright vertical text matches WebKit exactly.

**Concern for the next iteration.** Small caps, the last survey row from H174.

### H189: small capitals from the font's feature

**Hypothesis.** survey-small-caps (255, 1723), "Small Caps" in the system font under
`font-variant: small-caps`, is drawn in lowercase where WebKit draws small capitals. Its clusters
already arrive at WebKit's positions, read one at a time because the style is not typeset. The
system font has an `smcp` feature, which turns "mall" into other glyphs 21% wider, and WebKit
draws small capitals through the font's feature where it has one.

**Measurement.** As largest difference and pixels that differ:

| row | lowercase | the font's small capitals |
|---|---|---|
| survey-small-caps | 255, 1723 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** An element under `font-variant-caps: small-caps` sends its text items marked small
  caps. `all-small-caps` and the other values are not.
- **Wire.** Text style bit 7 marks small caps, so every style byte is now defined. The item's tail
  padding gives another byte to `smallCaps`.
- **Renderer.** A small-caps line is laid out in its font with `smcp` turned on, together with
  `tnum` for a tabular one.
- **Not covered.** Fonts without `smcp`, whose small capitals WebKit synthesizes from scaled
  capitals, and `all-small-caps`, `petite-caps` and `unicase`.

**Change.**

- The capture marks small caps, the wire carries the mark, and the rasterizer turns on `smcp`.
- A capture test checks the mark, and the wire test decodes bit 7 where it rejected it before;
  survey-small-caps leaves the baselines, the last of H174's survey rows to do so.

**Result.** Confirmed.

**Concern for the next iteration.** With every survey row drawn, a fourth survey of features
not yet tried.

### H190: a fourth survey

**Hypothesis.** With H189, every row of H174's survey is drawn. More features that widgets use may
still go undrawn, and a fourth survey would find them.

**Measurement.** Eight rows were added, each a feature no row had covered. As largest difference
and pixels that differ:

| row | feature | result |
|---|---|---|
| survey-svg-ellipse | a filled SVG ellipse | 255, 3736 |
| survey-svg-stroke | an SVG circle with a stroke | 255, 3120 |
| survey-border-image | a border image of a gradient, sliced at 1 | 200, 3456 |
| survey-background-clip-text | a gradient clipped to its text | 255, 3842 |
| survey-underline-offset | `text-underline-offset` | 0, 0 |
| survey-list-roman | a lower roman list marker | 255, 327 |
| survey-text-emphasis | `text-emphasis` dots over CJK | 255, 1887 |
| survey-letter-spacing-negative | negative letter-spacing | 0, 0 |

Every other row was unchanged. The underline offset and negative letter-spacing already match.
The six others are not drawn: the ellipse, which H184 and H185 don't send because its corners are
elliptical, the stroked circle, which they leave out, the border image, drawn as a black border,
the gradient text, drawn transparent, the roman numeral, which H149 doesn't draw, and the
emphasis dots.

**Formal check.** Not reached: the survey changes only the yardstick.

**Change.** The yardstick gains the eight rows, with the six that differ at the baselines above.

**Result.** Six features are found to be undrawn.

**Concern for the next iteration.** The stroked circle, a box with a border centered on the
circle, which the renderer already draws.

### H191: SVG strokes as borders

**Hypothesis.** H190's stroked circle (survey-svg-stroke, 255, 3120) is not drawn because H184
leaves out stroked shapes. A stroke is centered on the outline, so a stroked circle or rectangle is
a box grown by half the stroke's width, with a border as wide as the stroke and a radius grown by
as much, which the renderer already fills as WebKit fills rounded borders (H50).

**Measurement.** A row was added: a circle of radius 8.5 with a 2-pixel stroke, a square
rectangle at a half pixel with a 3-pixel stroke, and a rectangle rounded by 5 with a 1.5-pixel
stroke. As largest difference and pixels that differ:

| row | not drawn | as bordered boxes |
|---|---|---|
| survey-svg-stroke | 255, 3120 | 1, 36 |
| svg-stroke-shapes | | 1, 24 |

Every other row was unchanged. What differs is a level along the stroke's edges, where WebKit
fills the shape and then strokes it over the fill, compositing twice where the renderer composites
the border ring over the fill once.

**Formal check.**

- **Capture.** A circle or rectangle under H184 and H185's conditions may have an opaque `rgb()`
  stroke at full stroke opacity, undashed, mitered, in pixels, narrower than its smaller side, and
  without `vector-effect`. It is sent as a box centered where its bounds are, grown by the stroke's
  width, its radius grown by half the width when it has one, with the stroke as its border.
- **Wire and renderer.** Unchanged.
- **Not covered.** Translucent, dashed and round- or bevel-joined strokes, and the double
  compositing along the stroke's edges.

**Change.**

- The capture sends stroked SVG circles and rectangles as bordered boxes.
- The capture test checks a stroked circle's box and border; the yardstick gains
  svg-stroke-shapes, and both rows take the baselines above.

**Result.** Confirmed within a level.

**Concern for the next iteration.** The SVG ellipse, whose corners are elliptical, or roman list
markers.

### H192: roman and alphabetic list markers

**Hypothesis.** H190's roman marker (survey-list-roman, 255, 327) is not drawn because H149 sends
only decimal markers. A roman or alphabetic marker is the same line in other letters, placed the
same way, ending at the content edge.

**Measurement.** Two rows were added, upper roman from 14 and lower alphabetic from 28. As largest
difference and pixels that differ:

| row | not drawn | as text |
|---|---|---|
| survey-list-roman | 255, 327 | 0, 0 |
| list-roman-upper | | 0, 0 |
| list-alpha | | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** H149's marker is sent for `lower-roman` and `upper-roman` from 1 to 3999 and for
  `lower-alpha`, `upper-alpha`, `lower-latin` and `upper-latin` from 1, written as the CSS counter
  styles write them: roman numerals additively with their subtractive pairs, letters as a
  bijective base 26. Other counter styles and values outside those ranges are not sent.
- **Wire and renderer.** Unchanged.
- **Not covered.** Greek and other alphabets, CJK and other numbering systems, and counters below
  their range, which WebKit writes in decimal.

**Change.**

- The capture writes roman and alphabetic markers.
- A capture test checks the text of each style; the yardstick gains the two rows, which match, and
  survey-list-roman leaves the baselines.

**Result.** Confirmed.

**Concern for the next iteration.** The SVG ellipse, gradient text, the border image or emphasis
dots.

### H193: SVG ellipses as scaled circles

**Hypothesis.** H190's ellipse (survey-svg-ellipse, 255, 3736) is not drawn, and a box has no
elliptical radius. But an ellipse is a circle of its horizontal radius scaled down its height, and
the renderer fills rounded boxes under a scale with Core Graphics coverage of the transformed path
(H58), as WebKit fills the ellipse's path.

**Measurement.** A row was added: a wide ellipse and a tall one at a half pixel. As largest
difference and pixels that differ:

| row | not drawn | as scaled circles |
|---|---|---|
| survey-svg-ellipse | 255, 3736 | 0, 0 |
| svg-ellipses | | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** An `<ellipse>` under H184's conditions without a stroke is sent as a box of twice
  its horizontal radius on each side, rounded to a circle, at the origin of its map times a scale
  of its vertical radius over its horizontal one and a translation to its bounds' corner.
- **Wire and renderer.** Unchanged.
- **Not covered.** Stroked ellipses, whose stroke a scale would thin, and elliptical rectangle
  corners.

**Change.**

- The capture sends filled SVG ellipses as scaled circles.
- A capture test checks the map and box; the yardstick gains svg-ellipses, which matches, and
  survey-svg-ellipse leaves the baselines.

**Result.** Confirmed.

**Concern for the next iteration.** Emphasis dots, gradient text or the border image.

### H194: gradient border images as gradient regions

**Hypothesis.** H190's border image (survey-border-image, 200, 3456) is drawn as a plain black
border. A border image sliced at a number and stretched paints eight regions, each its slice of
the image stretched along both axes. The image of a linear gradient is the gradient over the
border box, and a gradient along an axis stays linear under such a stretch, with its line mapped
by it. Each region is then one gradient item.

**Measurement.** A row was added: a horizontal gradient sliced at 2 over 5-pixel borders, and a
vertical one sliced at 4 over borders 3 pixels deep and 6 wide. As largest difference and pixels
that differ:

| row | a plain border | gradient regions |
|---|---|---|
| survey-border-image | 200, 3456 | 0, 0 |
| border-image-gradients | | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Capture.** A box whose `border-image-source` is one `linear-gradient()` whose line is
  horizontal or vertical, with a numeric slice under half each side and no `fill`, a width of 1,
  no outset and `stretch`, and no background image, is drawn without its border. Each of the
  eight regions between the borders and the slices, of a positive size, is sent as a gradient item
  with the gradient's stops and its line, worked out over the border box, mapped as the region's
  slice is stretched over it.
- **Wire and renderer.** Unchanged.
- **Not covered.** Angled gradients, other images, slices in percentages or per side, `fill`,
  widths and outsets, `repeat`, `round` and `space`, and boxes with a background image.

**Change.**

- The capture sends gradient border images as gradient regions.
- A capture test checks the regions and a corner's line; the yardstick gains
  border-image-gradients, which matches, and survey-border-image leaves the baselines.

**Result.** Confirmed.

**Concern for the next iteration.** Emphasis dots and gradient text, H190's last two features.

### H195: emphasis marks as half-size text centered by glyph bounds

**Hypothesis.** H190's emphasis dots (survey-text-emphasis, 255, 1887) are not drawn. WebKit
draws emphasis marks as text (FontCascade::drawEmphasisMarks): the mark character in the text's
font at half its size, the middle of the mark glyph's bounds over the middle of each glyph's, on
a baseline offset from the text's by the text font's ascent and the mark font's descent. Each mark
can be a text item of its own.

**Measurement.** A second row was added: open circles over 22-pixel text. The capture first
centered each mark by its ink, read from the mark and the glyph drawn eight times as large on a
canvas, then by Core Text's glyph bounds in the rasterizer. As largest difference and pixels that
differ:

| row | not drawn | canvas ink | glyph bounds |
|---|---|---|---|
| survey-text-emphasis | 255, 1887 | 0, 0 | 0, 0 |
| emphasis-open-circle | | 128, 314 | 0, 0 |

On the way, a typeset line's top moved from the first cluster's rect, which WebKit floors to
1/64 for a single cluster, to the line's row rect, which keeps WebKit's float, where the two
agree within a 64th: xf-text-rotate went from (2, 148) to (0, 0), xf-text-rotate-opacity from
(2, 134) to (0, 0), list-disc-sys-21 from (7, 52) to (4, 45), and xf-emoji-rotate from (38, 174)
to (38, 168). Every other row was unchanged.

**Formal check.**

- **Mark size and place.** The mark font is the text's at half the size, without small capitals.
  The text's baseline is its line's bottom less the font's descent. The marks' baseline is that
  baseline, on its device pixel, less the text font's ascent in floats and the mark font's
  descent rounded to a pixel, then moved down to the next device pixel, as Core Graphics floors
  the sum in its bottom-up context.
- **Centering.** The canvas reports only the advance box in `actualBoundingBoxLeft` and `Right`,
  and ink read from a canvas raster runs 0.07 to 0.2 pixels wider than Core Text's outline bounds
  on either side, unevenly: the middles of 本 and の came out 0.02 to 0.04 pixels off, which
  moved two of five marks to another subpixel position, a 128-level difference. Each mark is
  therefore sent from its cluster's start with the cluster after the mark in its source, and the
  rasterizer centers the mark's glyph bounds over the cluster glyph's in the text's font at twice
  the mark's size, the font that draws it found as Core Text falls back.
- **Wire.** Text items gain a `marks` byte after `style`, 1 for an emphasis mark; others are
  rejected. The item struct's last reserved byte becomes `emphasis`, in C and in Metal, leaving
  no tail padding.
- **Not covered.** Marks under or beside the text, vertical text, spaced text, strings and
  triangle and sesame marks, which are not drawn.

**Change.**

- The capture sends filled and open dots and circles over horizontal text as emphasis mark items,
  none over spaces and punctuation, and a typeset line's top from its row rect where it agrees
  with the first cluster's.
- The wire carries the emphasis flag, and the text rasterizer centers emphasis marks by glyph
  bounds.
- A capture test checks the marks' sources, sizes and place, a wire test the flag; the yardstick
  gains emphasis-open-circle, which matches, survey-text-emphasis, xf-text-rotate and
  xf-text-rotate-opacity leave the baselines, and list-disc-sys-21 and xf-emoji-rotate tighten.

**Result.** Confirmed.

**Concern for the next iteration.** Gradient text, H190's last feature
(survey-background-clip-text, 255, 3842).

### H196: gradient text as black text and a source-in gradient in a layer

**Hypothesis.** H190's gradient text (survey-background-clip-text, 255, 3842) is not drawn. WebKit
paints a background clipped to text (BackgroundPainter, FillBox::Text) by beginning a
transparency layer, drawing the element's text into it in black, then drawing the background in a
second layer composited into the first source in, and the first over the page. LDTX's layered
groups can hold the text, and a gradient drawn with a destination-alpha blend into the group's
layer composites it source in.

**Measurement.** A second row was added: a vertical gradient over 28-pixel CJK text. As largest
difference and pixels that differ:

| row | not drawn | gradient over the box | over the snapped box |
|---|---|---|---|
| survey-background-clip-text | 255, 3842 | 1, 392 | 0, 0 |
| gradient-text-vertical | | 0, 0 | 0, 0 |

The survey row's element is shrink-wrapped to its text, so its width is fractional. Over the
captured box, its horizontal gradient was a level off in red and blue at a few columns, the same
on every row. Drawing the gradient texture from a corner one CSS pixel up and left, where
WebKit's layer starts, changed nothing, so the difference was not Core Graphics's dither. The
gradient's box snapped to device pixels, over which WebKit stretches the gradient's image,
matched. Every other row was unchanged.

**Formal check.**

- **Order.** WebKit paints the background, and so the layer, before the element's text, which
  under a transparent color draws nothing. The group is sent before the element's text items, and
  an element holding only a text node has nothing painted between its background and its text.
- **Layer.** The group's text is the element's lines in black. The gradient's blend takes the
  source times the layer's alpha and drops the layer's color, so the layer holds the gradient
  where the text covers it, and is transparent outside the gradient's box, as WebKit's is outside
  the clip. The group's opacity is 1, so the layer is composited as it is.
- **Wire.** Gradient items gain a `composite` byte after their line: 0 source over, 1 source in,
  decoded as `blend` 3; others are rejected. The renderer draws such a gradient on whole target
  pixels with a pipeline that writes only the group layer, blending by the layer's alpha.
- **Not covered.** Elements with child elements, borders, rounded corners, opacity, transforms
  that need the gradient drawn through its map, or overflow clips, radial and conic gradients,
  images, and backgrounds clipped to `border-area`.

**Change.**

- The capture sends a linear gradient background clipped to an element's text as a group of the
  text in black and the gradient over the element's box snapped to device pixels, composited
  source in.
- The wire carries the composite byte, and the renderer composites such gradients into the group
  layer.
- A capture test checks the group, a wire test the byte; the yardstick gains
  gradient-text-vertical, which matches, and survey-background-clip-text leaves the baselines.

**Result.** Confirmed. With it, every feature of H190's survey is drawn.

**Concern for the next iteration.** Whether WebKit stretches other gradients over their boxes
snapped to device pixels, which LDTX draws over the boxes as captured: a gradient on a box of
fractional width would show it.

### H197: gradients laid out over boxes snapped to device pixels

**Hypothesis.** H196's concern: WebKit laid gradient text out over the element's box snapped to
device pixels, and other gradients may be laid out the same way, where LDTX draws them over the
boxes as captured. A box of fractional width shows it.

**Measurement.** Two rows were added: a horizontal gradient on an element shrink-wrapped to its
text, and a 170° gradient on a box 97.3 by 21.7 pixels at a fractional offset. As largest
difference and pixels that differ:

| row | captured box | snapped in the renderer | snapped in the capture |
|---|---|---|---|
| gradient-fractional-box | 47, 2352 | 0, 0 | 0, 0 |
| gradient-fractional-inner | 104, 5798 | 3, 595 | 0, 0 |

Over the captured box, LDTX covered the fractional edge column in part, where WebKit fills whole
device pixels, and its colors inside were a level or more off. In the renderer, the box was
snapped to whole target pixels and the gradient stretched over it as an image, its vector mapped
by the stretch's inverse; the angled row stayed off. Laying the gradient out again over the
snapped box, as the capture does, matched both: WebKit computes the gradient's line from the
snapped size rather than stretching an image of the exact one. A translated gradient
(gradient-translate) went from (0, 0) to (128, 7197) while the renderer snapped boxes under a
translation, so the capture snaps only untransformed ones. Every other row was unchanged.

**Formal check.**

- **Snap.** Each edge is rounded to the nearest device pixel, as `snapRectToDevicePixels` rounds
  a rect's corners, and the gradient's line and stops are computed over the snapped box as over
  any other. An edge already on a device pixel is unchanged, so boxes of whole and half pixels
  are drawn as before.
- **Scope.** Untransformed smooth gradients over the padding box, radial and conic ones
  included, which go through the same layout, and gradients clipped to text, which H196 already
  snapped; only linear ones were measured on fractional boxes. Gradients under a transform, hard-stop gradients sent as boxes,
  gradient masks and border image regions are as before.

**Change.**

- The capture lays an untransformed linear, radial or conic gradient background out over its box
  snapped to device pixels, through a helper shared with gradient text.
- A capture test checks a fractional box's gradient lies on device pixels; the yardstick gains
  gradient-fractional-box and gradient-fractional-inner, which match.

**Result.** Confirmed.

**Concern for the next iteration.** Radial and conic gradients, hard-stop gradients and
background tiles on fractional boxes, which this snapping covers only in part or not at all.

### H198: radial, conic and hard-stop gradients on fractional boxes

**Hypothesis.** H197's concern: H197 snapped radial and conic gradients' boxes with the linear
ones without measuring them on fractional boxes, and hard-stop gradients are sent as boxes, which
the box shader snaps. All three should match on a box of fractional size and position.

**Measurement.** Three rows were added, each a box 97.3 by 41.7 pixels at a fractional offset:
a radial gradient centered at 30% 40%, a conic one from 30°, and a hard stop at 40%. As largest
difference and pixels that differ:

| row | H197's code |
|---|---|
| gradient-fractional-radial | 0, 0 |
| gradient-fractional-conic | 0, 0 |
| gradient-fractional-hard | 0, 0 |

Every other row was unchanged but for the noisy ones.

**Formal check.** A radial gradient's center and radii and a conic one's center are computed
from the box as a linear one's line is, so laying them out over the snapped box is the same
change, and WebKit lays out every gradient image over the same snapped area. A hard-stop
gradient's segments are boxes, whose edges the box shader snaps to target pixels as WebKit snaps
them.

**Change.** None to the code. The yardstick gains the three rows, which match.

**Result.** Confirmed.

**Concern for the next iteration.** The remaining differences: blurred shadows, background tile
resampling, color glyphs under rotation, and the vertical gradient mask.

### H199: gradient masks composited destination in

**Hypothesis.** H183 sends a box under a gradient mask as a gradient of the box's color at the
mask's alphas, and mask-gradient-vertical stayed (1, 3555): WebKit draws the box, then the mask
into a layer composited destination in, so each pixel is the box's 8-bit color times the mask's
8-bit alpha, where a gradient of translucent colors is interpolated and dithered before. With
H196's group layers, the renderer can composite the mask's own gradient destination in.

**Measurement.** As largest difference and pixels that differ:

| row | H183's folded gradient | destination in |
|---|---|---|
| mask-gradient-vertical | 1, 3555 | 0, 0 |
| survey-mask-gradient | 0, 0 | 0, 0 |

Every other row was unchanged.

**Formal check.**

- **Layer.** The group holds the box alone, at opacity 1. The mask's gradient, in its own colors,
  is drawn over the box snapped to device pixels as H197 lays gradients out, with a blend that
  keeps the layer times the source's alpha and drops the source's color. The layer is then
  composited over the page.
- **Scope.** A group nested in another is drawn into the outer group's layer, where destination
  in would mask what lies under the box too, so under opacity or an overflow clip the element
  keeps H183's folded gradient.
- **Wire.** The gradient's composite byte gains 2, destination in, decoded as `blend` 4.

**Change.**

- The capture sends a box under a gradient mask as a group of the box and the mask's gradient
  composited destination in, where its element has no opacity or clip, and H183's folded gradient
  otherwise.
- The renderer composites such gradients destination in, into the group layer.
- The capture test checks both forms, a wire test the byte; mask-gradient-vertical leaves the
  baselines.

**Result.** Confirmed.

**Concern for the next iteration.** Background tiles (background-checker, 2, 2296), which WebKit
fills through a pattern.

### H200: background tiles filled through Core Graphics's tiling

**Hypothesis.** H181 sends a tiled background as one image item a tile, each resampled on its
own, and background-checker (2, 2296) and background-checker-small (1, 1800) differ by a level or
two inside the interpolated texels, not only at the seams. WebKit fills a background through a
pattern, `CGContextDrawTiledImage`, whose resampling might round differently. One image item over
the box, marked tiled with its first tile, filled by `CGContext.draw(_:in:byTiling:)`, would
match, and would send one item where H181 sends up to 256.

**Measurement.** As largest difference and pixels that differ:

| row | a tile an image | tiling |
|---|---|---|
| background-checker | 2, 2296 | 2, 2296 |
| background-checker-small | 1, 1800 | 1, 1800 |

The pixels were the same as before. An offline probe drew the 4 × 4 checker into bitmap contexts
at every interpolation quality, tile by tile, by tiling and through a `CGPattern` with the scale
in its matrix, and from the image converted to 16-bit, half and full float pixels in sRGB,
extended sRGB and Display P3 first: every one gave LDTX's pixels, (2, 2296) against WebKit's.
WebKit draws into IOSurface-backed contexts, which only a private Core Graphics function makes;
the probe's attempt there was misaligned and not pursued, as LDTX could not use it.

**Formal check.** Filling the box by tiling is the same resampling as drawing each tile alone: a
tile's edge texels are interpolated against its own clamped edge either way, as the identical
pixels show.

**Change.**

- The capture sends an untransformed tiled background as one image item over the box, marked
  tiled with its first tile's rect; under a transform it still sends a tile an item.
- On the wire, an image's flag bit 5 marks it tiled, and the first tile's rect follows its
  radius; a tile of no size is rejected.
- The resampler fills a tiled image's box by Core Graphics's tiling, and the renderer draws it as
  a texture on whole target pixels.
- The capture test checks the single item, a wire test the tile.

**Result.** Refuted as to the pixels, which are unchanged: the difference lies outside Core
Graphics's bitmap drawing. The single item is kept, for its cost.

**Concern for the next iteration.** The blurred shadows (inset-shadow-blur-offset, 3, 3184) and
color glyphs under rotation (xf-emoji-rotate, 38, 168).

### H201: image resampling in an IOSurface-backed context

**Hypothesis.** H200 left background tiles a level or two off WebKit's, and H75 and H76 left
rotated emoji within 38 levels, both images resampled by Core Graphics, which LDTX draws into
bitmap contexts. WebKit's backing stores are IOSurfaces, and a Core Graphics context drawing into
one might resample images in another way that explains both.

**Measurement.** An offline probe, using the private `CGIOSurfaceContextCreate` that only a
scratchpad probe may call, drew the 4 × 4 checker tiled at 8 times its size into an IOSurface
context and compared it with WebKit's background-checker pixels. As largest difference and pixels
that differ, over the 128 × 64 tiles:

| context | result |
|---|---|
| bitmap, any quality (H200) | 2, 2296 |
| IOSurface, low to high | 46, 3504 |

The IOSurface context interpolated each texel edge linearly over its eight pixels at every
interpolation quality, where WebKit's and the bitmap context's edges are steeper, as a
higher-order filter makes them.

**Formal check.** WebKit's tiles are far closer to the bitmap context's resampling than to the
IOSurface context's, so WebKit does not draw them through a plain IOSurface context's default
path; the last levels lie elsewhere.

**Change.** None.

**Result.** Refuted.

**Concern for the next iteration.** The blurred shadows (inset-shadow-blur-offset, 3, 3184).

### H202: the 21-pixel system font's disc marker

**Hypothesis.** list-disc-sys-21 (4, 45) is the one disc marker row left off WebKit; H195's line
top moved it from (7, 52). The disc's top comes from its first line's float bottom less the
font's descent, where WebKit places the marker box in layout units, and either placing its
baseline at the line's top and ascent in layout units, or its top on the 64ths of a layout unit,
would match.

**Measurement.** The disc's ink is the same in both images, 42056 and 42053 levels, and WebKit's
centroid lies 0.013 device pixels lower, 0.0067 CSS pixels. As largest difference and pixels
that differ:

| row | float baseline | layout-unit baseline | top up to a 64th |
|---|---|---|---|
| list-disc-sys-21 | 4, 45 | 11, 55 | 3, 46 |
| list-disc-helvetica | 0, 0 | 3, 25 | 3, 24 |

Every other row was unchanged.

**Formal check.** Both changes move Helvetica's disc, which already matches, so its top lies
neither at the layout-unit baseline nor on the 64ths; the float baseline that places it exactly
is right there. The system font's disc is off by less than a 64th, which the arithmetic of the
font's ascent and descent in floats, read from the canvas at a thousand times the size, can't
resolve.

**Change.** None.

**Result.** Refuted.

**Concern for the next iteration.** Whether the system font's ascent, which the canvas rounds and
H169 takes in 2048ths of the em where it can, is the one WebKit paints the disc from.

### H203: a fifth survey of CSS the yardstick didn't cover

**Hypothesis.** H77 and H190's surveys found gaps that later iterations closed. Common CSS still
not compared may hide more.

**Measurement.** Eight rows were added. As largest difference and pixels that differ:

| row | result |
|---|---|
| elliptical corner radii, `30px / 12px` | 255, 800 |
| a gradient sized `16px 16px`, repeated | 255, 8192 |
| `clip-path: polygon()` | 255, 3720 |
| a dashed border with rounded corners | 255, 849 |
| a radial gradient sized and centered, not repeated, over a color | 255, 2400 |
| `text-decoration` 3 pixels thick in its own color | 0, 0 |
| synthesized italic CJK text | 0, 0 |

An eighth row, an outline offset, duplicated survey-outline-offset, which matches, and was
dropped.

**Formal check.** Each of the five that differ lies outside what the capture sends: corner radii
are circular only, a gradient's size, position and repeat must be the defaults, clip paths are
circles and inset rectangles only, dashed borders must have square corners, and the sized
gradient falls back to its background color alone.

**Change.** The yardstick gains the seven rows, five of them at baselines.

**Result.** Five gaps found.

**Concern for the next iteration.** The sized and repeated gradient, which H123's tiling and
H181's tiles come closest to.

### H204: a sized, repeated gradient sent as one gradient a tile

**Hypothesis.** H203's sized gradient falls back to its background color. WebKit paints a
gradient sized `16px 16px` and repeated as a pattern of one tile, so a gradient item for each
tile, laid out over the tile, may come within the few levels H123's tiled strips miss by.

**Measurement.** Before the change, survey-gradient-size differs by 255 at 8192 pixels. After
it, the gradient's geometry matches everywhere and its colors differ by up to 4 levels at 7728
pixels: WebKit's tile is dithered otherwise than LDTX's gradient. Offline probes drew the tile
in Core Graphics contexts. An sRGB bitmap context reproduces LDTX's pixels exactly and differs
from WebKit by 4 levels at 966 of 1024 pixels. A context over an IOSurface, flipped as WebKit's
are, comes within 2 levels at 276 pixels, and a 128-pixel surface with the tile at its corner
within 1 level at 165 pixels. That context is the accelerated one WebKit draws its pattern
tiles into, but it is reached only through private API, which product code doesn't use.

**Formal check.** The capture sends the tiles only for a gradient without hard stops that isn't
already sent smooth, under no transform, as the sole background image, where the tiles H181
lays out for a `url()` image cover the box exactly; each tile's gradient is laid out by the
default rules over the tile alone.

**Change.** The capture sends such a background as one gradient item a tile. The yardstick's
survey-gradient-size row tightens to its new difference, and a capture test checks that a
gradient sized `16px 16px` over a 64 by 32 box arrives as eight 16-pixel gradient items.

**Result.** Partly confirmed: the sized gradient's shape matches, and its colors lie within 4
levels, the residual of WebKit's accelerated pattern dither, which H123 also met.

**Concern for the next iteration.** H203's sized and centered radial gradient over a color.

### H205: a sized gradient, not repeated, sent over its placed tile

**Hypothesis.** H203's radial gradient sized `30px 20px`, centered and not repeated over a
background color, falls back to the color alone. WebKit paints one tile at the position, so a
gradient item laid out over that tile, above the color, may match.

**Measurement.** survey-gradient-center differs by 255 at 2400 pixels before the change and
matches exactly after it.

**Formal check.** The capture places the tile only for a gradient without hard stops that isn't
already sent smooth or tiled, under no transform, sized in pixels, not repeated, positioned at
pixels or percentages from the padding box's corner, with the default boxes, over a square box
without a border, and only when the tile lies inside the box, so nothing of it is clipped. A
percentage places the tile at that fraction of the room the box leaves around it, as CSS
defines. The gradient is then laid out by the default rules over the tile alone.

**Change.** The capture sends such a background as one gradient item over its tile. The
yardstick's survey-gradient-center row drops its baseline, and a capture test checks that the
centered tile arrives at its place.

**Result.** Confirmed: an exact match. Unlike H204's tiles, a single gradient is drawn into the
canvas directly in WebKit, not through a pattern, so its dither is Core Graphics's own.

**Concern for the next iteration.** H203's dashed border with rounded corners.

### H206: elliptical corners sent with their vertical radius

**Hypothesis.** H203's box with `border-radius: 30px / 12px` is sent with circular 30-pixel
corners, as the capture reads only a corner's first radius. The corner masks already hold a
horizontal and a vertical radius, filled by Core Graphics as WebKit fills its path, so sending
the vertical radius may match.

**Measurement.** survey-radius-elliptical differs by 255 at 800 pixels before the change and
matches exactly after it. The module suite's renderer tests pass with the item grown by a
float.

**Formal check.** A box item now carries `radiusY`, every corner's vertical radius, 0 for
circular corners, which the decoder requires to be finite and not negative. The capture sends it
only when all four corners have the same two radii in pixels, both greater than 0 and at most
60, on an untransformed box without a border: the renderer's distance field, used under a
transform, for a border or past the masks' 256 target pixels, is circular. The corner masks keep
both radii in layout units of 1/64 pixel and, where they overlap the box, shrink them by one
factor, as CSS scales overlapping radii.

**Change.** The wire format, the shaders' mirror of the item and the corner masks carry the
vertical radius, and the capture sends it. The yardstick's survey-radius-elliptical row drops its
baseline, and wire and capture tests check the field.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H203's dashed border with rounded corners.

### H207: a polygon clip path sent as a filled polygon

**Hypothesis.** H203's box under `clip-path: polygon()` is drawn whole, as the capture clips only
to circles and inset rectangles. For a plain box, WebKit's result is the box's color filled
through the polygon, so a path item that Core Graphics fills with the color may match.

**Measurement.** survey-clip-polygon differs by 255 at 3720 pixels before the change and
matches exactly after it: Core Graphics's antialiased polygon fill covers each pixel as
WebKit's clip of the box to the path does.

**Formal check.** A new item kind, path, carries a fill color and its vertices as a string of
coordinates in the frame's untransformed CSS pixels, both required by the decoder. The capture
sends it only for an untransformed, opaque, borderless square box with an `rgb()` background,
no background image, no children, no opacity or clips, whose clip path is a nonzero
`polygon()` of at least three points in pixels or percentages of its border box, all inside
the box, so the box bounds the texture. The renderer fills the polygon under the nonzero rule
in an sRGB bitmap over the target pixels the box covers, cached by vertices, color, scale and
origin, and draws it as a texture on whole target pixels.

**Change.** The wire format, decoder, capture and renderer gain the path item. The yardstick's
survey-clip-polygon row drops its baseline, and wire and capture tests check the item.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H203's last gap, the dashed border with rounded corners.

### H208: a rounded dashed border stroked as WebKit strokes it

**Hypothesis.** H203's dashed border with 8-pixel corners falls back to a solid one, as the
capture sends dashed borders as rectangles around square corners only. WebKit's border painter
strokes a rounded dashed border's outer path, so following its procedure in Core Graphics may
match.

**Measurement.** WebKit's `BorderPainter::drawBoxSideFromPath`, with `paintBorderSides` and
`clipBorderSidePolygon`, paints the border after clipping to the outer rounded rectangle and
out of the inner one. Each side, top, bottom, left and right, is clipped to a quad, without
antialiasing as its neighbors share its color. The quad runs from the outer box's corners to
where each inner corner's diagonal from the outer one crosses the inner box's other diagonal.
Within it the side strokes the whole outer path, 2.2 widths wide, so the ring clips it, dashed
three widths long. Where the path's length holds an odd, fractional number of dashes, each gap
grows by a dash over half that number, and under four dashes it is solid. An offline probe
followed this over a 64 by 30 box with a 2-pixel border. With
`CGPathAddRoundedRect`'s path, the gap grown and the dash phase one dash long, it matched
WebKit's pixels exactly. With WebKit's Bézier corners, or without the gap grown, it differed
by 255 at hundreds of pixels. In LDTX, survey-dashed-radius differs by 255 at 849 pixels before
the change and by 1 at 4 pixels after it.

**Formal check.** A new item kind, dashed border, carries the border's color, its corners'
radius and its width over the snapped border box. The decoder requires a color, a positive
width and a radius greater than it, so the inner edge arcs as WebKit's path drawing requires.
The capture sends it only for an untransformed box whose four sides are dashed in one width
and one `rgb()` color and whose four corners share one radius in pixels, greater than the width
and less than half the box's sides, after the background in the rounded box. The renderer
strokes it into a texture over the target pixels the box covers, as the probe does, and draws
it on whole target pixels. The four pixels that differ lie at the top right and bottom left
corners, on the quads' shared diagonals. Our reading, not yet checked, is that both sides
stroke them: WebKit blends each stroke over the page in turn, while LDTX accumulates both in a
transparent texture before compositing it, and the 8-bit rounding differs.

**Change.** The wire format, decoder, capture and renderer gain the dashed border item. The
yardstick's survey-dashed-radius row tightens to (1, 4), and wire and capture tests check the
item.

**Result.** Confirmed within a level: the dashes' lengths, gaps and phase match WebKit's.

**Concern for the next iteration.** H203's gaps are closed. A sixth survey of CSS the yardstick
doesn't cover, or rounded dotted borders, which take the same path with round dots.

### H209: rounded dotted borders, and a background in the border's layer

**Hypothesis.** WebKit's `drawBoxSideFromPath` strokes a dotted border as it strokes a dashed
one, with dashes one width long instead of three. Its `strokePath` in Core Graphics sets no line
cap for a dotted stroke, so the dots stay butt-capped squares. H208's dashed border item, with
its dash length switched, may then draw a rounded dotted border too.

**Measurement.** Two rows were added: a 2-pixel dotted border with 8-pixel corners, and a
3-pixel one with 12-pixel corners over a background color. With the dash switched and the
background sent as a rounded box under the border, as H208 sent it, the first differs by 1 at 8
pixels. The second differs by 14 at 487 pixels, along the outer edge, where WebKit's pixels
hold less of the background. An offline probe tried the background filled in the outer
rounded path, in the inner one, inset by half and one and a half pixels, and with WebKit's
Bézier corners; none came within 13 levels. It came within 1 level at 1 pixel when the
background filled the whole box inside a transparency layer clipped to the outer rounded path,
with the border drawn into the same layer. That is WebKit's `UseTransparencyLayer` bleed
avoidance, which it takes for a rounded border that doesn't hide the background's edge. With
that in LDTX, the rows differ by 1 at 8 pixels and by 1 at 1 pixel.

**Formal check.** The dashed border item gains a `dotted` byte, 0 or 1, which the item and the
shaders' mirror carry, and a background color string, absent for none. The capture sends dotted
borders as it sends dashed ones, and sends an opaque `rgb()` background with the item instead
of as a box; a translucent background keeps the old path. The renderer clips to the outer
rounded path, opens a transparency layer, fills the box with the background, strokes the border
as before, and closes the layer. Where no background is sent nothing changes, and
survey-dashed-radius stays at (1, 4). The edge pixels a level off are likely 8-bit rounding:
LDTX composites the stroke's texture over the page, while WebKit blends the stroke into it.

**Change.** The wire format, shaders' mirror, capture and renderer carry dotted borders and the
background. The yardstick gains dotted-radius at (1, 8) and dotted-radius-wide at (1, 1), and
wire and capture tests check the fields.

**Result.** Confirmed within a level, with WebKit's bleed avoidance layer found along the way.

**Concern for the next iteration.** A sixth survey of CSS the yardstick doesn't cover.

### H210: a sixth survey of CSS the yardstick didn't cover

**Hypothesis.** Five surveys found gaps that later iterations closed. Common CSS still not
compared may hide more.

**Measurement.** Eight rows were added. As largest difference and pixels that differ:

| row | result |
|---|---|
| `text-transform: uppercase` | 0, 0 |
| justified text over two lines | 0, 0 |
| a blurred shadow under elliptical corners, `30px / 12px` | 96, 4348 |
| two overlapping children under a parent's `opacity: 0.5` | 0, 0 |
| a linear gradient from `transparent` over white | 0, 0 |
| `skewX(20deg)` on a box | 0, 0 |
| system-ui at `font-weight: 300` | 255, 1931 |
| an inline background wrapping over two lines | 0, 0 |

**Formal check.** The shadow's corners are elliptical, which shadow items don't carry: H114's
shadows send circular radii only, and H206 sent the vertical radius on boxes alone. Weight 300
lies outside what the text rasterizer resolves: the glyphs differ throughout the line.

**Change.** The yardstick gains the eight rows, two of them at baselines.

**Result.** Two gaps found; six features already match.

**Concern for the next iteration.** The light system font, whose glyphs differ everywhere.

### H211: the system font's weight axis set to the CSS weight

**Hypothesis.** H210's system-ui line at `font-weight: 300` differs throughout. LDTX and WebKit
both resolve weight 300 to the system font's Light instance by its weight trait, -0.4. An offline
probe confirmed both paths give `.SFNS-Light` with its `wght` axis at 274.3. Yet LDTX's
glyphs after the first lie about a device pixel left of WebKit's, and its horizontal strokes are
lighter, as if WebKit's font were a little heavier and wider.

**Measurement.** WebKit's `UnrealizedCoreTextFont::modifyFromContext`, which
`preparePlatformFont` runs for the system font too, sets the `wght` axis to the CSS weight when
traits variations apply, the default. So WebKit draws the system font at weight 300 with `wght`
300. With LDTX setting the axis to the CSS weight, survey-font-light matches exactly, and no
other row changes. At 400 and 700 the axis already sits at the CSS weight, Core Text leaving it
out of the variation at regular's default.

**Formal check.** The rasterizer applies the variation only to the generic system families and
only where the font has a `wght` axis, after matching the traits as before, so the cascade, the
optical size and fonts without the axis are untouched. A module test checks the axis at 300,
400 and 700.

**Change.** The text rasterizer sets the system font's weight axis to the CSS weight. The
yardstick's survey-font-light row drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H210's shadow under elliptical corners.

### H212: a blurred shadow under elliptical corners

**Hypothesis.** H210's shadow under `border-radius: 30px / 12px` is missing in LDTX: the
capture sends blurred shadows only for circular corners. With H206's vertical radius carried on
the shadow item too, the shadow's rounded shape may be drawn as WebKit draws it.

**Measurement.** survey-shadow-elliptical differs by 96 at 4348 pixels before the change, all
of the shadow missing. A first change carried the vertical radius but left the capture's check
on the corners, and nothing changed. Once the check also let four alike elliptical corners
through, the row came to 1 level at 104 pixels, all in the shadow's two bottom rows. Taking the
template's top and bottom slices from the horizontal radii instead changed nothing, as this
shadow is drawn through the layer path, not the tiled template. Circular rounded shadows already
differ by a level in their tails, shadow-round by 1 at 184 pixels, so this is read as the same
residual.

**Formal check.** A shadow item now carries `radiusY`, the corners' vertical radius, 0 for
circular ones, which the decoder requires to be finite and not negative. The capture sends it
only when the four corners share one elliptical radius pair that fits the box and the shadow has
no spread, as the spread grows radii otherwise. The renderer uses it only when the horizontal
radii are alike, as the ratio of vertical to horizontal radius. It draws the rounded box with
both radii, shrunk by one factor where they overlap, in the shadow's shape and its hole, and
takes the tiled template's top and bottom slices from the vertical radius.

**Change.** The wire format, capture and shadow drawing carry elliptical corners. The yardstick's
survey-shadow-elliptical row tightens to (1, 104), and wire and capture tests check the field.

**Result.** Confirmed within a level.

**Concern for the next iteration.** A seventh survey of CSS the yardstick doesn't cover.

### H213: a seventh survey of CSS the yardstick didn't cover

**Hypothesis.** Six surveys found gaps that later iterations closed. Common CSS still not
compared may hide more.

**Measurement.** Eight rows were added. As largest difference and pixels that differ:

| row | result |
|---|---|
| an inset blurred shadow in a box with 10-pixel corners | 99, 3516 |
| a linear gradient with a color hint at 30% | 255, 8400 |
| two linear gradients layered as backgrounds | 254, 8400 |
| italic system-ui | 0, 0 |
| a left border only, on a box with 6-pixel corners | 240, 502 |
| `text-indent` over two lines | 0, 0 |
| text under `scale(1.5)` | 0, 0 |
| a translucent border on a box with 10-pixel corners | 0, 0 |

**Formal check.** Each gap lies outside what the capture sends. Inset shadows require square
corners (H152). Gradient stops must each be a color with an optional position, so a hint drops
the gradient. Only one background image is sent. A rounded box's border is sent with one width,
so sides of different widths with rounded corners fall back.

**Change.** The yardstick gains the eight rows, four of them at baselines.

**Result.** Four gaps found; four features already match.

**Concern for the next iteration.** The color hint, which CSS defines as a curve between two
stops that WebKit draws as extra stops.

### H214: gradient color hints as WebKit's nine stops

**Hypothesis.** H213's gradient with a color hint at 30% falls back to nothing, as the capture
takes each stop to be a color. CSS defines a hint as a power curve between its two colors, and
WebKit draws the curve as stops, so sending WebKit's stops may match.

**Measurement.** WebKit's `StyleGradient` drops a hint midway between its colors. One that meets
a color takes the other color, as a hard edge. Any other hint is replaced by nine stops: two
on the shorter side at thirds, the hint itself, and six on the longer side at thirteenths from
seven to twelve. Each takes the color t^(log 0.5 / log m) of the way between the two, for its
fraction t of the way and the hint's fraction m, all in floats. With the capture doing the same,
survey-gradient-hint, 255 at 8400 pixels before, matches exactly.

**Formal check.** The capture reads a bare length or percentage among the stops as a hint, and
places it among the other stops as before. It accepts a hint only between two colors, and
computes the new colors with H129's float interpolation between opaque `rgb()` stops, sending
nothing otherwise. A capture test checks that a hint at 30% gives eleven stops and one at 50%
two.

**Change.** The capture expands color hints. The yardstick's survey-gradient-hint row drops its
baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H213's layered background gradients.

### H215: layered background gradients, each its own item

**Hypothesis.** H213's box with two linear gradients as background layers sends neither: the
capture reads the background image as one gradient. WebKit paints the layers bottom first, each
as an ordinary background, so a gradient item for each layer, the last listed first, may match.

**Measurement.** survey-two-backgrounds differs by 254 at 8400 pixels before the change and
matches exactly after it.

**Formal check.** The capture splits the background image at its top-level commas and takes the
layers' sizes, repeats, positions, origins and clips from the matching entries of their own
lists, repeated as CSS repeats a short list. It does this only when there are two or more layers
and each is a gradient. It sends the layers only for a box without a border, and only when every
one is a linear gradient the existing rules can send; otherwise it sends none, so no layer is
drawn without the ones above it. Hard-stop gradients aren't split into segments under layers.

**Change.** The capture sends layered gradients. A capture test checks the order, and the
yardstick's survey-two-backgrounds row drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H213's rounded inset shadow.

### H216: rounded inset shadows, cut from a rounded hole

**Hypothesis.** H213's rounded box with a blurred inset shadow sends no shadow: the capture takes
inset shadows only from square boxes (H152). WebKit clips to the inner border shape and fills a
rectangle around a hole shaped as that shape shrunk by the spread, with `ShadowBlur` drawing the
inset shadow from a rounded template. Sending the padding box's radii and rounding the hole, the
template and the clip may match.

**Measurement.** survey-inset-shadow-round differs by 99 at 3516 pixels before the change and
matches exactly after it. No other row changes.

**Formal check.** The capture sends a rounded box's blurred inset shadows when every corner is
one radius in pixels and all four borders have one width; each padding box radius is the corner's
less that width, at least 0, as WebKit's inner border shape shrinks it. Inset shadows without blur
in a rounded box are still not sent. The renderer shrinks the hole's radii by the spread as it
grows an outer shadow's, fills the template or the untiled layer but for the rounded hole, and
clips the mask to the padding box rounded by its radii. Elliptical corners aren't sent.

**Change.** The capture sends the padding box's radii on rounded inset shadows, and the renderer
draws them. A capture test checks the radii, and the yardstick's survey-inset-shadow-round row
drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H213's rounded box with only a left border.

### H217: rounded borders of uneven sides, as a ring

**Hypothesis.** H213's rounded box with only a left border sends no border: the capture's
bordered box takes the top side's width, which is 0. WebKit paints a rounded solid border of one
color whose sides differ in width side by side. It clips to the outer rounded box and out of the
inner one, whose radii are the outer ones less the adjacent widths. Each visible side then fills
the box within its quad, whose inner corners move to where the inner box's diagonals cross
wherever an inner corner is rounded. Here that quad is the whole box. A ring item drawn this way
by Core Graphics may match.

**Measurement.** survey-border-left-round differs by 240 at 502 pixels before the change. Drawn
after the background box, the ring leaves 36 at 102. An offline Core Graphics probe shows that
WebKit avoids bleeding here with a transparency layer: the border doesn't hide the background's
edge, so it paints the background and border in one layer clipped to the rounded box. Painted
that way, the ring leaves 35 at 68, in the probe and the yardstick alike. What remains is the
antialiased fringe at the right corners, where the inner and outer corners have one radius and
coincide. Its red is stronger than WebKit's. In the probe, building either corner with Bézier
curves or arcs, sweeping the inner radius, insetting the inner box, and clipping out from the
clip's bounding box all leave it.

**Formal check.** The capture sends a ring for an untransformed box whose visible sides are all
solid and share one `rgb()` color, with at least two widths among the four sides. Each corner
must be one radius in pixels, they must fit the box, and at least one must be rounded. The
background must be an opaque `rgb()` color or none. Uniform borders, square corners and other
styles keep their existing items. The renderer fills the whole ring at once when all four
sides are visible. Otherwise it clips each visible side's quad as WebKit does: aliased toward
a visible neighbor, antialiased toward an invisible one, and split in two where the neighbors
differ.

**Change.** A ring item kind carries the color, the background, the corners' radii and the
sides' widths. The capture sends it, and the renderer draws it through Core Graphics on whole
target pixels. Wire and capture tests check it. The yardstick's survey-border-left-round row
tightens its baseline to (35, 68).

**Result.** Partly confirmed: 240 at 502 pixels becomes 35 at 68, all in the corner fringe.

**Concern for the next iteration.** The ring's corner fringe, or a further survey.

### H218: an eighth survey

**Hypothesis.** CSS the yardstick doesn't cover yet may show what the capture misses. Eight rows
are added: a square box with only a dashed bottom border, text rotated by a few degrees, an
overline, a rounded border with two sides of different widths, a rounded inset shadow with spread,
`ui-monospace` text, a box under `filter: opacity()`, and a rounded box with a dashed outline.

**Measurement.** Three rows match exactly: the rotated text, the overline and the rounded inset
shadow with spread (H216). The others differ:

| Row | Max | Pixels | Cause |
|---|---|---|---|
| survey-dashed-bottom | 240 | 256 | a dashed border on one side isn't sent |
| survey-filter-opacity | 153 | 7200 | `filter: opacity()` is ignored |
| survey-font-monospace | 255 | 2383 | `ui-monospace` text is set apart from WebKit's |
| survey-outline-dashed-round | 255 | 680 | a rounded dashed outline isn't sent |
| survey-ring-two-sides | 58 | 121 | the ring's two sides meet apart from WebKit's |

**Formal check.** None; this iteration only measures.

**Change.** The yardstick gains the eight rows, the five that differ with their baselines.

**Result.** Five gaps found.

**Concern for the next iteration.** `filter: opacity()`, then the others.

### H219: an opacity filter, folded into opacity

**Hypothesis.** H218's box under `filter: opacity(0.4)` is sent opaque: the capture ignores the
filter. WebKit's pixels are the box at 40% over white, as `opacity: 0.4` would paint it. Folding a
filter of one `opacity()` function into the element's own opacity may match.

**Measurement.** survey-filter-opacity differs by 153 at 7200 pixels before the change and matches
exactly after it. No other row changes.

**Formal check.** Only a filter that is exactly one `opacity()` function, of a number or a
percentage, is folded in, clamped to 1, and multiplied with the `opacity` property. The capture
reads the element's own opacity this way both when it records the element and when it
updates opacities in a delta, so groups form as they do for the property. Filter lists that
mix `opacity()` with other functions are left as before.

**Change.** The capture folds the filter into opacity. A capture test checks a filter alone and
one with the property, and the yardstick's survey-filter-opacity row drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H218's dashed bottom border.

### H220: dashed borders on some sides only

**Hypothesis.** H218's square box with only a dashed bottom border sends no border: the capture
takes a dashed border only when all four sides share its style, width and color. Without
neighbors to miter against, WebKit draws a lone dashed side as it draws each side of a full
dashed border: as a line its full length, a square at each end and dashes balanced between them
(H92). Sending only the visible sides that way may match.

**Measurement.** survey-dashed-bottom differs by 240 at 256 pixels before the change and matches
exactly after it. No other row changes.

**Formal check.** The capture takes a square border whose visible sides, those with a style and
a width, are all dashed or all dotted, of one width and one opaque color; the others must be
absent. Each visible side is laid out as before. A border whose sides mix dashed with solid or
another width is still not sent this way.

**Change.** The capture sends the visible sides of such borders. A capture test checks a lone
bottom side, and the yardstick's survey-dashed-bottom row drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H218's rounded dashed outline.

### H221: rounded dashed outlines, as dashed border items

**Hypothesis.** H218's rounded box with a dashed outline sends no outline: the capture sends dashed
outlines only around square boxes. WebKit paints an outline with the border's procedure around the
border box grown by the offset and the width, its radii grown by as much. A dashed border item
(H208) around that box with that radius may match.

**Measurement.** survey-outline-dashed-round differs by 255 at 680 pixels before the change, and
by 1 at 6 after it, at edge pixels, as H208's dashed border does. No other row changes.

**Formal check.** The capture sends it for an untransformed element whose corners share one
radius in pixels. The grown radius must be wider than the outline, and the snapped outline box's
shorter side more than twice it. The color must be opaque, and the item carries no background,
which WebKit's shrink-background bleed avoidance for outlines leaves alone. Dotted outlines
take the same path.

**Change.** The capture sends such outlines as dashed border items. A capture test checks the
box and radius, and the yardstick's survey-outline-dashed-round row tightens its baseline to
(1, 6).

**Result.** Confirmed within a level.

**Concern for the next iteration.** H218's rounded border of two uneven sides.

### H222: the ring's fringe and seam, probed offline

**Hypothesis.** H218's rounded border of two uneven sides (a 6-pixel top and a 2-pixel left of one
color) differs by 58 at 121 pixels. Its differences fall into two kinds. One is the antialiased
fringe where the inner and outer corners nearly coincide, the same fringe H217 left; there
LDTX's is stronger. The other is two pixels on the diagonal where the top and left sides meet.
WebKit adds an uneven-cornered rounded rectangle through a private Core Graphics call instead
of Bézier corners, so its curves, or the context it rasterizes in, may account for both.

**Measurement.** Offline probes only, against the yardstick's captures:

- A probe running the renderer's own ring code in a bitmap context reproduces LDTX exactly, so
  the Metal compositing adds nothing.
- The private uneven-corner call builds the same cubic curves as LDTX's Bézier corners, with
  control points 0.447715 of each radius from the corner. The paths aren't the difference.
- Clipping each side's quad antialiased, aliased, or not at all (filling the ring at once)
  leaves 58 at 119 to 126 pixels, so the quad rules aren't it either.
- Drawn in an IOSurface-backed Core Graphics context (the private `CGIOSurfaceContextCreate`),
  H217's ring rasterizes differently from a bitmap context but further from WebKit (75 at 110
  against 35 at 68).

The two seam pixels lie exactly on the line where both sides' aliased quads meet, one more
covered in WebKit and one less, which points at the tie rule for pixels centered on a shared
aliased clip edge.

**Formal check.** None; nothing changes.

**Change.** None. The record keeps the probes' findings: the curves and the quad rules match
WebKit's, and the fringe and the seam come from how the clips combine when rasterized.

**Result.** Not confirmed; the baseline stays at (58, 121).

**Concern for the next iteration.** H218's `ui-monospace` text.

### H223: `ui-monospace` as the system font's monospaced design

**Hypothesis.** H218's `ui-monospace` text is set in Menlo, the user's fixed-pitch font, which
the renderer took for it. WebKit's `createSystemDesignFont` makes `ui-monospace` the system
font with the monospaced design trait, SF Mono. Reaching the same design through the public
`NSFontDescriptor.withDesign(.monospaced)` may match.

**Measurement.** survey-font-monospace differs by 255 at 2383 pixels before the change and
matches exactly after it. No other row changes.

**Formal check.** The renderer starts from the system font's descriptor in the monospaced
design and keeps the design trait among the traits that the weight and slant join, so matching
the styled font stays in the design's family. The weight axis is set as for the system font
(H211). `ui-serif` and `ui-rounded` aren't changed: WebKit makes them the serif and rounded
designs too, but the yardstick has no rows for them, and `ui-serif` still maps to Times.

**Change.** `ui-monospace` resolves to the monospaced system design. A font test checks its
family and its bold weight, and the yardstick's survey-font-monospace row drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** `ui-serif` and `ui-rounded` as their system designs,
measured first.

### H224: `ui-serif` and `ui-rounded` as the system font's designs

**Hypothesis.** H223 left `ui-serif` mapped to Times and `ui-rounded` to the plain system font,
though WebKit's `createSystemDesignFont` makes them the system font's serif and rounded designs.
Two new yardstick rows measure them first; resolving them through
`NSFontDescriptor.withDesign` as H223 resolves `ui-monospace` may match.

**Measurement.** Before the change, font-ui-serif differs by 255 at 3477 pixels and
font-ui-rounded, at weight 600, by 255 at 4567. Both match exactly after it. No other row
changes, but for svg-rect's known one-pixel noise.

**Formal check.** Both families go the path H223 added: the designed descriptor keeps its design
trait among the weight and slant traits, and the weight axis is set as for the system font.
`serif` still maps to Times, as WebKit's default family for it does.

**Change.** `ui-serif` and `ui-rounded` resolve to the serif and rounded system designs. A font
test checks both families, and the yardstick gains the two rows, which match exactly.

**Result.** Confirmed: exact matches.

**Concern for the next iteration.** A ninth survey.

### H225: a ninth survey

**Hypothesis.** CSS the yardstick doesn't cover yet may show what the capture misses. Eight rows
are added: right-aligned text, a tall line height, a radial gradient at a corner, bold italic
system text, a blurred shadow with negative spread, 45° repeating stripes, a dashed border whose
sides differ in color, and superscript and subscript.

**Measurement.** Six rows match exactly. Two differ:

| Row | Max | Pixels | Cause |
|---|---|---|---|
| survey-dashed-colors | 255 | 936 | sent as a solid mitered border of its side colors, not dashed |
| survey-shadow-negative-spread | 1 | 208 | a level of tail in the shadow's two bottom rows that WebKit's lacks |

**Formal check.** None; this iteration only measures.

**Change.** The yardstick gains the eight rows, the two that differ with their baselines.

**Result.** Two gaps found.

**Concern for the next iteration.** The dashed border of two colors.

### H226: dashed sides of other colors, clipped at their corners

**Hypothesis.** H225's dashed border with red top and bottom and blue left and right is sent as a
solid border of the top color: the capture takes a dashed border only in one color. At a device
scale of 2, WebKit antialiases border lines, so it allows no overdraw. Each dashed side whose
neighbors differ in color is mitered at both ends: clipped to its quad between the outer and
inner corners, antialiased, then drawn as the side's line of corner squares and dashes (H92).
Clipping each side's rects to its quad, sending the cut corner squares as polygon path items
(H207), may match.

**Measurement.** survey-dashed-colors differs by 255 at 936 pixels before the change and matches
exactly after it. No other row changes.

**Formal check.** The capture takes all four sides visible, of one dashed or dotted style and
one width, each an opaque color other than both its neighbors', on an untransformed square
box. Each side's rects are clipped to its quad. A rect the clip doesn't change stays a box,
and one it cuts becomes the polygon left, filled by Core Graphics with antialiased edges as
WebKit's clip leaves them. Borders where only some neighbors differ, whose quads WebKit splits
into aliased and antialiased halves, aren't sent this way.

**Change.** The capture clips such sides and sends their cut corners as polygons. A capture
test checks the corner polygons and their colors, and the yardstick's survey-dashed-colors row
drops its baseline.

**Result.** Confirmed: an exact match.

**Concern for the next iteration.** H225's blurred shadow with negative spread.

### H227: the capture's cost after the pixel iterations, and fonts measured once per capture

**Hypothesis.** Since H48 the iterations have matched WebKit's pixels row by row, and none has
measured the capture's time, though cutting it is one of this draft's goals. Each iteration
added style checks per element, so the capture may have grown slower; a full capture may now
cost several times what it did on `main`.

**Measurement.** `Tools/WebWidgetCaptureBench`, with capture.js taken from `main`, from this
branch at 13 points along its history, and from this branch's head. Times are `extractMs`
medians in ms.

| Case | `main` | before | after |
| --- | ---: | ---: | ---: |
| boxes:1000 | 3.33 | 14.1 | 14.1 |
| boxes:4000 | 13.4 | 53.3 | 52.5 |
| transforms:1000 | 9.32 | 20.2 | 19.7 |
| overlay:100 | 1.94 | 10.3 | 5.37 |
| spans:1600 | 1.43 | 12.2 | 4.49 |

Boxes grew slower step by step, by about a millisecond per thousand boxes every few
iterations. Text took one step, from 3.3 to 11.1 ms on spans:1600, at "Cut underlines
around descenders' ink" (H156). That iteration placed decorations from `fontAscent`, which
measures the font 33 times on a canvas, and every inline element asks for it, decorated or
not. Delta captures are unchanged, at 0.2 to 0.6 ms.

**Formal check.** `fontAscent` depends only on the font's style, weight, size and family. Kept
for the rest of one capture under those four values, it returns what it measured before.
Clearing it at each capture keeps a web font that loads in between from going stale.

**Change.** `fontAscent` keeps each font's result for the rest of a capture. The sent bytes
are unchanged in every bench case, and no comparison row changes.

**Result.** Confirmed for text: spans:1600 falls from 12.2 to 4.5 ms and overlay:100 from 10.3
to 5.4 ms. Boxes are still four times `main`. More broadly, this is the measurement that the
pixel iterations had skipped, and it shows them overfitting: many fixes are capture branches
for one yardstick row, each read for every element.

**Concern for the next iteration.** Which of the per-element checks make boxes four times
slower, and whether the narrow branches behind them can be merged into general paths or left
out, with residuals of a level or two accepted.

### H228: the blur's last row, left as WebKit's write span leaves it

**Hypothesis.** H225's shadow with negative spread is a level darker than WebKit in the bottom
two device rows of its tail, where its layer, too small for the template, is blurred whole. In
`ShadowBlur::blurLayerImage`, each box writes a pixel only while the span past it holds a whole
stride. Down a column, the last row's span is shorter than a row, so the vertical pass never
writes it: the row keeps its horizontal blur, which is empty below a shadow, and its
intermediate channels stand in for the edge pixels of later boxes. Porting the loop with those
spans, the tail may match.

**Measurement.** The comparison with the port against H227's:

| Row | before | after |
| --- | --- | --- |
| survey-shadow-negative-spread | (1, 208) | exact |
| shadow-small, shadow-hole, shadow-translate, shadow-mixed | (1, 80 to 208) | exact |
| shadow-round, shadow-round-corners, shadow-round-small, shadow-round-hole, shadow-round-mixed | (1 to 2, 64 to 204) | exact |
| survey-shadow-elliptical | (1, 104) | exact |
| css-shadow | (2, 771) | (2, 743) |
| shadow-multiple | (3, 929) | (3, 729) |

No other row changes. Drawing the untiled layer as a colored image instead of a mask, tried
first, was worse in every shadow row (shadow-hole (2, 2332)) and was dropped.

**Formal check.** The port runs WebKit's three channel hops (alpha to red, red to green, green to
alpha) over an RGBA buffer, with each span measured from its offset to the buffer's end, and the
same three write loops and their guards. The last row matters to every blurred shadow, not
only to H225's: a template's last row lies in its padding and isn't drawn, but its intermediate
values set the edge pixels of the rows above, which likely is why the tiled rows also match
now. The
horizontal pass skips only the last pixel's later channels, which a shadow's empty edge makes
zero either way.

**Change.** `WebWidgetShadows.blur` is the port. A renderer test checks that the last row stays
unblurred while the row above holds the tail, and fails without the port. The yardstick drops
the baselines of the ten rows that now match and tightens two.

**Result.** Confirmed: ten rows match exactly and two improve. This is a general change to the
blur, the one stage every blurred shadow goes through, rather than a branch for one row.

**Concern for the next iteration.** H227's: which per-element checks make the capture of boxes
four times slower than on `main`.

### H3: one u32 per index, 4 type bits and 28 index bits

**Hypothesis.** Every property and content index is a u32: the top 4 bits are the record type
and the low 28 the index in that type's table.

**Formal check.** Sixteen types cover the "about ten per table" budget. 28 bits is far beyond
`WebWidgetCaptureLimits` (20000 items, 200000 glyphs), so the limits, not the encoding, bound a
hostile page. The decoder checks that each type is known, each index is in its table, each
parent index is smaller than its child's (H2), and that Begin and End runs pair up. Limits are
added for the depth of the transform tree, for effect nesting, since each level of nesting
needs an intermediate texture (deeper effects fall back to multiplying opacity into records),
and for records in one 3D context, which are sorted every frame. Nothing here depends on
WebKit, so there is nothing to measure.

**Concern for the next iteration.** Tables are filled in DOM order while runs follow paint
order, so `z-index` reordering splits runs. How many runs real pages produce, and so how much
batching survives, is to be counted once the capture builds an Ordering Array.

### H4: one list per frame, embedded by FrameEmbed

**Hypothesis.** Each frame keeps its own tables and Ordering Array. A FrameEmbed record in the
parent's order draws the child's list there, with the embed's transform as the root of the
child's tree and its clip around the child.

**Formal check.** Today `WebWidgetDisplayList.embed` appends a child's items after all of its
parent's, so parent content that CSS paints above an iframe is drawn below it; drawing the
child at its FrameEmbed's place in the parent's order fixes this. Today's embed also intersects
clips as axis-aligned bounding boxes in canvas space, which is too large for a rotated iframe;
a clip in the embed's local space with its transform index is exact. Every frame is already
captured by its own script call, so the capture is unchanged and nothing new runs in WebKit.
LDTX no longer copies and rewrites a child's items each frame. Limits keep applying to the sum
over a page's frames.

**Result.** The hypothesis holds on the formal check; it adds no WebKit work to measure. Reusing
an unchanged child frame's list across frames depends on its order signature (H1), and is
measured with frame updates.
