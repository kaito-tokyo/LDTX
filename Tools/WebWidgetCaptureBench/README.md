<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Web Widget capture benchmark

Times the Web Widget capture script (`Packages/LDTXWebWidget/Sources/LDTXWebWidget/JavaScript/capture.js`)
on generated pages, to check where its time goes before changing it.

## Running

```sh
Tools/WebWidgetCaptureBench/run.sh /tmp/capture-bench [case:n[:dirty] ...]
```

WKWebView JavaScript calls fail inside the agent sandbox, so run it outside. With no cases it
runs the default set in `main.swift` and writes `report.tsv`. The harness loads
`pages/bench.html?case=<case>&n=<n>` in a windowless WKWebView and runs the repository's
capture.js and `pages/bench.js` in an isolated content world, as `WebWidgetHost` does. `dirty`
changes an inherited custom property on the root before every repetition, so every element's
style is recomputed as on a page that changed.

In Safari, open `pages/bench.html?case=overlay&n=100` from the repository checkout: the page loads
capture.js and bench.js itself and logs the result. Add `&run=0` to only build the page and call
`__ldtxBench()` from the Web Inspector console while recording a timeline. This path has not
been tried in Safari yet; the results below come from the harness.

## Cases

| Case | Page |
| --- | --- |
| `line`, `line-ja` | One text node of n Latin or Japanese characters on one line |
| `spans` | The same text as n / 10 spans of 10 characters |
| `wrap` | One text node of n characters wrapped at 300px |
| `boxes` | n absolutely positioned boxes without text |
| `transforms` | n boxes with a translate and rotate transform |
| `hidden` | n boxes under `display: none` next to 10 visible boxes |
| `overlay` | A ticker, an animated alert and a chat of n messages |

## Measurements

WebKit coarsens `performance.now()` to 1 ms, so every measurement repeats its work for at least
200 ms and reports the time per repetition. `extractMs` and `encodeMs` time capture.js's own
functions. The stage columns repeat one stage of `extract()` with the same DOM calls:
`styleMs` reads computed styles, `orderStyleMs` reads them plus the properties that decide
paint order and joins those into a signature, `boxesMs` reads boxes, `overridesMs` takes
transforms off and puts them back with the style recalculation that forces, `matrixStringMs`
and `matrixTypedMs` read every transformed element's matrix from the computed string or Typed
OM, `sizeMs`, `typedMapMs`, `typedOriginMs`, `typedTransformMs` and `ownMatrixMs` repeat the
steps that rebuild a transformed element's position (its size, its Typed OM map, its transform
origin and transform there, and its whole own matrix), `textMs` reads the rect of every text
cluster, `textWithoutRectsMs` walks the clusters without reading rects, and `textWholeNodeMs`
reads one rect list per text node. `ipcEmptyMs`, `ipcWholeMs` and `ipcCaptureMs` are the
median round trips from Swift of an empty `callAsyncJavaScript`, of a whole capture
(`__ldtxCapture('', true)`), and of a capture against the generation of the one before, as
`WebWidgetHost` makes it: a delta when nothing but transforms and opacity changed.

## Results (2026-12-07, macOS 27.2, Apple silicon)

Medians in ms per capture.

| Case | Clusters | extract | text rects | text without rects | one rect list per node |
| --- | ---: | ---: | ---: | ---: | ---: |
| line:100 | 100 | 1.11 | 1.09 | 0.008 | 0.001 |
| line:200 | 200 | 4.06 | 4.04 | 0.015 | 0.001 |
| line:400 | 400 | 14.5 | 14.6 | 0.030 | 0.001 |
| line:800 | 800 | 54.3 | 54.0 | 0.057 | 0.001 |
| line:1600 | 1600 | 214 | 214 | 0.116 | 0.001 |
| line-ja:1600 | 1600 | 415 | 418 | 0.116 | 0.001 |
| spans:1600 | 1600 | 6.83 | 6.03 | 0.274 | 0.087 |
| wrap:1600 | 1600 | 11.6 | 11.3 | 0.117 | 0.005 |
| overlay:100 | 4932 | 55.0 | 54.0 | 0.557 | 0.109 |

- Reading a cluster's rect costs time in proportion to its text box's length, so a line costs
  the square of its length: each doubling of `line` takes four times as long, Japanese about
  twice Latin. The same 1600 characters cost 214 ms on one line, 11 ms over 37 lines and 6 ms
  in 10-character spans. One rect list per text node costs at most 0.1 ms in every case.
- The overlay spends 54 of its 55 ms on cluster rects; styles, boxes and encoding take under
  0.4 ms together.
- Taking transforms off costs about 15 µs per transformed element (15 ms for 1000), against
  2.9 ms for capturing 1000 untransformed boxes. WebKit also does about 9 µs per element of
  deferred work afterwards: an empty call right after such a capture took 9 ms instead of
  0.12 ms.
- Computed styles cost about 1 µs per element, boxes about 0.3 µs, both a few times more on a
  dirty page. `hidden:4000` captures in 0.1 ms, as the 4000 hidden boxes are not visited.
- Encoding takes 0.4 ms for 4000 items. A round trip costs 0.12 ms plus about 0.8 ms per 100 KB
  of payload.
- A static page costs the same on every capture: nothing is reused between frames.
