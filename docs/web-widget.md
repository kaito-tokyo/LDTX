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
  and WebKit's own trusted copies are swallowed.

`WebWidgetHost.renderFrame(at:)` advances every frame to the given time in milliseconds. A tick
runs due timers in time order, then animation updates and events, then rAF callbacks, following
the HTML rendering update. Wall-clock time has no effect, so output is deterministic and frame
accurate. The view's `inactiveSchedulingPolicy` is `.none`, so WebKit does not suspend it.

`WebWidgetHost.advance(to:)` ticks every frame, including iframes up to `maximumFrameDepth`, the
same way without capturing, so page time keeps moving while the widget is not shown. Hidden
iframes are not captured by `renderFrame(at:)`, but their time advances too. Both calls clamp an
earlier time to the latest time reached.

Media playback (`<video>`, audio) is outside the virtual clock and not supported yet.

## Capture

`capture.js` runs in an isolated content world of every frame, so pages can neither see nor
replace it. For each frame it reads computed styles and layout, and emits boxes, images and text
lines with per-glyph positions. Each item carries the 2D transform accumulated from its ancestors
and its own `transform`, and the multiplied opacity. To read untransformed layout it overrides
`transform` with a paused script animation, cancelled afterwards: writing the style would start
CSS transitions, and transitions win over `!important` in the cascade.

Iframes, including sandboxed blob iframes, are resolved to their frames through JS handles
(`WKJSHandle.windowProxyFrame`) and captured recursively. Their items move into the parent's
space and are clipped to the iframe's content box.

## Wire format

Every frame's capture is sent whole on every tick; there are no diffs. `LDTXWebWidgetWire.h`
defines the binary layout and the flat C structures it decodes into. `callAsyncJavaScript`
cannot return binary data, so the bytes travel as a string of UTF-16 code units, which measured
fastest. Strings (colors, font families, image URLs and text lines) travel in a separate table.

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

## Limitations

- Group opacity is approximated by multiplying opacity into each item.
- Clips are axis-aligned bounding boxes; `overflow` clipping is not captured.
- Per-glyph text measurement dominates capture time on text-heavy pages.
- Canvas, video, SVG and pseudo-element content are not captured.

## Verification

```sh
swift test --package-path Packages/LDTXWebWidget
```

The host tests load a real page in WebKit and need a logged-in macOS session. CI runs the wire
format tests only:

```sh
swift test --package-path Packages/LDTXWebWidget --skip WebWidgetHostTests
```

The app-hosted `WebWidgetResourceHostedTests` checks that the package's scripts resolve from the
resource bundle embedded in `LDTX.app`.
