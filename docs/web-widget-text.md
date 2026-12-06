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
order: width, then style, then weight, then per-character fallback. When no family in the list
is installed, WebKit's standard family, Times, is used.

- **Deliberate deviation:** CSS Fonts 4 says that an `@font-face` family with no usable faces is
  treated as missing and must not match a platform font of the same name. LDTX does use an
  installed font of the same name, so a user who installs a font such as Montserrat gets it.
- Generic families follow WebKit's default settings on macOS: `sans-serif` is Helvetica, `serif`
  is Times, `monospace` is Courier, `cursive` is Apple Chancery, `fantasy` is Papyrus and
  `emoji` is Apple Color Emoji, with per-character fallback for other scripts. `system-ui` and
  `ui-*` use the system font descriptors and their designs. Mapping `sans-serif` to the system UI
  font instead drew a fallback line 12px narrower in the spike.
- Family names match case-insensitively across all localized names, whatever the user's
  language, so `ヒラギノ角ゴシック` and `"Hiragino Sans"` resolve to the same family. Asking
  CoreText for the family's faces with the family name as a mandatory attribute does this.
- A family's face is chosen by the CSS Fonts 4 matching algorithm (width, then style, then
  weight) over the family's installed faces, not by asking CoreText for the nearest weight trait.
  Each face's CSS weight and width come from its OS/2 `usWeightClass` and `usWidthClass`, or from
  its `kCTFontWeightTrait` mapped through WebKit's `normalizeCTWeight` keyframes when the table is
  missing. WebKit reads the private `kCTFontCSSWeightAttribute` instead; the OS/2 values gave the
  same faces in every spike case. The difference matters: Hiragino Sans W3 has the weight trait
  0.0 but `usWeightClass` 300, so CSS `400` selects W4, which is 5px wider over 17 Latin
  characters. The system font is one variable family, so for it the weight goes through
  `kCTFontWeightTrait`.
- Variable fonts get `wght`, `wdth`, `ital` or `slnt` through `kCTFontVariationAttribute`.
  `slnt` is the negated CSS angle, and `ital` and `slnt` are never set together.
- CoreText synthesizes nothing. Missing bold and oblique faces are synthesized by LDTX the way
  WebKit does it, because WebKit's layout already assumed them (`computeNecessarySynthesis`,
  `FontCoreText.cpp`, `FontCascadeCoreText.cpp`):
  - Bold is synthesized when the weight is 600 or more and the chosen face lacks the bold trait.
    WebKit's source draws the run twice, the second time d = size / 36 to the right, but the
    WebKit in macOS draws it four times, at 0, d / 2 (twice) and d: the two-impression run,
    repeated d / 2 over. Pixel fits against WebKit matched that model at every size from 12px
    to 48px (residual about 1/255 per pixel against 10 to 31 for two impressions), with Core
    Graphics snapping each impression to the device pixel grid, so LDTX draws the same four.
    Every advance, spaces included, also grows by size / 36. WebKit's current source no longer
    adds the advance, but the WebKit in macOS does, so LDTX follows the measured layout.
  - Oblique is synthesized when italic or oblique is asked for and the face lacks the italic
    trait: a 14° skew in the text matrix, with unchanged advances.
  - Both are decided per glyph run when drawing, so fallback faces are synthesized on their own
    traits, including the fallbacks of `system-ui`: WebKit's `isPlatformFont` exemption applies
    only to font cascades built from a platform font for native controls. Apple Color Emoji,
    including the `.AppleColorEmojiUI` variant the system font falls back to, is never
    synthesized.
  - WebKit expands `system-ui` and `ui-*` into the system font followed by the fonts of its
    CoreText cascade list (`CTFontCopyDefaultCascadeListForLanguages`), and never synthesizes
    bold for those (`FontFamilySpecificationCoreText::fontRanges`); oblique still is. LDTX
    therefore does not embolden a run whose font is the system font or in its cascade list,
    such as Apple Symbols (Runic), Khmer Sangam MN or STIX Two Math. Fonts outside the list,
    such as Noto Sans Tifinagh, come from WebKit's system fallback and are emboldened.
  - A pixel comparison with WebKit at 2x (black text, LDTX's alpha against WebKit's coverage)
    matched the oblique skew on Hiragino Sans and on the Japanese, Runic and Cherokee fallbacks
    of italic `system-ui`. With four bold impressions, a bold Chalkduster line's error fell to
    that of its regular line. Bold `system-ui` lines in Runic and Khmer carry the same ink as
    regular ones in both, and Tifinagh is emboldened in both. The 5% of bold ink LDTX lacked
    came from glyph placement, not from the impressions: once glyphs land on WebKit's device
    positions ([Web Widget](web-widget.md), Drawing in LDTX), regular lines match WebKit
    exactly. The last 0.2% came from compositing: WebKit draws each impression over the page in
    8-bit steps, so overlaps darken the color under them and round toward more ink, while
    impressions accumulated in one texture round toward less. LDTX keeps each glyph's coverage
    apart and composites them one at a time over the canvas pixel under the text, as Core
    Graphics does ([Web Widget](web-widget.md), Drawing in LDTX). Translucent bold lines
    differed by up to 4 / 255 only at alphas such as 0.7 and 0.3, whose 8-bit value is a half
    (178.5, 76.5): Core Graphics rounds it away from zero, and the shader had rounded it to even.
    The last 1 / 255 differences came from two places. Core Graphics divides each term of an
    opaque composite by 255 on its own in 1 / 256 steps, which rounds up where an exact division
    leaves 254 / 255, except for black; sweeps of every input through a mask fill pinned the
    arithmetic. And glyphs that touch, such as Times' serifs, are composited one after another,
    so they are kept in separate slices too. Bold, translucent, serif and CJK lines now match
    WebKit exactly; one pixel of a synthetic bold oblique digit still differs by up to 2 / 255.
  - Emoji lines, compared in color over white, match WebKit exactly, including bold and italic
    `system-ui` and Chalkduster with Apple Color Emoji fallback, skin tone modifiers, a VS16
    heart and a flag. An earlier ink comparison that showed emoji lines carrying more ink than
    WebKit's was an artifact of measuring a color glyph's coverage as gray.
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
| `text-autospace` | 0.125em of extra kern before a letter or digit that follows an ideograph, or the reverse, only inside one text node; see below |
| `text-overflow: ellipsis` | WebKit's truncation, see below; not `CTLineCreateTruncatedLine` |
| `-webkit-line-clamp` | Lines after the clamp are dropped; the last kept line is truncated |
| `lang` | `kCTLanguageAttributeName` |

### `text-autospace`

WebKit's initial value of `text-autospace` is `no-autospace`, not the `normal` of CSS Text 4, so
pages get no autospace unless they ask for it. With `normal`, WebKit inserts 1/8 of the font's
ideograph advance (the advance of 水, or the font size) between an ideograph and a
non-ideographic letter or numeral, before the second character. Inside one text node this
matched exactly as extra `kCTKernAttributeName` on the first character. Across inline element
boundaries WebKit is not consistent: in the spike's probes it added at most one gap per line,
depending on the markup around it. LDTX therefore applies autospace only inside a text node, and
a line can come out up to 0.125em narrower than WebKit's, which the [fit policy](#fit-policy)
places as any shorter line.

### `text-overflow: ellipsis`

A line that overflows a clipping box is start-aligned whatever its `text-align`. WebKit keeps
the logical prefix of the line that fits before the ellipsis, trailing spaces included, and
always keeps the first character; the ellipsis follows it on the end side, on the left in a
right-to-left block. LDTX does the same with prefixes of the line made by the paragraph's
`CTTypesetter`. `CTLineCreateTruncatedLine` drops the space before the ellipsis, which put a
centered line's ellipsis 7px off in the spike.

## Painting

LDTX paints these itself, in the CSS order: shadows, underlines, overlines, text, emphasis
marks, line-through.

- **Decorations:** underlines, overlines and line-through are drawn as quads or paths, not with
  CoreText's underline attribute, which has no offset, thickness or wavy style and is not reliably
  drawn by `CTLineDraw`. Decorations propagate from the decorating ancestor and keep its color.
  Their geometry follows WebKit (`TextBoxPainter`, `InlineTextBoxStyle`), not the font's
  underline metrics, with `ascent` as WebKit measures it for the decorating box's font:
  - Thickness: `auto` is font size / 16; every thickness is rounded up to a device pixel.
  - Underline (`text-underline-position: auto`): the top edge is
    `text-underline-offset` below the baseline, where `auto` is max(1, ⌈font size / 32⌉), then
    rounded down the page to a device pixel.
  - Overline: the top edge is at the box top, moved down by the auto thickness minus the
    thickness.
  - Line-through: the top edge is 2/3 of the ascent below the box top, plus half the auto
    thickness, minus half the thickness.
  - Skip ink: with `text-decoration-skip-ink: auto`, underlines and overlines are split where
    they cross glyph outlines. For each glyph, the x range where its outline crosses the
    decoration's band is found from the end points of the outline's segments only, as WebKit
    does, widened by min(thickness, (ascent + descent) / 5) on each side and removed; pieces no
    longer than that amount are dropped. Characters in the CJK blocks are drawn through.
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

The page `06-fonts.html` checks face matching, generic families, `text-autospace` and truncation
of mixed-direction text. The spike's switches `--generic-system`, `--trait-matching`,
`--no-autospace`, `--no-skip-ink` and `--no-synthesis` bring back the earlier behavior for
comparison.

Matched within one device pixel:

- `text-align`, `line-height` (`normal`, numbers, lengths), padding and flex centering.
- Wrapped paragraphs, Japanese, inline runs of different sizes and weights, `sub` and `sup`.
- White-space collapsing and `text-transform: uppercase`.
- `letter-spacing` through `kCTKernAttributeName`, positive and negative.
- `text-shadow`, including blurred and multiple shadows: pixel for pixel.
- `-webkit-text-stroke`, with and without `paint-order: stroke`.
- Underlines with skipped ink, offsets and thickness, overlines, line-through, and decoration
  colors propagated from the decorating ancestor.
- Inline images with `vertical-align: baseline` and `middle`, margins and wrapping.
- Hebrew and Arabic inside left-to-right lines, and a right-to-left block.
- `text-overflow: ellipsis` with start and center alignment, in a left-to-right line with Arabic
  inside it, and in a right-to-left block.
- Face matching for Helvetica Neue (300, 500, 600), Avenir Next (500, 600, 800), Hiragino Sans
  (300 to 800) and `system-ui` (400, 600).
- `sans-serif`, `serif` and `monospace` as Helvetica, Times and Courier.
- Synthetic bold (Chalkduster) and synthetic oblique (Hiragino Sans).
- `text-autospace: normal` inside a text node, and WebKit's initial `no-autospace`.
- Horizontal compression down to the limit, and overflow beyond it.

Known differences:

- `text-autospace` across inline element boundaries: up to 0.125em per line, by design.
