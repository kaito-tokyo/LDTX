<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget Text (Draft)

This draft specifies how Web Widget text is drawn. It replaces the current per-glyph model in
[Web Widget](web-widget.md), where the capture sends the x position of every cluster and LDTX
draws each cluster where WebKit laid it out. The spec is not final: the items under
[Open questions](#open-questions) are to be settled, and the CoreText behavior marked *verify*
is to be checked in a spike, before the implementation changes.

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

Hyphens that WebKit inserts at a break are not in the DOM text. A line that ends inside a word,
with `hyphens` other than `none` and no space or hyphen at its end, gets the
`hyphenate-character` appended.

### Baselines

Baselines are measured from WebKit, not recomputed. `line-height: normal` depends on the font's
ascent, descent and line gap, and `getComputedStyle` reports it as the string `normal`. The
`sub` and `super` shifts are UA-defined. Each line is therefore placed so that its first baseline
matches the baseline WebKit used, and each run with a non-initial `vertical-align` keeps the
offset WebKit gave it.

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
- Family names match case-insensitively across all localized names, so `ヒラギノ角ゴシック`
  and `"Hiragino Sans"` resolve to the same family.
- CSS weights map to `kCTFontWeightTrait` by the `NSFontWeight` anchors, interpolated between
  them. OS/2 `usWeightClass` and `usWidthClass` are preferred where a face provides them.
- Variable fonts get `wght`, `wdth`, `ital` or `slnt` through `kCTFontVariationAttribute`.
  `slnt` is the negated CSS angle, and `ital` and `slnt` are never set together.
- CoreText synthesizes nothing. Missing bold and oblique faces are synthesized by LDTX, following
  WebKit's choices, because WebKit's layout already assumed them.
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
| `letter-spacing` | Extra advance per character, half on each side, none at line ends (*verify* `kCTTrackingAttributeName`) |
| `word-spacing` | Extra advance on each word separator |
| `text-align`, `direction` | Line placement inside WebKit's line rect; `kCTParagraphStyleSpecifierBaseWritingDirection` |
| `text-indent` | Already in WebKit's first line rect |
| `white-space`, `text-transform` | Applied to the string WebKit renders |
| `text-overflow: ellipsis` | `CTLineCreateTruncatedLine`, clipping when even the token does not fit |
| `-webkit-line-clamp` | Lines after the clamp are dropped; the last kept line is truncated |
| `lang` | `kCTLanguageAttributeName` |

## Painting

LDTX paints these itself, in the CSS order: shadows, underlines, overlines, text, emphasis
marks, line-through.

- **Decorations:** underlines, overlines and line-through are drawn as quads or paths, not with
  CoreText's underline attribute, which has no offset, thickness or wavy style and is not reliably
  drawn by `CTLineDraw`. Decorations propagate from the decorating ancestor and keep its color.
  Positions and thickness default to font metrics (`CTFontGetUnderlinePosition`,
  `CTFontGetUnderlineThickness`, OS/2 strikeout values).
- **`text-shadow`:** each shadow is a Gaussian blur with σ = blur radius / 2 of the combined
  coverage of text, stroke and decorations. Shadows are painted from the last listed to the first.
- **`-webkit-text-stroke`:** centered on the glyph outline and painted over the fill, unless
  `paint-order` puts the stroke first. The width is in pixels, unlike CoreText's
  `kCTStrokeWidthAttributeName`, which is a percentage of the font size.
- **`background-clip: text`:** the element's background is painted through a mask of its text,
  decorations and emphasis marks.

## Inline images

Inline images such as chat emotes are painted at the rects WebKit laid them out at. In the
attributed string each image is an object replacement character (U+FFFC) with a `CTRunDelegate`
that reserves the image's margin-box width, so the text around it is shaped with the right gap.
This reproduces every `vertical-align` value exactly, because the vertical position comes from
WebKit.

## Out of scope for now

Vertical writing modes, `text-orientation`, `text-combine-upright`, ruby, explicit
`unicode-bidi` isolates and overrides, `text-overflow` strings and `fade`, and emphasis marks.
They are rare in streaming overlays.

## Open questions

- The lower limit of horizontal compression (85% has been suggested).
- How to get the rendered string after white-space processing and `text-transform` with its
  mapping back to runs. `innerText` loses the mapping, and probing every character is the cost
  this design removes.
- How to capture line ranges and baselines cheaply, for example by binary search over character
  offsets instead of a rect per character.
- The final set of frame-placement attributes sent per block and per line.
- Icon fonts such as Font Awesome, which use Private Use Area code points through `::before`.
  Options: bundle Font Awesome Free (SIL OFL), map class names to SF Symbols, or leave them out.

## Spike checklist

To be verified against WebKit snapshots drawn with the same installed fonts, so that differences
come from the mapping and not from the fonts:

- First baseline placement for `line-height` values, padding, and flex centering.
- `kCTTrackingAttributeName` and `kCTKernAttributeName` placement against CSS `letter-spacing`.
- `CTTypesetterCreateLine` on WebKit's line ranges with mixed-direction text.
- `CTLineCreateTruncatedLine` with mixed-direction text.
- `CTRunDelegate` with inline images of different heights.
- Core Graphics shadow blur against CSS blur radius, and multiple shadows.
- Stroke width and join against `-webkit-text-stroke`.
- Bold and oblique synthesis against WebKit.
- Weight trait mapping for system and installed families.
