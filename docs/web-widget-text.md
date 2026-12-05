<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Text (Draft)

This draft specifies how Web Widget text is drawn. It replaces the current per-glyph model in
[Web Widget](web-widget.md), where the capture sends the x position of every cluster and LDTX
draws each cluster where WebKit laid it out. The spec is not final: the items under
[Open questions](#open-questions) are to be settled before the implementation changes. The
spike in `Tools/WebWidgetTextSpike` checked most of the CoreText behavior; see
[Spike results](#spike-results).

## Principles

- **WKWebView is the only layout engine.** Everything else, CoreText included, is a graphics
  rendering engine. LDTX never lays text out on its own.
- **The unit of layout is the text block.** WebKit decides where each text block is and how large
  it is, where its lines break and where each line's baseline is. CoreText sets the text of each
  line inside that geometry, as a typesetter fills a text frame.
- **WebKit's text pixels and glyph positions are not used.** Text is shaped and drawn by CoreText
  with fonts installed on macOS.
- **Web fonts are never loaded by LDTX.** Under typical web font licenses, using a page's font
  files outside the browser is close to impossible. Text is drawn with installed fonts instead.

## Division of work

| Decided by WebKit (captured) | Done by LDTX |
| --- | --- |
| Text block content rect, transform and opacity | Resolving `font-family` to installed fonts |
| Line break positions inside each block | Shaping each line with CoreText |
| Each line's rect and baseline | Placing each line on WebKit's baseline, aligned by `text-align` |
| The rendered string after white-space processing and `text-transform` | Compressing a line that is too wide |
| Computed styles of each text run | Converting computed styles to CoreText attributes |
| Rects of inline images (chat emotes) | Painting shadows, decorations, strokes and gradient text |

### Line breaks

Line break positions come from WebKit. CoreText cannot express CSS line breaking:
`line-break: strict | normal | loose` (kinsoku strength), `word-break: keep-all | break-all`,
`text-wrap: balance | pretty`, and the CSS `normal` rule that lets a long word overflow instead of
breaking it mid-word (CoreText's word wrapping falls back to character breaks).

LDTX builds one `CTTypesetter` per paragraph and creates each line from WebKit's line range with
`CTTypesetterCreateLine`. Bidi levels are then resolved over the whole paragraph and reordered per
line, which matches the order required by CSS Writing Modes (UAX #9 L1–L4 after line breaking).
The paragraph's base direction comes from the block's `direction` through `CTParagraphStyle`.

The capture finds line ranges without measuring every character:

1. `Range.getClientRects()` on a whole text node gives its fragments. Fragments on the same line,
   such as the runs of mixed-direction text, are merged into one rect per line.
2. A text node on one line is one piece. Otherwise the first character of each later line is
   found by binary search over character offsets, measuring single-character ranges.
3. A new line starts where a piece begins left of the previous piece's right edge and lower
   down.

On the spike's pages this took 0 to 120 single-character measurements per page, and a whole
page's capture took 2–5 ms.

Hyphens that WebKit inserts at a break are not in the DOM text. A line that ends inside a word,
with `hyphens` other than `none` and no space or hyphen at its end, gets the
`hyphenate-character` appended.

### Baselines

Baselines are measured from WebKit, not recomputed. `line-height: normal` depends on the font's
ascent, descent and line gap, and `getComputedStyle` reports it as the string `normal`. The
`sub` and `super` shifts are UA-defined. Each line is therefore placed so that its first baseline
matches the baseline WebKit used, and each run with a non-initial `vertical-align` keeps the
offset WebKit gave it through `kCTBaselineOffsetAttributeName`.

A text fragment's rect is its content area, so its baseline is the rect's top plus the font's
ascent as WebKit measures it: canvas `measureText(...).fontBoundingBoxAscent` with the run's
computed font, cached per font. The line's baseline is that of its first run with
`vertical-align: baseline`.

When the local font differs from the font WebKit used, glyphs stay on the captured baseline but
their ink may reach further above or below it.

### Fit policy

A line set in a local font rarely has the width WebKit gave it.

- A line wider than WebKit's line is compressed horizontally, as a whole, to fit.
- A shorter line is never stretched. It is placed by `text-align` inside WebKit's line.
- Compression has a lower limit. Beyond it the line keeps the limit and overflows.

Trailing white space that hangs under CSS rules is excluded from the measured width
(`CTLineGetTrailingWhitespaceWidth`).

## Fonts

`font-family` is resolved against fonts installed on macOS, following the CSS Fonts 4 matching
order: width, then style, then weight, then per-character fallback, and system fallback when the
list is exhausted.

- **Deliberate deviation:** CSS Fonts 4 says that an `@font-face` family with no usable faces is
  treated as missing and must not match a platform font of the same name. LDTX does use an
  installed font of the same name, so a user who installs a font such as Montserrat gets it.
- Generic families map to system fonts. `system-ui` and `ui-*` use the system font descriptors
  and their designs; `serif`, `sans-serif` and `monospace` follow WebKit's per-script defaults.
  WebKit's `sans-serif` is Helvetica, while the current `WebWidgetTextRasterizer.resolveFont`
  maps it to the system UI font, which drew a fallback line 12px narrower in the spike.
- Family names match case-insensitively across all localized names, so `ヒラギノ角ゴシック`
  and `"Hiragino Sans"` resolve to the same family.
- CSS weights map to `kCTFontWeightTrait` by the `NSFontWeight` anchors, interpolated between
  them. OS/2 `usWeightClass` and `usWidthClass` are preferred where a face provides them.
- Variable fonts get `wght`, `wdth`, `ital` or `slnt` through `kCTFontVariationAttribute`.
  `slnt` is the negated CSS angle, and `ital` and `slnt` are never set together.
- CoreText synthesizes nothing. Missing bold and oblique faces are synthesized by LDTX, following
  WebKit's choices, because WebKit's layout already assumed them. The exact rules are still to be
  taken from WebKit's source: a guess of a second impression 1px to the right plus 1px of advance
  per character, and a 14° skew, were off by about 7px over a 26-character line.
- OpenType features from `font-variant-*`, `font-kerning` and `font-feature-settings` are merged
  in the CSS precedence order into one de-duplicated list, last value winning, and passed through
  `kCTFontFeatureSettingsAttribute`.

## Attribute mapping

Run attributes come from each text node's parent's computed style, so nested `<span>` elements
become runs of one attributed string.

| CSS | CoreText or LDTX |
| --- | --- |
| `font-*` | `CTFontDescriptor` as in [Fonts](#fonts) |
| `color`, `-webkit-text-fill-color` | `kCTForegroundColorAttributeName` |
| `letter-spacing` | `kCTKernAttributeName` with the same value, which matched WebKit for positive and negative values |
| `word-spacing` | Extra advance on each word separator |
| `text-align`, `direction` | Line placement inside WebKit's line rect; `kCTParagraphStyleSpecifierBaseWritingDirection` |
| `text-indent` | Already in WebKit's first line rect |
| `white-space`, `text-transform` | Applied to the string WebKit renders |
| `text-autospace` | Extra space between ideographs and Latin letters or digits, which WebKit inserts by default |
| `text-overflow: ellipsis` | `CTLineCreateTruncatedLine` at the content box's end edge, placed at the start, clipping when even the token does not fit |
| `-webkit-line-clamp` | Lines after the clamp are dropped; the last kept line is truncated |
| `lang` | `kCTLanguageAttributeName` |

## Painting

LDTX paints these itself, in the CSS order: shadows, underlines, overlines, text, emphasis
marks, line-through.

- **Decorations:** underlines, overlines and line-through are drawn as quads or paths, not with
  CoreText's underline attribute, which has no offset, thickness or wavy style and is not reliably
  drawn by `CTLineDraw`. Decorations propagate from the decorating ancestor and keep its color.
  Positions and thickness default to font metrics (`CTFontGetUnderlinePosition`,
  `CTFontGetUnderlineThickness`, OS/2 strikeout values). WebKit skips underlines and overlines
  around descenders by default (`text-decoration-skip-ink: auto`), so they are split where they
  cross glyph outlines.
- **`text-shadow`:** each shadow shadows the combined text, stroke and decorations, and shadows
  are painted from the last listed to the first. CSS defines the blur as a Gaussian with
  σ = blur radius / 2, but WebKit passes the radius to Core Graphics as is: a Core Graphics
  shadow with `blur` = radius × pixel scale matched WebKit pixel for pixel. LDTX therefore draws
  each line's text, stroke and decorations into one image, then draws that image off the bitmap
  with a shadow offset that brings only the shadow into place. A transparency layer does not
  work for this: it clips the off-bitmap content and the shadow with it.
- **`-webkit-text-stroke`:** centered on the glyph outline and painted over the fill, unless
  `paint-order` puts the stroke first. `kCTStrokeWidthAttributeName` takes a percentage of the
  font size, so the value is 100 × width / font size, negative to fill and stroke in one draw.
  With `paint-order: stroke`, the stroke and the fill are drawn separately, stroke first.
- **`background-clip: text`:** the element's background is painted through a mask of its text,
  decorations and emphasis marks.

## Inline images

Inline images such as chat emotes are painted at the rects WebKit laid them out at. In the
attributed string each image is an object replacement character (U+FFFC) with a `CTRunDelegate`
that reserves the image's margin-box width, so the text around it is shaped with the right gap.
The delegate's ascent and descent are 0, so the image does not change the line's metrics. This
reproduces every `vertical-align` value exactly, because the vertical position comes from
WebKit.

## Out of scope for now

Vertical writing modes, `text-orientation`, `text-combine-upright`, ruby, explicit
`unicode-bidi` isolates and overrides, `text-overflow` strings and `fade`, and emphasis marks.
They are rare in streaming overlays.

## Open questions

- The lower limit of horizontal compression (85% has been suggested). It depends on the width
  ratio between common web fonts and the local fonts that replace them.
- How to get the rendered string after white-space processing and `text-transform` with its
  mapping back to runs. The spike reimplements white-space collapsing and case mapping in the
  capture script; `innerText` loses the mapping, and probing every character is the cost this
  design removes.
- The final set of frame-placement attributes sent per block and per line.
- Icon fonts such as Font Awesome, which use Private Use Area code points through `::before`.
  Options: bundle Font Awesome Free (SIL OFL), map class names to SF Symbols, or leave them out.

## Spike results

`Tools/WebWidgetTextSpike` loads test pages in a windowless WKWebView, captures them with its
`capture.js`, draws them with CoreText on WebKit's lines and baselines, and compares the result
with WebKit's snapshot line by line. Both sides use the same installed fonts, so differences come
from the mapping and not from the fonts. Run it outside the agent sandbox, where WKWebView's
JavaScript calls fail:

```sh
Tools/WebWidgetTextSpike/run.sh "$TMPDIR/text-spike"
```

It writes `summary.md` with per-line ink-bound differences, and one image per page with WebKit,
CoreText and an ink overlay.

Matched within one device pixel:

- `text-align`, `line-height` (`normal`, numbers, lengths), padding and flex centering.
- Wrapped paragraphs, Japanese, inline runs of different sizes and weights, `sub` and `sup`.
- White-space collapsing and `text-transform: uppercase`.
- `letter-spacing` through `kCTKernAttributeName`, positive and negative.
- `text-shadow`, including blurred and multiple shadows: pixel for pixel.
- `-webkit-text-stroke`, with and without `paint-order: stroke`.
- Decoration colors and propagation from the decorating ancestor.
- Inline images with `vertical-align: baseline` and `middle`, margins and wrapping.
- Hebrew and Arabic inside left-to-right lines, and a right-to-left block.
- `text-overflow: ellipsis` with start alignment.
- Horizontal compression down to the limit, and overflow beyond it.

Not matched yet:

- Underlines and overlines: WebKit skips ink around descenders; the overline was 1px off.
- `text-autospace`: about 2px after Latin text inside Japanese.
- `sans-serif` fallback: WebKit uses Helvetica, the current resolver the system UI font.
- Synthetic bold and oblique: about 7px off over a 26-character line.
- `text-overflow: ellipsis` with center alignment: 7px narrower on the right.

Not checked yet: the weight trait mapping for system and installed families, and truncation of
mixed-direction text.
