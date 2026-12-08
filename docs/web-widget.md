<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget

`Packages/LDTXWebWidget` runs web overlays, such as StreamElements widgets, as a source of
display lists that LDTX draws itself. WebKit runs the page; WebKit's pixels are not used.

## Host-driven time

The page runs in a WKWebView that is never in a window, so WebKit treats it as hidden: it does
not run rAF callbacks or advance animations, and it throttles timers to about once per second.
Instead of keeping the page visible, LDTX drives page time itself. `clock.js` runs in the page
world of every frame at document start and replaces:

- `requestAnimationFrame`, timers, `performance.now` and `Date.now` with a virtual clock;
- `document.visibilityState` and `document.hidden`, which always report a visible page;
- CSS animations, CSS transitions and script animations, whose start times are rewritten on
  every tick. Their `animation*`, `transition*` and `finish` events are dispatched by the clock,
  and WebKit's own trusted copies are swallowed. Every start time is written before any
  animation's state is read again, so a tick costs time linear in the number of animations, and
  its events see every animation at the new time.

`WebWidgetHost.renderFrame(at:)` advances every frame to the given time in milliseconds. A tick
runs due timers in time order, then animation updates and events, then rAF callbacks, following
the HTML rendering update. Wall-clock time has no effect, so output is deterministic and frame
accurate. The view's `inactiveSchedulingPolicy` is `.none`, so WebKit does not suspend it.

`WebWidgetHost.advance(to:)` ticks every frame, including iframes up to `maximumFrameDepth`, the
same way without capturing, so page time keeps moving while the widget is not shown. Hidden
iframes are not captured by `renderFrame(at:)`, but their time advances too. Both calls clamp an
earlier time to the latest time reached.

Each frame takes one `callAsyncJavaScript` call in the capture world. That call runs the page
world's tick by dispatching an `ldtx-tick` event on the document, which `clock.js` accepts by
cancelling it and answers with `ldtx-ticked` once the tick finishes, then captures. A frame
without the clock does not cancel the event and is skipped. The page can see and send these
events, but it can already call the clock's tick itself, and doing so changes only its own
frames.

Media playback (`<video>`, audio) is outside the virtual clock and not supported yet.

## Capture

`capture.js` runs in an isolated content world of every frame, so pages can neither see nor
replace it. For each frame it reads computed styles and layout, and emits boxes, images and text
lines. Each item carries the 2D transform accumulated from its ancestors and its own
`transform`, and the multiplied opacity. Untransformed layout is rebuilt from client rects and
each element's size and transform. Only under transforms with depth does it override the
transform properties with a paused script animation, cancelled afterwards: writing the style
would start CSS transitions, and transitions win over `!important` in the cascade.

A text node's lines are read from one rect list of the whole node, and the cluster each line
starts at is found by binary search over single-cluster rects. Such a line is marked typeset and
carries no glyph positions: LDTX lays it out with CoreText, drawing each cluster on its own
except one that a ligature joins to the cluster before, which is drawn with it. Letter-spacing in pixels travels
with the line and is given to CoreText as kern, with only essential ligatures, as WebKit forms
no others in spaced text; word-spacing travels with it too and widens its spaces. Text that
WebKit spaces in ways CoreText is not told about (justification, font features and variants, full-width and full-size-kana
transforms, preserved white space, right-to-left text, vertical writing modes, and CJK where `text-autospace` is set) is
still read a cluster at a time with each cluster's position. Under `text-transform`, the capture
sends the text with the case WebKit draws, including where capitalize continues a word from
text before the node. In a vertical writing mode under the default text orientation, a kana or
Han cluster, which WebKit sets upright, is sent alone and marked upright: LDTX draws it as WebKit
does, from its line's ideographic baseline, the center of its rect across, at its top, moved by
the glyph's vertical translation from Core Text. Its rect is first moved left so that its right
side lies on a device pixel, where WebKit draws the column. Other vertical text is drawn across.
Text under `font-variant-caps: small-caps` is sent marked, and LDTX draws its clusters, at
WebKit's positions, with the font's `smcp` feature, as WebKit draws small capitals where the font
has them; where it has none, WebKit synthesizes them and LDTX draws the lowercase letters.
Emphasis marks of a dot or a circle, filled or open, over horizontal text without letter or word
spacing are sent as text items of the mark, one over each cluster other than spaces and
punctuation, in the text's font at half its size. Each is sent from its cluster's start with
the cluster after the mark in its source, marked as an emphasis mark, and LDTX centers the middle
of the mark glyph's bounds over the middle of the cluster glyph's, both from Core Text, as WebKit
does; the canvas reports only advances, and ink read from it runs wider than the outlines. The
marks' baseline lies the text font's ascent and the mark font's descent above the text's, moved
down to a device pixel as Core Graphics moves it. Other emphasis marks are not drawn.

A rect of part of a text node costs WebKit a measure of the node's whole run, so a text node's
lines are kept from one capture to the next and reused while its text, the style properties that
place text, its map and every rect of its line boxes are unchanged. Only the node's own rect
list is read again. When every rect moved by the same offset and the map at most translates by
whole layout units, the lines are reused moved by that offset, which gives exactly what reading
them again would. A font load drops every node's lines.

Iframes, including sandboxed blob iframes, are resolved to their frames through JS handles
(`WKJSHandle.windowProxyFrame`) and captured recursively. Their items move into the parent's
space and are clipped to the iframe's content box.

When nothing changed since a frame's last capture except animations of `transform`,
`translate`, `rotate`, `scale` and `opacity`, layout is unchanged, and the capture updates its
last list instead of reading layout again: it recomposes the maps and opacity of the animated
elements and their descendants from each element's own transform. Changes are seen through a
MutationObserver, scroll, resize and load events, font loads, and the page's animations; an
animation of any other property that runs, starts or ends forces a full capture, and so does a
transform with depth. CSSOM writes are not seen, so every 60th capture is full. See H7 and H7b
in [Web Widget Display List](web-widget-display-list.md).

## Wire format

A frame's capture is sent whole, or as a delta when it was a partial frame: the new maps and
opacity of the items and iframes that changed. `WebWidgetHost` keeps each frame's own list by
its path of iframe indices and embeds child lists again after a delta. Each capture is named by
a generation unique to the frame's document; the host passes the generation it holds, and a
frame sends a delta only against the list it sent last, so a capture the host discarded after a
timeout is followed by a whole one. `LDTXWebWidgetWire.h` defines the binary layouts and the
flat C structures they decode into; a delta is validated whole before it is applied. `callAsyncJavaScript`
cannot return binary data, so the bytes travel as a string of UTF-16 code units, which measured
fastest. Strings (colors, font families, image URLs and text lines) travel in a separate table.
An item may carry an overflow clip in canvas pixels, with the radii of its rounded corners, which
the fragment shaders apply; a partial
frame that would move a clipped item is captured whole instead, because a delta carries no
clips. A group item says that the items after it, as many as it counts, are drawn into one
transparent layer composited at the group's opacity; their opacity is relative to the group's.
The capture sends a translucent layer that paints two items or more as a group, and a layer whose
opacity is animated as one at any opacity, so a fade still arrives as deltas that change the
group's opacity. An element that turns translucent outside a stacking context is captured whole.

The C decoder validates sizes, string indices and finite numbers. Swift additionally checks that
glyph lengths fit their line text. Decoded items and glyphs have no pointers, so the arrays can
be copied into GPU buffers as they are.

## Limits

The page is untrusted input. `WebWidgetHost.captureLimits` bounds each frame's capture as it is
decoded, and again the display list merged from a page's frames, including its iframes:

| Limit | Default |
| --- | --- |
| `maximumItemCount` | 20,000 items |
| `maximumGlyphCount` | 200,000 glyphs |
| `maximumStringTableByteCount` | 8 MiB, counted as two bytes per UTF-16 code unit |

The string table is checked before the payload is copied, and the header's item and glyph counts
before arrays are allocated for them. A capture over a limit throws
`WebWidgetError.captureTooLarge`, including from a child frame; other child-frame failures only
skip that frame.

`WebWidgetHost.frameTimeout`, 500 ms by default, bounds `renderFrame(at:)` and `advance(to:)`.
WebKit cannot interrupt a page's script, so a call that times out throws
`WebWidgetError.timedOut` and leaves the work to finish in the page; its result is discarded.

## Navigation and permissions

`WebWidgetHost` lets a frame navigate only to `https`, `http`, `data:` and `blob:` URLs,
`about:blank` and `about:srcdoc` (`WebWidgetNavigationPolicy`). Downloads, including responses
WebKit cannot display, are cancelled. `window.open` opens nothing, camera and microphone requests
are denied, and media needs a user action to play, which never comes. Logs keep URLs, page text
and script errors private.

## Drawing in LDTX

`LDTXProgramRuntime` turns display lists into overlay textures:

- `WebWidgetSessionPool`, owned by the Workspace window runtime, keeps one
  `WebWidgetOverlayRuntime` per saved Web Widget component, keyed by step name. Canvases never
  create or stop runtimes.
- Each canvas's overlay registry places its Web Widget steps and attaches them to the pool's
  `WebWidgetPublicationBoard`. A runtime publishes every frame to all attached entries, each with
  its own generation, and draws only while at least one is attached.
- `WebWidgetFramePacer` sets page time to `n × 1000 / frameRate` ms on a `ContinuousClock`, with `n`
  catching up with real time after late frames. A shown widget ticks, captures, draws and
  publishes; a hidden one only calls `advance(to:)`. One frame is in flight at a time.
- WebKit calls stay on the main actor. `MetalWebWidgetRenderer` runs on a dedicated serial queue:
  it draws items in paint order into a premultiplied RGBA8 canvas of the viewport size times the
  raster scale (2 when a canvas magnifies the widget and the canvas stays within 8,388,608 pixels,
  otherwise 1), then splits it into straight RGB565 color and R8 alpha as the last draw of the
  same pass, so the canvas stays in tile memory and is not stored. An outermost group's items are
  drawn into a transparent RGBA8 layer attachment of the same pass, also in tile memory, and a
  full-screen draw after its last item composites the layer over the canvas at the group's
  opacity in Core Graphics' 8-bit steps and clears it; a nested group's opacity is multiplied into
  its items. The item array is copied into an `MTLBuffer` as is.
- The capture sends square-cornered borders of one opaque color but different widths as the
  background and four filled side boxes, which WebKit paints the same way, and a solid outline
  as a transparent box with that border outside the element, its radius grown with it. Under an
  opaque background and borders, each outer shadow without blur is sent as a filled box under the
  element, grown by its spread and moved by its offset; around a square box that doesn't cover
  it, as the up to four parts of that box outside the border box. An inset shadow without blur in
  a square padding box is sent as the parts of the padding box outside the box moved by its
  offset and shrunk by its spread; a blurred one is sent as a shadow item marked inner over the
  padding box, whose mask the renderer draws as WebKit's `ShadowBlur` draws an inset shadow,
  tiled from a blurred template of the hole's edges where it fits, and fills the shadow's color
  through over the canvas in the shader. In a box with circular corners and borders of one
  width, a blurred inset shadow carries the padding box's radii; the renderer cuts a hole
  rounded by them less the spread, and clips the mask to the rounded padding box. A background clipped to the padding or content box is sent at
  that box, its radius shrunk by the inset, under the border on a transparent box marked
  layered. A square dashed or dotted border of one width and opaque color is sent as the background and the
  rectangles WebKit draws: a square at each end of each side, and dashes or square dots balanced
  between them. Where only some sides have a width, only they are sent, each its full length. Where
  every side differs in color from both its neighbors, each side is clipped to its quad between
  the outer and inner corners, and its corner squares, cut along the diagonals, are sent as
  polygons of its color. Double, dashed and dotted outlines are sent the same way around the outline box.
  A linear gradient along an axis whose colors change only at hard stops, all opaque, is sent as
  its constant segments over the padding box. Any other linear gradient of `rgb()` and `rgba()` stops at an
  angle or toward a side, with the default size, position, repeat and boxes, and square corners or circular ones that fit the box without a border,
  is sent as a gradient item: the padding box, the gradient line through its center, and the
  stops with their locations along the line, marked tiled when the box has a border, where
  WebKit paints it through a pattern of the padding box as the tile. Without a transform, the
  box is first snapped to device pixels, each edge rounded to the nearest, as WebKit snaps a
  background's area and lays its gradient out over the snapped box. A repeating linear gradient
  is sent as a linear one whose stops repeat back past the line's start and on past its end, as
  WebKit's style code repeats them before painting one ordinary gradient. A borderless box
  whose background has several layers, each a linear gradient that can be sent, sends each as a
  gradient item, the last listed first, as WebKit paints them. A color hint between
  opaque `rgb()` stops is sent as the nine stops WebKit's style code puts in its place, their
  colors on the hint's power curve, or dropped when it lies midway. For a repeating gradient, a
  period of no length,
  or one that would need more than 1024 repeated stops, sends none. A repeating radial gradient
  is sent the same way, its stops repeated out to the box's farthest corner and those before
  the center moved to it in the color there, which must lie between opaque `rgb()` stops. A
  radial gradient of a
  circle or an ellipse, sized by lengths or an extent keyword and centered at pixels,
  percentages or `calc(100% - pixels)`, is sent as one marked radial, with its center and radii,
  as WebKit sizes it, and its stops along the horizontal radius. A conic gradient of `rgb()` or
  `rgba()` stops in degrees or percent, from an angle in degrees and centered as a radial one, is
  sent marked conic with its center and starting angle, its stops outside a turn, and a
  repeating one's stops repeated over it, cut to the turn's ends in the colors there, where
  the cut lies between opaque stops. An
  element whose corners are square or circular and
  fit its box sends each blurred outer shadow as a shadow item of its border box, with the
  shadow's color, blur, offset and spread, the box's background color and its corner radii.
  Four alike elliptical corners that fit the box send their vertical radius too, which a
  shadow without spread draws its rounded shape with.
  Blurred shadows and those without blur are sent together in their order, the last listed
  first, or none when one of them can't be. A square box of one opaque color, without a border,
  a shadow or content, under a translation and a filter that is a blur alone, is sent as a
  blurred box: the renderer blurs it by a Gaussian of half the kernel WebKit sizes for the
  deviation, at least 2 CSS pixels, cut off at twice that, the horizontal pass kept in 8 bits. Each text shadow is sent as a copy of the line in the
  shadow's color, moved by its offset, under the line; a blurred one carries its blur, and is
  sent only under a translation, where the renderer draws Core Graphics' shadow of the glyphs,
  a run at a time, without the glyphs, as WebKit draws it. A double border or outline is
  sent as two borders a third of its width each, the inner one inset by two thirds. A square,
  opaque one is marked mitered, as is a square, solid, opaque border of one width whose sides
  differ in color under a translation, sent with each side's color: WebKit paints it as four
  sides, top and bottom first, each antialiased along its corners' diagonals, so the renderer
  covers the pixels those diagonals bisect with the horizontal side, then the vertical one, at
  half coverage each, as the two sides leave them.
- The capture sends items in WebKit's stacking order. Each layer (the root, a positioned element,
  or a stacking context: a transformed, translucent, isolated, fixed or sticky element, or a
  flex or grid item with a z-index) paints its background, its stacking contexts with
  negative z-indices, its contents outside other layers, and then its other layers by z-index.
  Layers that aren't stacking contexts leave theirs to the context holding them. A layer's
  contents are painted in phases: block backgrounds, floats, then text, images, inline boxes and
  inline blocks in tree order, an element's text among its children as in the document, then
  outlines. Floats, inline blocks, and flex and grid items are painted whole in their phase,
  flex and grid items in the order their `order` sets.
- Boxes are rounded-rectangle distance fields with fill, border and radius; the item transform is
  applied in the vertex shader, and opacity and clip in the fragment shader. A square-cornered box
  or image without a transform has hard edges, its box and border edges rounded to whole target
  pixels as WebKit snaps them, a translucent one composited in Core Graphics' 8-bit steps.
  Under a translation or scale without rotation, the box is snapped the same way before the
  transform, which can leave its edges between pixels: a square-cornered
  box covers each pixel as Core Graphics covers an axis-aligned rectangle, an opaque border
  painted as four side rectangles that overlap at the corners as WebKit paints them and a
  translucent one as their union, and a rounded one
  reads masks of its fill and border ring filled at its offset within its edge pixels and its
  scale. An image there covers its edge pixels by the same rectangle coverage, times the mask
  of its rounded clip, within a level of WebKit. A box under a rotation or skew, square or rounded,
  with an opaque or transparent background and a border of one color or none, without opacity, a
  clip or blending, is filled by Core Graphics through its map into a texture of the target
  pixels it touches, and drawn on them. Its local box is snapped to target pixels as WebKit snaps
  it and its radii scaled with it. A square border is filled over the background as four sides
  in fills of their own, opaque, or as the even-odd ring, translucent; under a rounded opaque
  border the background shrinks by a target pixel and the ring is filled over it, and a
  rounded translucent border is painted with its unclipped background into a layer clipped to
  the rounded box. These are within a level of WebKit, but for an opaque square border's outer
  edge, three levels lighter as the texture's 8-bit edges are composited. A box with a
  translucent background covers each pixel by its area inside the box, with a rounded one's arcs
  flattened into 32 segments. An image there without a border, clip, opacity or blending is
  drawn by Core Graphics through its map into a texture of the pixels it touches, high-quality
  interpolated and clipped to its rounded box when it has a radius, within a level of WebKit;
  other images ramp their edges linearly over a target pixel, multiplied at the corners, times
  the flattened area of their rounded clip, within four. A rounded box or image without a transform takes its coverage
  from masks that Core Graphics fills, as WebKit fills its snapped path: a rounded rectangle of
  its radii, each scaled by how much snapping resized the box on its axis, at most two radii and
  two pixels wide, whose corners and middle row and column
  stretch over the box, packed into a 1024² R8 atlas that is replaced when full. A borderless
  box whose corners differ is filled with each corner's radius and WebKit's Bézier corners;
  under a transform it keeps the distance field of its largest radius, and a bordered one its top
  left radius. A borderless untransformed box whose four corners share elliptical radii up to 60
  pixels sends the vertical radius too, and its mask is filled with both. An opaque border
  is the even-odd fill of the outer and inner rounded rectangles, whose radii are the outer ones
  less the border, and the background under it is shrunk by a target pixel, as WebKit avoids
  bleeding. A translucent border over a background is painted with the background into a layer
  clipped by the box's path, and so is one marked layered, whose background is sent apart
  clipped to the padding or content box; without a background, its ring is filled alone. Boxes
  read the canvas pixel under them and blend in the shader, so such a box's background and
  border are composited in Core Graphics' 8-bit steps, as text is.
- Text lines are rasterized with CoreText into textures cached by line, font, size, weight, style,
  color, power-of-two raster scale, cluster offsets and pixel phase, up to 64 MiB. A texture
  spans only the columns its glyphs' ink can reach, up to 16384 pixels wide and 4096² pixels in
  all, so text in a wide box is drawn; text itself too large for one is drawn at the highest
  lower raster scale it fits, sampled up. Each texture is cropped to its drawn pixels and a blank pixel around them: an 8-bit
  coverage texture array, whose slice k holds at each pixel the k-th glyph drawn over it, and a
  premultiplied RGBA texture for color glyphs such as emoji. The CSS family
  list is resolved in order, generic families map to system fonts, and CoreText falls back per
  character. The capture splits text into extended grapheme clusters (`Intl.Segmenter`), so an
  emoji sequence with a skin tone modifier, a variation selector, a flag or a ZWJ stays one
  cluster; a cluster longer than 255 UTF-16 code units, which one glyph length can't hold, is
  split into code points. In a line that is not typeset, each cluster is drawn at the `glyph.x` WebKit laid it out at. Spaces
  that survive white-space collapsing are captured too but not drawn, so a line's CoreText
  layout matches WebKit's.
- `glyph.x` comes from a client rect, which floors a cluster's offset within its text box to a
  whole CSS pixel. When CoreText's layout of the whole line, with synthetic bold's wider advances,
  puts the cluster inside that pixel, the cluster is drawn at CoreText's fractional offset, as
  WebKit draws it; otherwise at `glyph.x`. That layout gives a space, tab, line feed or no-break
  space the font's own advance, as WebKit does, so kerning between a space and the next glyph,
  as in Chalkduster's " A", is not applied.
- A typeset line starts at its first cluster's rect, unless it keeps a leading space or its row
  starts within the pixel after that rect. A span's text there starts at the row, since the
  client rect floors the cluster to a whole CSS pixel and WebKit draws its glyphs from the row.
- The font is made at the CSS size and drawn on a scaled context, so variable fonts such as the
  system font pick the optical size and tracking WebKit uses. The system font's weight axis is
  set to the CSS weight itself, as WebKit's `preparePlatformFont` sets it, rather than left at
  the named instance its weight trait matches, so weight 300 draws at 300, not Light's 274.
  `ui-monospace`, `ui-serif` and `ui-rounded` are the system font in its monospaced, serif and
  rounded designs, as WebKit's `createSystemDesignFont` makes them.
  The baseline is the line box's
  bottom minus WebKit's descent (WebKit's ascent can exceed CoreText's), rounded to the nearest
  raster pixel as WebKit rounds it. WebKit's descent is CoreText's, the OS/2 typo descender for
  fonts with a MATH table, and at least 3 pixels for Hiragino fonts with a line gap of 3 or
  more, which moves small Hiragino text up to 1.5 CSS pixels higher.
- When an item's transform maps raster pixels one to one onto target pixels, its texture is
  placed on whole target pixels and the item's subpixel phase, kept in 1/1024 target pixels, is
  drawn inside it, so Core Graphics quantizes each glyph and synthetic bold impression to the
  device pixels WebKit uses.
  Glyphs are drawn with `CTFontDrawGlyphs` and the line's x origin goes into the glyph positions,
  as in WebKit: a fractional translation in the text matrix resamples color bitmap glyphs such
  as emoji. Under a translation, WebKit keeps the horizontal fraction as that phase but lands
  the baseline on whole device pixels, so the vertical translation is rounded first. Under a
  scale, rotation or skew, the line is rasterized under its transform into a texture of target
  pixels over the columns its ink reaches, with its baseline on whole device pixels of the page
  in layout, and drawn without the transform. Glyph origins are quantized to subpixel positions under a
  scale, but not under a rotation or skew, as in WebKit. A line too wide for a texture there is
  drawn from a lower raster scale under the transform instead.
- Core Graphics draws a glyph from one of n bitmaps per device pixel, n = min(5, ⌈(100/3) / s⌉)
  for a font of s device pixels, and moves it by whole pixels (docs/web-widget-display-list.md,
  H10). Each glyph impression is drawn once per font, glyph, color, scale and bin, and lines are
  assembled from those rasters, so a line drawn again at another phase, as moving text is,
  draws no glyph anew. A line's clusters, with their glyph runs, and the order and styles its
  glyphs are placed in the atlas with, are laid out once for all of its phases.
- A line drawn pixel for pixel is not drawn into a texture: its glyph rasters are kept in one
  R8 atlas, and the line is one instanced draw of its glyphs in the order the coverage slices
  keep, each composited as one slice. Its glyphs land on whole target pixels at any phase, and
  glyphs past the line's box are drawn rather than clipped to its texture. Color glyphs, which
  Core Graphics moves by whole pixels horizontally but resamples vertically, are kept once per
  glyph in an RGBA atlas with the fraction of a pixel at which each one jumps right, and drawn
  before the line's outline glyphs. The baseline is rounded to a whole device pixel, so a
  line's vertical phase never moves a color glyph within a pixel; a glyph placed off the pixel
  grid within its run makes the line keep its texture (docs/web-widget-display-list.md, H39,
  H40). Such a line is kept with its layout at the last phase it was placed at, not in the
  line cache, so a moving line does not fill the cache with phases.
- Text is composited as Core Graphics composites it over WebKit's page. Coverage is drawn in the
  opaque text color, because Core Graphics' font smoothing, which WebKit leaves on, thickens
  glyphs by the luminance of their color: at 12px, white text carries about 15% more ink than
  black. Text with `-webkit-text-stroke` is sent as its line marked unsmoothed, with the stroke's
  width, and a copy over it marked stroked, in the stroke's color, with the stroke's width. Both
  are rasterized glyph by glyph off the atlas at their exact subpixel positions, the first filled
  without font smoothing and the second stroked, as WebKit draws stroked text. WebKit fills and
  strokes in one call, where Core Graphics gives the fill only what fill and stroke together
  cover beyond the stroke, so the first covers (u - s) / (1 - s), rounded up, of a pixel the
  union covers u of and the stroke s of. The text fragment shader reads the canvas pixel under it (programmable blending) and
  applies each glyph in 8-bit steps. Opaque black is floor(d (255 - a) / 255). Any other opaque
  color c divides c a and d (255 - a) by 255 on their own as n + floor(n / 256) + 1 in 1 / 256
  steps and floors their sum, so it rounds up where an exact division would leave 254 / 255. A
  translucent color rounds its premultiplied color, effective coverage and terms. The color's
  alpha is rounded to 8 bits with halves away from zero, as Core Graphics rounds it, so 0.7 is
  179. These match Core Graphics for every color component, coverage and destination level.
- Core Graphics composites each glyph over the page on its own, so where glyphs overlap, as
  synthetic bold impressions, touching serifs, antialiased edges and combining marks do, it
  rounds once per glyph. The rasterizer draws each glyph on its own in WebKit's order, a run of
  glyphs in one font at a time and each run one impression at a time, the one at d / 2 twice, and
  the shader composites the slices in order. Regular text usually needs two slices and synthetic
  bold about seven; past eight, further glyphs are merged into the last slice. Color glyphs are
  blended as is, which rounds as Core Graphics draws images.
- The pixel comparison (Verification) matches WebKit at 2x exactly on 98 of its 105 lines:
  black, colored and translucent text on white, black, gray and blue pages from 12px to 48px,
  regular, synthetic bold at alphas from 0.1 to 0.7, synthetic oblique, Times, Hiragino, CJK
  fallbacks, kerned pairs and emoji. In synthetic bold oblique Chalkduster, one pixel of "3"
  differs by up to 2 / 255 where Core Graphics, drawing the same glyphs, matches LDTX.
- `WebWidgetColor` parses `rgb()`, `rgba()`, `transparent`, `color(srgb …)` and
  `color(display-p3 …)`. Other syntax is drawn transparent and logged once.
- Images are drawn from textures that `WebWidgetImageCache` keeps by `currentSrc`, stretched over
  the item's box under its rounded-corner mask, with the same transform, opacity and clip as
  boxes. An image upright on whole device pixels is drawn from a copy resampled to them by Core
  Graphics at high interpolation quality, as WebKit draws it, kept up to 64 MiB; other images
  are sampled bilinearly. A source not seen before is fetched in the background with an ephemeral `URLSession`
  that sends and keeps no cookies; frames drawn before it is ready skip it. Only `https`, `http`
  and `data:` sources are fetched. A download stops once it exceeds 16 MiB, and ImageIO reads the
  pixel size before decoding, rejecting either side over 16384 pixels or more than 4096² pixels
  in all, so a decoded image takes at most 64 MiB. Only the first frame of an
  animated image is decoded. Decoded textures are kept up to 128 MiB, least recently used first
  out. A failed or rejected source is logged privately and not fetched again.
- Gradient items are drawn from textures that `WebWidgetGradients` fills with Core Graphics, as
  WebKit fills them, keeping the 32 drawn most recently. Opaque stops are a Core Graphics
  gradient. Translucent stops are a shading whose function interpolates them premultiplied, as
  WebKit does, with their alpha in 8 bits, as WebKit keeps an `rgba()` color's. Under a translation and scale, the texture covers the target pixels the box
  touches, with the box clipped at its place among them, and it is drawn on them without the
  item's transform. Under a rotation or skew it covers the target pixels the rotated box
  touches, and the gradient is drawn there through the item's map, clipped to the box twice as
  WebKit clips a background and then fills it, so its edges are covered as WebKit covers them.
  A rounded gradient sends its corner radii, and its texture is clipped to the box, to WebKit's
  rounded path of the box in the item's units, and to the box again, as WebKit clips a rounded
  background and then fills its rectangle.
  Core Graphics dithers a
  gradient the same wherever the box lies, so these match WebKit exactly, except inside a
  border. There WebKit fills a tile along an axis only one CSS pixel deep and repeats it, and a
  tiled item's texture repeats such a strip the same way, but WebKit's strip is dithered
  otherwise than Core Graphics dithers it, by up to 2 levels. A radial gradient is a circle of
  its horizontal radius in a context scaled about its center to the vertical one, as WebKit
  draws it; inside a border WebKit's pattern dithers it otherwise, by up to 3 levels. A conic
  gradient is drawn with `CGContextDrawConicGradient` a quarter turn back about its center, as
  WebKit draws it. The angles Core Graphics gives its pixels depend on where they lie among the
  context's device pixels, counted from its bottom left, so under a translation and scale it is
  drawn in a context whose device pixels are the target's and cut out at its box, as WebKit
  draws it in its layer, under a rotation or skew through the item's map. WebKit
  interpolates translucent stops premultiplied, through an option Core Graphics doesn't publish,
  so under a translation and scale they are drawn as two opaque conic gradients, of the stops'
  premultiplied colors and of their alpha, whose pixels make the premultiplied ones; they are
  within a level of WebKit's.
- Shadow items are drawn from textures that `WebWidgetShadows` fills as WebKit's
  `ShadowBlur` fills them in an unaccelerated context, keeping the 32 drawn most recently. The
  blur runs in CSS pixels at any scale, as three box blurs per axis in 8-bit fixed point, which
  leave a layer's last row unblurred down the column as WebKit's do. A box
  at least as wide and high as its template, four blur edges plus the larger corner radius on
  each side plus one pixel, is drawn from that template blurred and colored, whose eight pieces
  Core Graphics scales around a center filled with the color. A smaller one blurs a layer of its
  own shadow that masks the color. Rounded corners grow by the spread and are filled as WebKit's
  path fills them. Neither paints inside the box. A square box is clipped out without
  antialiasing, a layout unit inside it under an opaque background where target and CSS pixels
  differ; a rounded one is clipped out the same way under such a background, and antialiased
  otherwise. Only shadows under a translation and
  scale are drawn, on the target pixels they cover. They match WebKit within 3 levels, where
  Core Graphics scales the template's pixels a level or so otherwise at their joins.
- Output textures rotate through a pool of three. One is reused only once no store, snapshot or
  compositor command references it.
- A frame whose list, size and scale equal the last frame's returns the last output without
  rendering, provided the last frame drew every image it named. The kept output holds a
  reference, so the pool does not reuse it meanwhile.
- Each pooled output remembers the frame it holds once a render has drawn every image of it. A
  frame drawn into an output that holds one with the same item count, size, scale and canvas
  color compares the lists item by item: item bytes apart from string and glyph indices, the
  strings those indices name, and the glyphs. Changed items' extents, old and new, are joined
  into one rectangle of target pixels. If it covers at most half the target, the output keeps
  its pixels and only the items that touch the rectangle are drawn, scissored to it. A renderer
  that keeps its canvas for tests always draws in full.
- Each runtime reports a `WebWidgetRuntimeStatus` (loading, running, or retrying after a number
  of consecutive failures). `WebWidgetSessionPool` is observable, so the Inspector reads the
  status through `WorkspaceRuntimeActions.webWidgetStatus(internalID:)` and updates as it changes.
  `reload(named:)` loads a runtime's page again from the start; it changes nothing in the
  Workspace.

Text drawing is being redesigned to set whole lines with CoreText inside WebKit's layout instead
of placing each cluster at WebKit's position. See the draft [Web Widget Text](web-widget-text.md).
The display list itself is being redesigned into typed property and content tables drawn in
the order of a separate Ordering Array, with 3D transforms, paint order and group opacity. See
the draft [Web Widget Display List](web-widget-display-list.md).

## Limitations

- Group opacity is drawn as one layer only for the outermost group: a translucent layer nested in
  another has its opacity multiplied into its items, each composited in a layer of its own, so
  its overlapping items show through each other. Child frames' items are drawn after their
  parent's, outside its groups.
- Clips are axis-aligned bounding boxes. `overflow` clipping is applied by the capture: square
  boxes without a border are cut to it in their own coordinates, items wholly outside it are
  dropped, and other items it cuts, an element's own text by its own overflow included, carry it
  in canvas pixels. A rounded clip carries its padding box's corner radii, also cut into by
  items inside its box that reach a corner. The shaders read its coverage from a mask that Core
  Graphics fills with WebKit's path and multiply it into the coverage of each fill they
  composite, matching WebKit, where several rounded clips meet only at the corners they share. Clips made under a rotation or skew are not applied to items
  they cut. Under `text-overflow: ellipsis` the capture cuts a block's overflowing line, in its
  own text and its inline descendants', at the clusters that end before the ellipsis, sends the
  ellipsis in the block's font and color, and drops the text after it. Under `-webkit-line-clamp`
  the last line kept ends with the ellipsis, cut to make room if needed. Other lines are not
  cut.
- Solid, double, dotted and dashed underlines, overlines and line-throughs are sent as boxes
  with each line, at WebKit's positions with automatic or pixel offsets and thicknesses. A
  line-through is placed from the text box's unrounded top, which WebKit lays out in floats and a
  client rect rounds to a LayoutUnit. Under a transform a line's origin is snapped through its
  map in device pixels, as WebKit's graphics context snaps it; under a scale or a rotation it
  goes into the map's translation, where the renderer doesn't snap it again. Rotated lines differ
  slightly at their edges. A solid, double, dotted or dashed underline without a transform over
  characters that may reach it is sent marked, and the renderer cuts it around the glyph
  outlines' ink as WebKit skips it, laying dashes out again in each part; other lines whose
  characters may reach an underline or overline get none. Decorations are placed from the
  font's rounded raised ascent. A wavy underline without a transform is sent as a wave item: the
  renderer strokes WebKit's cubic Bézier waves, a 4.5th of the font size long with control
  points 1.5 / 16 of it above and below, a CSS pixel below a solid underline's place, clipped
  with its ends on target pixels, and fills the color through that mask, whole over descenders,
  as WebKit strokes it. Other wavy decorations get none.
- Per-cluster text measurement, still used for specially spaced text, dominates capture time on
  pages with such text whenever its line boxes change.
- A change made only through CSSOM (`insertRule`, a rule's declarations, adopted style sheets)
  while transforms animate appears at the next full capture, up to 60 captures later.
- Canvas, video, SVG and pseudo-element content are not captured, except, before an element's
  first text, an inline `::before` string in the element's own font, sent as a typeset line that
  ends where that text starts, after its last text, an inline `::after` string in its font, sent
  as a typeset line from where that text ends when it fits before the content edge, either only
  without text shadows or decorations, and an empty inline-block `::before` with a size and an opaque
  background, sent as a box on the text's baseline. Of list markers, only an outside disc, square or
  decimal, roman or alphabetic number in the item's font, before text at the item's content edge, is drawn: a disc as
  a circle where WebKit fills it, sized and placed from the font's ascent in floats, the ascent
  taken in 2048ths of the em where the canvas's measure allows, a square as the disc's rectangle
  filled, a number of an ordered list counted from its start, written as its counter style writes
  it (roman numerals from 1 to 3999), as text in tabular figures starting its advance, snapped to device pixels, before the content edge.
- Other list markers, blurred text shadows under a scale, rotation or skew, filters other than a
  blur, a drop shadow or a color filter of a lone box, and clip paths
  other than a circle or an inset rectangle with one radius, which are sent as rounded clips of
  the element and its descendants, are not drawn. A border's side colors are drawn only on an opaque border of one width under
  a translation whose sides are solid, inset or outset, square or rounded with one circular
  radius, an inset or outset side shaded as WebKit shades it in single precision; any other
  draws in its top side's color. Rounded sides are split by their corners' diagonals,
  antialiased only where neighbors differ in color. A square, opaque groove or ridge border of
  one width under a translation is drawn as two seamed mitered borders, its outer half as deep
  as half its width rounded up to device pixels and its inner half, shaded as inset and outset
  sides the opposite ways round and antialiased along every corner's diagonal; other groove and
  ridge borders are drawn solid.
- A `url()` background image repeated at a size in pixels from the padding box's corner, over a
  square box without a border that its tiles cover exactly, is sent, without a transform, as one
  image item over the box marked tiled with its first tile, which LDTX fills with Core Graphics's
  tiling, and under a transform as image items, one a tile, drawn as images are. Either way the
  interpolated pixels are within two levels of WebKit's, which no Core Graphics bitmap drawing
  reproduces. A gradient sized, placed and repeated the same way is sent, without a transform,
  as a gradient item for each tile, laid out over the tile; WebKit dithers the tiles of its
  pattern otherwise than Core Graphics dithers a gradient, by up to 4 levels. One sized in
  pixels and not repeated, placed at pixels or percentages so that its tile lies inside such a
  box, is sent as one gradient item over the tile, which matches WebKit exactly. Other
  background images are not drawn.
- An untransformed box with a dashed or dotted border of one width and one `rgb()` color on
  every side and one circular corner radius wider than the border, without a background or
  with an opaque `rgb()` one, is sent as a dashed border item over the snapped box carrying
  that background. LDTX draws it as WebKit does. Inside a layer clipped to the rounded box,
  it fills the box with the background. Then within the ring, each side strokes the whole
  outer path in its own quad, dashed three widths long, or one for dots, with the gaps grown
  to even out the dashes. It is within a level of WebKit, at edge pixels.
  A dashed or dotted outline of an `rgb()` color around such a box, its corners alike, is sent
  the same way around the outline box, its radius grown by the offset and the width, as WebKit
  strokes it with the border's procedure.
- An untransformed box with a solid border whose visible sides share one `rgb()` color but
  differ in width, its corners each one radius in pixels that fit the box, without a background
  or with an opaque `rgb()` one, is sent as a ring item over the snapped box carrying its
  corners' radii, its sides' widths and that background. LDTX paints it as WebKit does. Inside
  a layer clipped to the rounded box, it fills the box with the background. Then, clipped out
  of the inner rounded box, whose radii are the outer ones less the adjacent widths, each
  visible side fills the box within its quad. Where the inner and outer corners meet, its
  antialiased fringe is stronger than WebKit's, by up to 35 levels.
- An untransformed, opaque, borderless square box of an `rgb()` color without children, under a
  `polygon()` clip path whose points lie inside its border box, is sent as a path item: the
  polygon's vertices and the color, filled by Core Graphics under the nonzero rule on whole
  target pixels, which matches WebKit exactly.
- A border image of one linear gradient along an axis, sliced at a number without `fill`,
  stretched over the border widths without outset, on a box without a background image, is sent
  as the box without its border and a gradient item for each of the eight regions the image
  paints, the gradient's line mapped from the border box to the region as the region's slice is
  stretched. Other border images are not drawn, and their boxes draw their borders.
- A linear gradient background clipped to the text of an element holding only a text node,
  without a border, rounded corners, opacity or overflow clips, is sent as WebKit paints it: a
  group of the text in black, then the gradient over the element's snapped box,
  marked to be composited source in, into the group's layer, which is composited over what lies
  under it. Other backgrounds clipped to text are not drawn.
- A lone square box of an opaque color without a border, a background image, a shadow, a filter,
  blending or content, under one `linear-gradient()` mask sized, placed and repeated by default,
  is sent as WebKit paints it: a group of the box, then the mask's own gradient over the box
  snapped to device pixels, marked to be composited destination in, its alpha multiplying the
  group's layer. Under opacity or an overflow clip, where a group can't hold it alone, it is sent
  as the gradient of its color that the mask's stops give, each stop's color the box's at the
  stop's alpha, a level off WebKit's under translucent stops. Other masks are not drawn, and their
  boxes are drawn unmasked.
- An SVG `<circle>`, an `<ellipse>` without a stroke, sent as a circle of its horizontal radius
  under a vertical scale, or a `<rect>` whose corners are circular, filled with one opaque color,
  with no stroke or a solid opaque one, mitered and undashed, which becomes a border as wide as
  the stroke on a box grown by half its width, and without a transform, a view box, a filter, a clip or a mask on it or the
  SVG elements around it, is sent as a box with its corner radius, a circle's half its side, and
  filled as boxes are. Untransformed, it is placed by a translation, so that its edges are
  covered where they fall rather than snapped to whole target pixels as a CSS box's are, as WebKit
  fills SVG shapes. Other SVG content is not drawn.
- A lone opaque box without a border, a shadow, opacity, blending or content under a
  `grayscale()`, `sepia()`, `saturate()`, `hue-rotate()`, `invert()`, `brightness()` or
  `contrast()` filter, or a list of them, is sent in its filtered color, each function applied to
  the 8-bit result of the one before, as WebKit's software applier does: a matrix without
  intercepts as vImage multiplies it, each entry truncated toward zero to a 256th and the
  weighted sum floored after dividing by 256, and one with intercepts (invert and contrast) in
  single precision, rounded to the nearest byte, halves to even, and clamped.
- A filter of one `opacity()` function, a number or a percentage, multiplies the element's
  opacity, which LDTX composites as it does `opacity`; a box under it matches WebKit exactly.
- Of `mix-blend-mode`, only `multiply` and `screen` are drawn, and only on a lone box of an opaque
  color without a border, a shadow, opacity, a filter or content, multiplied with the canvas under
  it or screened over it, the two added less their product, in 8-bit steps. Other blend modes and
  other blending elements are drawn as if they blended normally.

## Verification

```sh
swift test --package-path Packages/LDTXWebWidget
```

The host tests load a real page in WebKit and need a logged-in macOS session. The `golden_gate`
CI job runs the whole package, host tests included.

The app-hosted `WebWidgetResourceHostedTests` checks that the package's scripts resolve from the
resource bundle embedded in `LDTX.app`.
`WebWidgetOverlayHostedTests` runs a `data:` page through the pool and a canvas's overlay
producer in the app host. `WebWidgetRendererIntegrationTestSuite` and
`WebWidgetRuntimeIntegrationTestSuite` in `LDTXModuleTests` draw fixed display lists and drive
runtimes with a stand-in page session, without WebKit.

`WebWidgetPixelComparisonHostedTests` is the yardstick for drawing text, boxes and images as
WebKit does. It lays out a corpus of text lines, and of square and rounded boxes and images, in
WebKit, draws the captured display list on the canvas at 2x and compares the RGB of every line
with WebKit's snapshot. WebKit's pixels depend on the macOS
release and its fonts, so it runs only when asked:

```sh
TEST_RUNNER_LDTX_WEB_WIDGET_PIXEL_COMPARISON=1 xcodebuild test \
  -project LDTX.xcodeproj -scheme LDTXAppHostedTests \
  -only-testing:LDTXAppHostedTests/WebWidgetPixelComparisonHostedTests \
  -resultBundlePath /tmp/web-widget-pixels.xcresult
xcrun xcresulttool export attachments --path /tmp/web-widget-pixels.xcresult \
  --output-path /tmp/web-widget-pixels
```

The sandboxed app host can't write outside its container, so the test attaches its output to
the result bundle: `report.tsv` (each line's largest channel difference and the pixels that
differ), `diffs.tsv` (every differing pixel) and the RGB of each line that differs, from both
sides; the export's `manifest.json` gives each file's attachment name. A line must match
WebKit exactly unless the test's `baseline` lists it, and then by no more than listed. A line
that does better than its baseline fails too, so a change that improves the drawing tightens
the baseline, and its diff shows the improvement.
