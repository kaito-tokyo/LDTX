<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget

`Packages/LDTXWebWidget` runs web overlays, such as StreamElements widgets, as a source of
display lists that LDTX draws itself. WebKit runs the page; WebKit's pixels are not used.
The macOS-only package defines the C target `LDTXWebWidgetWire` (the display list wire format
and its decoder) and the Swift target `LDTXWebWidget` (the WebKit host and page scripts).

## Host-driven time

The page runs in a WKWebView that is never on screen, so WebKit treats it as hidden: it does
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

Media playback (`<video>`, audio) is outside the virtual clock: it runs on real time. Audio runs
only in a host that captures it (see [Audio capture](#audio-capture)). In any other host the view
is not in a window, and WebKit interrupts audio there: every `AudioContext` stays `interrupted`
with `currentTime` at 0, `<audio>` elements never advance, and `resume()` and `play()` neither
resolve nor reject.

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
text before the node.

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
transform with depth. CSSOM writes are not seen, so every 60th capture is full.

## Wire format

A frame's capture is version 16 of the wire format ([Web Widget Wire Format](../../LDTXWebWidgetWire/docs/web-widget-wire-format.md)):
typed tables of records and an Order that draws them. It is sent whole, or as a delta when it was
a partial frame, which patches the transforms and placements of the elements that moved or faded.
Elements that are animated keep a placement of their own for this. `WebWidgetHost` keeps each
frame's tables by its path of iframe indices and resolves them into draw items again after a
delta, with each child frame's items where its iframe is. Each capture is named by a generation
unique to the frame's document; the host passes the generation it holds, and a frame sends a
delta only against the list it sent last, so a capture the host discarded after a timeout is
followed by a whole one. `callAsyncJavaScript` cannot return binary data, so the bytes travel as a
string of UTF-16 code units, which measured fastest. Text lines, font families and image URLs
travel in a separate table of strings; colors are 32-bit RGBA, parsed once per distinct computed
color in the capture.

The C decoder validates the whole message before applying any of it. Swift additionally checks
that glyph lengths fit their line text. Draw items and glyphs have no pointers, so the arrays can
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

## Loopback fetch

WebKit blocks `http://localhost` from an `https` page as mixed content, so a widget could not
reach local tools such as a speech engine. `loopback-fetch.js` runs in the page world of every
frame at document start and wraps `fetch`: a call whose URL is `http` on `localhost`, a
`*.localhost` name, `127.0.0.1` or `[::1]` is posted to the `ldtxLoopbackFetch` message handler,
and every other call goes to the page's own `fetch` unchanged. Only `fetch` is relayed;
XMLHttpRequest, WebSocket, media elements and workers are not.

`WebWidgetLoopbackFetch.request(for:policy:)` decides natively whether the request goes; the
script's check only routes. It must be `http` to a loopback host without user info, and its port,
80 when absent, must pass `WebWidgetHost.loopbackPolicy`: `.deny`, `.ports(_:)` or `.allowAll`,
which is the default. The runtime sets it from the saved `loopback_fetch_access` and
`loopback_fetch_ports` when it starts and again on every saved change, without reloading the page,
since the policy is read for each request. A `*.localhost` name is sent to `localhost` without DNS. The request is sent
by an ephemeral `URLSession` with the page's method, headers and body, but without `Origin`,
`Referer`, cookies or the page's `Host`. A redirect fails the request instead of being followed,
`Set-Cookie` is removed from the response, and a request or response body over 16 MiB fails it.
Bodies cross the message handler as base64.

The script builds a `Response` from the reply, with the request's URL. A refused or failed
request rejects with a `TypeError` whose message gives the reason, an error status resolves like
any response, and aborting the request's signal rejects at once while the native request runs to
its end. Each relayed request is logged with its port and status public, and its method and path
private.

## Audio capture

A `WebWidgetHost` made with an `audioOutput` captures the audio its page plays instead of letting
it reach the speakers. The app makes such a host for a widget whose saved `captures_audio` is on
(see [Audio in the Program](#audio-in-the-program)). Other widgets stay silent.

WebKit lets audio run only in a view that is in a window, so such a host keeps its view in a
borderless window that is never ordered on screen and stays out of the Window menu, window
cycling and state restoration. Media may start without a user gesture there
(`mediaTypesRequiringUserActionForPlayback` is empty), because its sound goes only to the
capture.

`audio-capture.js` runs in the page world of every frame at document start:

- `AudioContext` (and `webkitAudioContext`) is replaced by a subclass. Each context is a
  stream. Its `destination` is a gain node that feeds an `AudioWorklet` with no outputs, loaded
  from a blob URL, and the real destination receives nothing from the page.
- The worklet sends chunks of 1,024 interleaved stereo Float32 frames, numbered by the context's
  own frame counter. It sends silence while nothing is connected, so a stream's frames stay
  contiguous while the page is quiet. The page world base64-encodes each chunk and posts it to
  the `ldtxAudioCapture` handler.
- Media elements are routed through `createMediaElementSource` into one capture context of the
  frame, when `play()` is called or, for autoplaying elements, when they fire `play`. Cross-origin
  media without CORS is tainted and arrives as silence. An element routed this way cannot be
  routed again by the page, so a page that calls `createMediaElementSource` after `play()` gets
  an `InvalidStateError`.
- WebKit throttles the audio rendering of a page that has played nothing audible for about 30 s:
  the context then loses 1–3 % of real time. A signal of gain 0 does not count as audible. Each
  context therefore sends a constant 1e-6 (-120 dBFS) to the real destination.
- A context that is not running is resumed on every tick, which counts as a user gesture,
  unless the page suspended it itself. Closing a context ends its stream.
- WebKit sometimes stops a media element whose output goes through Web Audio right after a seek,
  most often when a loop wraps: `currentTime` stays put while the element is not paused, has
  data (`readyState` of at least `HAVE_FUTURE_DATA`) and fires neither `waiting` nor `stalled`,
  and seeking again does not start it. In tests in a plain `WKWebView`, most of eight one-second
  loops routed this way stopped within a minute, a few of them even without Web Audio, and
  showing the window did not help. `pause()` followed by `play()` starts the element again, so
  on every tick a playing element that has not moved for one second of audio time, measured on
  the clock of a running context because page time does not run on its own, is restarted that
  way. The page sees the `pause` and `play` events this causes.

`WebWidgetAudioCapture` treats every message as untrusted. Malformed messages are dropped, and so
are:

- chunks of more than 4,096 frames;
- rates outside 8–192 kHz;
- streams beyond eight per host;
- chunks that would exceed 1.1 times real time over about a second.

Samples are made finite and clamped to ±4. A stream that sends nothing for 5 s, or whose page
navigates away, ends.

Each chunk gets a host time in nanoseconds of `CLOCK_UPTIME_RAW`. Arrival times jitter by tens of
milliseconds, so `WebWidgetAudioClock` fits a line to the last 10 s of arrivals against frame
numbers:

- The line is fitted again through the arrivals within 5 ms of the earliest one.
- Its rate is kept within 200 ppm of nominal.
- It is moved down to the earliest arrival.

The line at a chunk's first frame is the time the earliest-arriving chunks would have started.
It moves a little with every arrival, by up to a few tenths of a millisecond on real streams. The
audio engine follows a contiguous input whose times move against its frames as clock drift, and
repeats or drops one frame for each frame of it. Each of those is a small click, so chunk times do
not follow the line directly:

- A run's first chunk takes the line's time, and each later chunk follows the previous one by its
  nominal duration.
- The times move toward the line only by as much as it strays more than 2 ms from them.
- During the first 2 s of a run, while the line still finds the least delayed arrivals, they move
  that far at once. After that they move by at most 500 ppm of elapsed time, which follows real
  drift between the stream's clock and the host clock.

A chunk's time is therefore within about 2 ms of the line. Captured chunks of a page with two
streams were replayed through the engine. When each chunk took the line's time, the engine
repeated or dropped a frame 51 and 68 times in 40 s, about once a second for the whole stream.
With contiguous times, three of four 60 s captures had none. In the fourth, whose first chunk
arrived 2.5 ms late, the streams had 31 and 36 in their first 6.5 s and none after that.

The estimate starts again, and marks the chunk discontinuous, when:

- frames skip;
- a chunk arrives more than 50 ms before the line;
- chunks arrive more than 50 ms after it for a second, which is how a throttled context looks.

The page cannot move these times earlier than its messages arrive.

Chunks and stream endings reach `audioOutput` on one serial queue per host, in arrival order.

### Audio in the Program

A widget's audio reaches the Program through a `.webWidget` audio channel that names the widget's
step. The render graph adds one, named `v4-` and the widget's internal id, for each Web Widget whose
`captures_audio` is on, after the Audio Input Devices. Its gain and mute are the Workspace
preferences keyed by that id, which validation accepts for a Web Widget as for an Audio Input
Device. `WebWidgetSessionPool` gives each runtime whose `WebWidgetComponent.capturesAudio` is on a
`WebWidgetAudioFeed`. Turning `capturesAudio` on or off starts the widget's page again, because a
host captures from its start or not at all.

- **Slots:** each widget has four pushed-stream inputs in the Workspace audio engine
  (`Packages/LDTXAudioKit/Sources/LDTXAudioKitCore/docs/audio-monitor.md`), opened at 48 kHz. A channel routes all four with the channel's gain
  and mute, so the routes stay the same while the page opens and closes streams.
- **Streams:** the feed gives a stream the first free slot at its first chunk and keeps it until
  the stream ends. A stream at another rate reopens its slot at that rate; the slot keeps its
  input ID, and what it is pushed until the engine reopens it is lost. Streams beyond four are
  dropped until a slot frees.
- **Delivery:** chunks are pushed from the host's audio queue, so the main thread is not involved.
  A slot that no bus or Monitor routes is removed, and pushes to it are dropped.
- **Level:** the channel's level is the loudest of its slots. Like an Audio Input Device, it is
  heard in the Monitor only when selected there; the selection shares the local state's set of
  monitored ids.
- **Retire:** retiring the runtime removes the widget's inputs.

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
  same pass, so the canvas stays in tile memory and is not stored. The item array is copied into
  an `MTLBuffer` as is.
- Boxes are rounded-rectangle distance fields with fill, border and each corner's elliptical
  radii; the item transform is applied in the vertex shader, and opacity and clip in the
  fragment shader. Under an opaque border the background stops at the border's inner edge.
- Other paintings are painted with Core Graphics into premultiplied RGBA8 textures, cached by
  painting, power-of-a-quarter-octave scale and pixel phase up to 64 MiB, and drawn as quads in
  the item's space under its transform, opacity and clip: borders whose sides differ in width,
  color or style (the sides meeting on their corners' diagonals; double, groove and ridge
  borders as two bands; inset, outset, groove and ridge sides shaded as WebKit shades them),
  dashed and dotted borders (fitted between their corners as WebKit fits them), outer and inset
  box shadows (blurred by three box blurs), and linear, radial and conic gradient backgrounds,
  repeating ones included. A box paints its outer shadows, its background color, its gradients
  bottom layer first, its inset shadows and its border, in that order, and a rounded box's
  gradients are cut by a clip of its own.
- Text variants are painted the same way, from glyphs laid out as the text rasterizer lays
  them out: blurred text shadows, `-webkit-text-stroke`, underlines that skip the glyphs they
  cross, and `text-emphasis` marks. A line paints its shadows, the one listed last first (a
  shadow that is not blurred is a copy of the line in the shadow's color), its underlines and
  overlines, the line, its stroke, its emphasis marks and its line-throughs, in that order.
  Decorations come from the element and the inline elements it lies in, up to the nearest block,
  each placed from the line's baseline on a device pixel: solid, double, dotted and dashed
  lines as fills or a repeating gradient, and wavy ones as a wave.
- The capture lowers some CSS onto these records. An outline becomes a border around the border
  box grown by its offset and width, its rounded corners grown as much, drawn over the
  element's own content. A `clip-path` of `inset()`, `circle()` or `ellipse()` becomes a rounded
  clip of the element that cuts it and all it holds. On a box that holds nothing, a `polygon()`
  clip path becomes a polygon of its background color, a `blur()` filter a blurred fill, and a
  `drop-shadow()` filter an outer shadow of the box.
- `overflow` clips are captured as clip records with the padding box's radii, chained through
  the clips around them; an absolutely positioned element escapes the clips inside its
  containing block, and a fixed one those of its untransformed ancestors. A chain is drawn as the
  intersection of its clips' bounding boxes in canvas pixels, keeping the rounded corners of
  clips that are not rotated or skewed where they are the intersection's corners.
- Text lines are rasterized with CoreText into textures cached by line, font, size, weight, style,
  color, power-of-two raster scale, cluster offsets and pixel phase, up to 64 MiB: an 8-bit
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
- The font is made at the CSS size and drawn on a scaled context, so variable fonts such as the
  system font pick the optical size and tracking WebKit uses. The baseline is the line box's
  bottom minus WebKit's descent (WebKit's ascent can exceed CoreText's), rounded to the nearest
  raster pixel as WebKit rounds it. WebKit's descent is CoreText's, the OS/2 typo descender for
  fonts with a MATH table, and at least 3 pixels for Hiragino fonts with a line gap of 3 or
  more, which moves small Hiragino text up to 1.5 CSS pixels higher.
- When an item's transform maps raster pixels one to one onto target pixels, its texture is
  placed on whole target pixels and the item's subpixel phase is drawn inside it, so Core
  Graphics quantizes each glyph and synthetic bold impression to the device pixels WebKit uses.
  Glyphs are drawn with `CTFontDrawGlyphs` and the line's x origin goes into the glyph positions,
  as in WebKit: a fractional translation in the text matrix resamples color bitmap glyphs such
  as emoji. Other transforms sample the texture.
- Core Graphics draws a glyph from one of n bitmaps per device pixel, n = min(5, ⌈(100/3) / s⌉)
  for a font of s device pixels, and moves it by whole pixels. Each glyph impression is drawn
  once per font, glyph, color, scale and bin, and lines are assembled from those rasters, so a
  line drawn again at another phase, as moving text is, draws no glyph anew. A line's clusters,
  with their glyph runs, and the order and styles its glyphs are placed in the atlas with, are
  laid out once for all of its phases.
- A line drawn pixel for pixel without color glyphs is not drawn into a texture: its glyph
  rasters are kept in one R8 atlas, and the line is one instanced draw of its glyphs in the order
  the coverage slices keep, each composited as one slice. Its glyphs land on whole target
  pixels at any phase, and glyphs past the line's box are drawn rather than clipped to its
  texture. Such a line is kept with its layout at the last phase it was placed at, not in the
  line cache, so a moving line does not fill the cache with phases.
- Text is composited as Core Graphics composites it over WebKit's page. Coverage is drawn in the
  opaque text color, because Core Graphics' font smoothing, which WebKit leaves on, thickens
  glyphs by the luminance of their color: at 12px, white text carries about 15% more ink than
  black. The text fragment shader reads the canvas pixel under it (programmable blending) and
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
  boxes. A source not seen before is fetched in the background with an ephemeral `URLSession`
  that sends and keeps no cookies; frames drawn before it is ready skip it. Only `https`, `http`
  and `data:` sources are fetched. A download stops once it exceeds 16 MiB, and ImageIO reads the
  pixel size before decoding, rejecting either side over 4096 pixels. Only the first frame of an
  animated image is decoded. Decoded textures are kept up to 128 MiB, least recently used first
  out. A failed or rejected source is logged privately and not fetched again.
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

## Fonts

WebKit lays the text out; LDTX never does, and never loads a page's web fonts, whose licenses
rarely allow use outside the browser. Text is drawn with fonts installed on macOS:

- The CSS `font-family` list is resolved in order, and the first installed family wins. When none
  is installed, WebKit's standard family, Times, is used. An `@font-face` family that names an
  installed font resolves to that font, against CSS Fonts 4, so a user who installs a page's web
  font gets it.
- Family names match case-insensitively across all localized names, so `ヒラギノ角ゴシック` and
  `"Hiragino Sans"` are one family.
- Generic families follow WebKit's defaults on macOS: `sans-serif` is Helvetica, `serif` Times,
  `monospace` Courier, `cursive` Apple Chancery, `fantasy` Papyrus and `emoji` Apple Color Emoji.
  `system-ui` and `ui-*` use the system font descriptors.
- A family's face is chosen by CSS Fonts 4 matching (width, then style, then weight). A face's
  CSS weight and width come from its OS/2 `usWeightClass` and `usWidthClass`, or from its
  CoreText weight trait through WebKit's `normalizeCTWeight` when the table is missing.
- Missing bold and oblique are synthesized as WebKit synthesizes them, because WebKit's layout
  assumed them. Bold, at weight 600 or more on a face without the bold trait, is four
  impressions at 0, d / 2 (twice) and d, with d = size / 36, and widens every advance by d.
  Oblique is a 14° skew with unchanged advances. Both are decided per glyph run, so fallback
  faces are synthesized on their own traits. Runs in the system font or its CoreText cascade
  list are never emboldened, as WebKit never emboldens `system-ui`, and Apple Color Emoji is
  never synthesized.

## Planned changes

The wire format already carries more than the capture and the renderer use. These steps remain,
each measured with `Tools/WebWidgetCaptureBench` and checked with the pixel comparison:

1. CSS paint order: stacking contexts and `z-index` in the Order, instead of DOM order.
2. Projective transforms and 3D rendering contexts in the capture and the renderer. Intersecting
   planes are to be drawn whole in depth order, and `backface-visibility: hidden` by culling.
3. Group effects: group opacity and blend modes as Begin group and End group runs, instead of
   opacity multiplied into each item.
4. Reusing unchanged records across frames beyond the transform and opacity deltas.

Still open: whether transforms travel accumulated or as a tree that the renderer accumulates,
and how the capture learns that a style affecting paint order changed without reading every
element's style each frame.

## Limitations

- Group opacity is approximated by multiplying opacity into each item.
- Clips are axis-aligned: a rotated or skewed clip becomes its bounding box, without rounded
  corners. Rounded edges are antialiased by a distance field, a few dozen levels apart from
  WebKit's at their edge pixels.
- Per-cluster text measurement, still used for specially spaced text, dominates capture time on
  pages with such text whenever its line boxes change.
- A change made only through CSSOM (`insertRule`, a rule's declarations, adopted style sheets)
  while transforms animate appears at the next full capture, up to 60 captures later.
- Canvas, video, SVG and pseudo-element content are not captured.
- Gradients ignore `background-size`, `background-position` and `background-repeat`, and are not
  repeated under the border; color hints are left out. Gradients, blurs and the corners where
  border sides meet differ from WebKit by a few levels at their edges.
- Outlines of style `auto`, filters other than one blur or one drop shadow, filters and polygon
  clip paths on elements that hold content, `evenodd` polygons, and clip paths of other shapes
  or reference boxes are left out, as is `mix-blend-mode`.
- Blurred text shadows are drawn only under a translation, and decorations, text shadows and
  emphasis marks are not drawn for vertical text. Color glyphs are not stroked and skip no
  underline. `text-underline-position` and `from-font` thicknesses are not followed.

## Verification

```sh
swift test --package-path Packages/LDTXWebWidget
```

The host tests load a real page in WebKit and need a logged-in macOS session.
`LoopbackFetchHostTests` also listens on a loopback port. The `golden_gate`
CI job runs the whole package, host tests included.

The app-hosted `WebWidgetResourceHostedTests` checks that the package's scripts resolve from the
resource bundle embedded in `LDTX.app`.
`WebWidgetOverlayHostedTests` runs a `data:` page through the pool and a canvas's overlay
producer in the app host. `WebWidgetRendererIntegrationTestSuite` and
`WebWidgetRuntimeIntegrationTestSuite` in `LDTXModuleTests` draw fixed display lists and drive
runtimes with a stand-in page session, without WebKit.

`WebWidgetPixelComparisonHostedTests` is the yardstick for drawing text as WebKit does. It lays
out a corpus of text lines in WebKit, draws the captured display list on the canvas at 2x and
compares the RGB of every line with WebKit's snapshot. WebKit's pixels depend on the macOS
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
