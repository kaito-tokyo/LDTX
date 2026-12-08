// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWebWidget
import LDTXWebWidgetWire
import Testing

/// A page whose state depends only on page time: a CSS animation, an rAF-driven width, a timer
/// that rewrites text, a visibility check, and a sandboxed blob iframe whose alert sequence is
/// driven by setTimeout and transition and animation events.
private let page = """
  <!doctype html><html><head><meta charset="utf-8"><style>
  body { margin: 0; font: 20px -apple-system; color: #fff; background: #123; }
  #slide { position: absolute; left: 0; top: 0; width: 100px; height: 40px; background: #f00;
    animation: slide 1s linear forwards; }
  @keyframes slide { to { transform: translateX(200px); } }
  #bar { position: absolute; left: 0; top: 60px; width: 10px; height: 10px; background: #0f0; }
  #ticker { position: absolute; left: 0; top: 100px; }
  iframe { position: absolute; left: 50px; top: 200px; width: 300px; height: 200px; border: 0; }
  </style></head><body>
  <div id="slide"></div><div id="bar"></div><div id="ticker">t0</div>
  <script>
  const bar = document.getElementById('bar');
  const loop = t => { bar.style.width = (10 + t / 10) + 'px'; requestAnimationFrame(loop); };
  requestAnimationFrame(loop);
  let n = 0;
  setInterval(() => {
    document.getElementById('ticker').textContent = (document.hidden ? 'hidden' : 'tick') + (++n);
  }, 250);
  const widget = `<!doctype html><meta charset="utf-8"><style>
  body { margin: 0; }
  #card { position: absolute; left: 0; top: 0; width: 100px; height: 50px; background: #00f;
    opacity: 0; transition: opacity 0.2s linear; }
  #card.in { opacity: 1; }
  #card.out { animation: out 0.2s linear forwards; }
  @keyframes out { to { transform: translateX(80px); } }
  </style><div id="card">hi</div><script>
  const card = document.getElementById('card');
  setTimeout(() => card.classList.add('in'), 100);
  card.addEventListener('transitionend', () => card.classList.add('out'));
  card.addEventListener('animationend', () => { card.textContent = 'done'; });
  <\\/script>`;
  const f = document.createElement('iframe');
  f.sandbox = 'allow-scripts';
  f.src = URL.createObjectURL(new Blob([widget], { type: 'text/html' }));
  document.body.appendChild(f);
  </script></body></html>
  """

/// A page whose text changes at 400 ms and 600 ms of page time.
private let timerPage = """
  <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px -apple-system">
  <div id="top">top0</div><script>
  const label = document.getElementById('top');
  setTimeout(() => { label.textContent = 'top1'; }, 400);
  setTimeout(() => { label.textContent = 'top2'; }, 600);
  </script>
  """

/// A visible and a hidden iframe whose text changes at 400 ms of page time.
private let framesPage = """
  <!doctype html><meta charset="utf-8"><body style="margin:0">
  <iframe style="display:none"></iframe>
  <iframe style="position:absolute;left:0;top:0;width:200px;height:50px;border:0"></iframe>
  <script>
  const child = `<body style="margin:0;font:20px -apple-system"><div id="c">child0</div><script>
  setTimeout(() => { document.getElementById('c').textContent = 'child1'; }, 400);
  <\\/script>`;
  for (const f of document.querySelectorAll('iframe')) f.srcdoc = child;
  </script>
  """

/// A page whose first rAF callback blocks for 1.5 s of real time. `new Date()` keeps real time;
/// `Date.now` and `performance.now` follow page time.
private let busyPage = """
  <!doctype html><body><div id="d">x</div><script>
  requestAnimationFrame(() => {
    const end = new Date().getTime() + 1500;
    while (new Date().getTime() < end) {}
  });
  </script>
  """

private let twoBoxesPage = """
  <!doctype html><body style="margin:0">
  <div style="width:10px;height:10px;background:red"></div>
  <div style="width:10px;height:10px;background:blue"></div>
  """

/// Emoji sequences that span several code points: a skin tone modifier, a variation selector,
/// a flag, and a ZWJ sequence.
private let emojiPage = """
  <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px -apple-system">
  <div>A\u{1F44D}\u{1F3FD}\u{2764}\u{FE0F}\u{1F1EF}\u{1F1F5}\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}B</div>
  """

/// Animations of transform, translate and opacity, with nested and rotated text, and a static
/// paragraph.
private let animatedPage = """
  <!doctype html><meta charset="utf-8"><style>
  @keyframes spin { to { transform: rotate(360deg) } }
  @keyframes fade { from { opacity: 1 } to { opacity: 0.2 } }
  @keyframes slide { from { translate: 0 0 } to { translate: 80px 13.3px } }
  body { margin: 0; font: 18px Helvetica; }
  #spin { position: absolute; left: 40px; top: 30px; width: 160px; padding: 7px;
    background: #c33; animation: spin 3s linear infinite; }
  #inner { transform: translateX(10%) scale(1.2); background: #36c; width: 50%; }
  #fade { position: absolute; left: 300px; top: 40px; width: 100px; height: 40px;
    background: #3c6; animation: fade 2s infinite alternate; }
  #slide { position: absolute; left: 260px; top: 160px; outline: 2px solid #c93;
    animation: slide 1.7s infinite alternate ease-in-out; }
  </style>
  <div id="spin">Spinning text that wraps <b>bold</b><div id="inner">inner</div></div>
  <div id="fade">fading <span>span</span></div>
  <div id="slide"><div style="width:30px;height:30px;background:#999"></div>slide</div>
  <p id="p" style="position:absolute;top:260px;left:10px">static</p>
  """

/// Text whose lines a capture can reuse: plain, typeset and not, wrapped, and in a container that
/// can move and rotate.
private let linesPage = """
  <!doctype html><meta charset="utf-8"><body style="margin:0;font:16px Helvetica">
  <div id="c" style="position:absolute;left:10px;top:10px;width:300px">
  <div id="a">Line two</div><div id="b">Colored line 文字 😀</div>
  <div id="d">Spaced line</div><div id="e">Font line</div>
  <div id="f">A paragraph long enough to wrap onto more than one line in a narrow box</div>
  </div>
  """

@MainActor
private func expectClose(
  _ a: WebWidgetDisplayList, _ b: WebWidgetDisplayList,
  sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(a.items.count == b.items.count, sourceLocation: sourceLocation)
  for (x, y) in zip(a.items, b.items) {
    let mx = [x.m.0, x.m.1, x.m.2, x.m.3, x.m.4, x.m.5, x.x, x.y, x.w, x.h]
    let my = [y.m.0, y.m.1, y.m.2, y.m.3, y.m.4, y.m.5, y.x, y.y, y.w, y.h]
    let close = zip(mx, my).allSatisfy { abs($0 - $1) < 1e-3 } && abs(x.opacity - y.opacity) < 1e-5
    #expect(
      close && x.kind == y.kind && a.string(x.source) == b.string(y.source),
      sourceLocation: sourceLocation)
  }
}

@MainActor
private func boxes(_ list: WebWidgetDisplayList, fill: String) -> [LDTXWebWidgetItem] {
  list.items.filter {
    $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) && list.string($0.fill) == fill
  }
}

@MainActor
private func lines(_ list: WebWidgetDisplayList) -> [String] {
  list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }.compactMap {
    list.string($0.source)
  }
}

@Suite(.serialized) @MainActor struct WebWidgetHostTests {
  @Test func pageTimeAdvancesOnlyThroughTheHost() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 640, height: 480))
    host.loadHTMLString(page, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    // Let the iframe load. Page time does not advance meanwhile.
    try await Task.sleep(for: .milliseconds(500))

    var list = try await host.renderFrame(at: 0)
    #expect(list.canvasColor == "rgb(17, 34, 51)")
    let start = try #require(boxes(list, fill: "rgb(255, 0, 0)").first)
    #expect(start.m.4 == 0)
    #expect(lines(list).contains("t0"))

    // Frames at 60 fps up to 500 ms.
    for frame in 1...30 { list = try await host.renderFrame(at: Double(frame) * 1000 / 60) }
    let slide = try #require(boxes(list, fill: "rgb(255, 0, 0)").first)
    #expect(abs(slide.m.4 - 100) < 0.5)
    let bar = try #require(boxes(list, fill: "rgb(0, 255, 0)").first)
    #expect(abs(bar.w - 60) < 0.5)
    #expect(lines(list).contains("tick2"))

    // The card faded in from 100 ms to 300 ms; transitionend started the 200 ms slide, which
    // ended at 500 ms and rewrote the text.
    let card = try #require(boxes(list, fill: "rgb(0, 0, 255)").first)
    #expect(card.hasClip == 1)
    #expect([card.clip.0, card.clip.1, card.clip.2, card.clip.3] == [50, 200, 300, 200])
    #expect(abs(card.m.4 - (50 + 80)) < 0.5 && card.m.5 == 200)
    #expect(card.opacity == 1)
    #expect(lines(list).contains("done"))

    // Wall-clock time alone changes nothing.
    try await Task.sleep(for: .milliseconds(300))
    let again = try await host.renderFrame(at: 500)
    #expect(lines(again) == lines(list))
    #expect(boxes(again, fill: "rgb(255, 0, 0)").first?.m.4 == slide.m.4)
  }

  @Test func advanceMovesPageTimeWithoutCapturing() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 240))
    host.loadHTMLString(timerPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()

    var list = try await host.renderFrame(at: 0)
    #expect(lines(list) == ["top0"])
    // The timer fires during advance; the next capture shows its effect at the same time.
    try await host.advance(to: 500)
    list = try await host.renderFrame(at: 500)
    #expect(lines(list) == ["top1"])
    // Time does not go backwards: the timer due at 600 ms has not fired at the clamped time.
    try await host.advance(to: 100)
    #expect(lines(try await host.renderFrame(at: 100)) == ["top1"])
    try await host.advance(to: 600)
    #expect(lines(try await host.renderFrame(at: 600)) == ["top2"])
  }

  @Test func advanceTicksEveryFrame() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 240))
    host.loadHTMLString(framesPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    var list = try await host.renderFrame(at: 0)
    #expect(lines(list).contains("child0"))
    try await host.advance(to: 500)
    list = try await host.renderFrame(at: 500)
    #expect(lines(list).contains("child1") && !lines(list).contains("child0"))
  }

  @Test func busyFramesTimeOut() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 100, height: 100))
    host.loadHTMLString(busyPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    host.frameTimeout = .milliseconds(200)
    let clock = ContinuousClock()
    let start = clock.now
    await #expect(throws: WebWidgetError.timedOut) { try await host.renderFrame(at: 16) }
    #expect(clock.now - start < .milliseconds(1_000))
    // Once the page is responsive again, frames render.
    host.frameTimeout = .seconds(5)
    let list = try await host.renderFrame(at: 32)
    #expect(lines(list).contains("x"))
  }

  @Test func capturesOverTheLimitsAreRejected() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(twoBoxesPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    #expect(try await host.renderFrame(at: 0).items.count == 2)
    host.captureLimits.maximumItemCount = 1
    await #expect(throws: WebWidgetError.captureTooLarge) { try await host.renderFrame(at: 16) }
  }

  @Test func bordersOfDifferentWidthsAreSentAsSides() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;box-sizing:border-box;
        background:rgb(0,0,255);border-style:solid;border-width:1px 3px 5px 2px;
        border-color:rgb(20,40,120)"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;
        background:rgb(0,0,255);border:2px solid rgb(20,40,120)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The first box's background and its four sides (top, bottom, left, right); the second's
    // uniform border stays on its box.
    let sides = boxes(list, fill: "rgb(20, 40, 120)").map { [$0.x, $0.y, $0.w, $0.h] }
    #expect(sides == [[10, 20, 60, 1], [10, 45, 60, 5], [10, 20, 2, 30], [67, 20, 3, 30]])
    let backgrounds = boxes(list, fill: "rgb(0, 0, 255)")
    #expect(backgrounds.map(\.borderWidth) == [0, 2])
  }

  @Test func solidOutlinesAreSentAsBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgb(0,0,255);
        border-radius:8px;outline:2px solid rgb(220,20,60);outline-offset:1px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A transparent box whose 2px border lies 1px outside the element, its radius grown by 3px.
    let outline = try #require(
      list.items.first { list.string($0.border) == "rgb(220, 20, 60)" && $0.borderWidth == 2 })
    #expect([outline.x, outline.y, outline.w, outline.h] == [7, 17, 66, 36])
    #expect(outline.radius == 11)
    #expect(list.string(outline.fill) == "rgba(0, 0, 0, 0)")
  }

  @Test func hardShadowsAreSentAsBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgb(0,0,255);
        border-radius:6px;box-shadow:4px 3px 0 2px rgba(0,0,0,0.5),-3px -2px 0 rgb(220,20,60)"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;background:rgb(0,0,255);
        box-shadow:4px 3px 2px rgb(0,128,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == 0 }
    // The last shadow first, then the first grown by its spread, then the element.
    #expect(
      boxes.prefix(3).map { [$0.x, $0.y, $0.w, $0.h, $0.radius] } == [
        [7, 18, 60, 30, 6], [12, 21, 64, 34, 8], [10, 20, 60, 30, 6],
      ])
    #expect(
      boxes.prefix(2).map { list.string($0.fill) } == ["rgb(220, 20, 60)", "rgba(0, 0, 0, 0.5)"])
    // A blurred shadow is not sent as a box, but as a shadow item (H114).
    #expect(!boxes.contains { list.string($0.fill) == "rgb(0, 128, 0)" })
    #expect(
      list.items.contains {
        $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue)
          && list.string($0.fill) == "rgb(0, 128, 0)"
      })
  }

  @Test func outlinesFollowDescendantsInTheirLayer() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(0,0,255);outline:2px solid rgb(220,20,60)">
        <div style="width:30px;height:10px;background:rgb(0,160,0)"></div>
        <div style="position:absolute;left:40px;top:0;width:30px;height:10px;background:rgb(0,0,0)"></div>
      </div>
      <div style="width:60px;height:30px;background:rgb(255,220,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The outline after the layer's contents, the next sibling included, and before the
    // positioned child, which has a layer of its own.
    let colors = list.items.filter { $0.kind == 0 }.map {
      $0.borderWidth > 0 ? list.string($0.border) : list.string($0.fill)
    }
    #expect(
      colors == [
        "rgb(0, 0, 255)", "rgb(0, 160, 0)", "rgb(255, 220, 0)", "rgb(220, 20, 60)", "rgb(0, 0, 0)",
      ])
  }

  @Test func layersArePaintedInStackingOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;z-index:0;width:100px;height:60px;background:rgb(0,0,255)">
        <div style="position:absolute;z-index:2;width:10px;height:10px;background:rgb(1,0,0)"></div>
        <div style="position:absolute;width:10px;height:10px;background:rgb(2,0,0)">
          <div style="position:absolute;z-index:-1;width:10px;height:10px;background:rgb(3,0,0)"></div>
          <div style="position:absolute;z-index:1;width:10px;height:10px;background:rgb(4,0,0)"></div>
        </div>
        <div style="width:10px;height:10px;background:rgb(5,0,0)"></div>
        <div style="opacity:0.5;width:10px;height:10px;background:rgb(6,0,0)"></div>
      </div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The context's background, its negative layer (hoisted out of the positioned element that
    // isn't a context), its child in flow, then layers by z-index and in tree order.
    #expect(
      list.items.filter { $0.kind == 0 }.map { list.string($0.fill) } == [
        "rgb(0, 0, 255)", "rgb(3, 0, 0)", "rgb(5, 0, 0)", "rgb(2, 0, 0)", "rgb(6, 0, 0)",
        "rgb(4, 0, 0)", "rgb(1, 0, 0)",
      ])
  }

  @Test func layerContentsArePaintedInPhases() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <div style="background:rgb(1,0,0)">a<span style="background:rgb(2,0,0)">b</span>
        <span style="display:inline-block;background:rgb(3,0,0)">c<div style="float:left;background:rgb(4,0,0)">d</div></span>
      </div>
      <div style="float:left;width:20px;background:rgb(5,0,0)"><div style="background:rgb(6,0,0)">e</div></div>
      <div style="background:rgb(7,0,0)">f</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // Block backgrounds, the float whole, then text and inline boxes in tree order, the inline
    // block whole with its own float.
    let order = list.items.map { item in
      item.kind == 0 ? list.string(item.fill) ?? "" : list.string(item.source) ?? ""
    }
    #expect(
      order == [
        "rgb(1, 0, 0)", "rgb(7, 0, 0)", "rgb(5, 0, 0)", "rgb(6, 0, 0)", "e", "a", "rgb(2, 0, 0)",
        "b",
        "rgb(3, 0, 0)", "rgb(4, 0, 0)", "d", "c", "f",
      ])
  }

  @Test func moreElementsAreStackingContexts() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="isolation:isolate;height:10px;background:rgb(1,0,0)">
        <div style="position:absolute;z-index:-1;width:10px;height:10px;background:rgb(2,0,0)"></div>
      </div>
      <div style="display:flex;height:10px;background:rgb(3,0,0)">
        <div style="z-index:1;width:10px;background:rgb(4,0,0)"></div>
        <div style="width:10px;background:rgb(5,0,0)"><div style="height:5px;background:rgb(6,0,0)"></div></div>
        <div style="width:10px;background:rgb(7,0,0)"></div>
      </div>
      <div style="position:fixed;top:50px;width:10px;height:10px;background:rgb(8,0,0)">
        <div style="position:absolute;z-index:-1;width:10px;height:10px;background:rgb(9,0,0)"></div>
      </div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The isolated block and the fixed element hold their negative layers above their own
    // backgrounds, flex items are painted whole after block backgrounds, and the one with a
    // z-index after the layers with none.
    #expect(
      list.items.filter { $0.kind == 0 }.map { list.string($0.fill) } == [
        "rgb(3, 0, 0)", "rgb(5, 0, 0)", "rgb(6, 0, 0)", "rgb(7, 0, 0)", "rgb(1, 0, 0)",
        "rgb(2, 0, 0)", "rgb(8, 0, 0)", "rgb(9, 0, 0)", "rgb(4, 0, 0)",
      ])
  }

  @Test func flexItemsArePaintedInTheirOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="display:flex;height:10px">
        <div style="order:2;width:10px;background:rgb(1,0,0)"></div>
        <div style="width:10px;background:rgb(2,0,0)"></div>
        <div style="order:-1;width:10px;background:rgb(3,0,0)"></div>
        <div style="width:10px;background:rgb(4,0,0)"></div>
      </div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    #expect(
      list.items.compactMap { list.string($0.fill) }.filter { $0 != "rgba(0, 0, 0, 0)" } == [
        "rgb(3, 0, 0)", "rgb(2, 0, 0)", "rgb(4, 0, 0)", "rgb(1, 0, 0)",
      ])
  }

  @Test func textIsInterleavedWithInlineChildren() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <div>a<span style="background:rgb(1,0,0)">b</span>c<span style="display:none">x</span>d<span
        style="display:inline-block;background:rgb(2,0,0)">e</span>f</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let order = list.items.map { item in
      item.kind == 0 ? list.string(item.fill) ?? "" : list.string(item.source) ?? ""
    }.filter { $0 != "rgba(0, 0, 0, 0)" }
    #expect(order == ["a", "rgb(1, 0, 0)", "b", "c", "d", "rgb(2, 0, 0)", "e", "f"])
  }

  @Test func textShadowsAreSentAsText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <div style="color:rgb(0,0,0);text-shadow:2px 1px 0 rgb(1,0,0),-1px -2px 0 rgb(2,0,0)">ab</div>
      <div style="color:rgb(0,0,0);text-shadow:2px 1px 3px rgb(3,0,0)">cd</div>
      <div style="color:rgb(0,0,0);text-shadow:2px 1px 3px rgb(4,0,0);transform:rotate(5deg)">ef</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The last shadow first, each a copy of the line moved by its offset, then the line. A
    // blurred shadow carries its blur, and is sent only under a translation (H139).
    #expect(
      text.map { list.string($0.fill) } == [
        "rgb(2, 0, 0)", "rgb(1, 0, 0)", "rgb(0, 0, 0)", "rgb(3, 0, 0)", "rgb(0, 0, 0)",
        "rgb(0, 0, 0)",
      ])
    #expect(text.map(\.shadow.0) == [0, 0, 0, 3, 0, 0])
    #expect(text[3].x == text[4].x + 2 && text[3].y == text[4].y + 1)
    #expect(text[0].x == text[2].x - 1 && text[0].y == text[2].y - 2)
    #expect(text[1].x == text[2].x + 2 && text[1].y == text[2].y + 1)
    let glyphs = { (item: LDTXWebWidgetItem) -> [Float] in
      list.glyphs[Int(item.glyphStart)..<Int(item.glyphStart + item.glyphCount)].map(\.x)
    }
    #expect(glyphs(text[1]) == glyphs(text[2]).map { $0 + 2 })
  }

  @Test func bordersOfSideColorsAreSentMitered() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;background:rgb(9,9,9);
        border:4px solid;border-color:rgb(1,0,0) rgb(2,0,0) rgb(3,0,0) rgb(4,0,0)"></div>
      <div style="position:absolute;left:80px;top:10px;width:40px;height:20px;border:4px solid;
        border-color:rgb(5,0,0) rgb(6,0,0);border-radius:4px"></div>
      <div style="position:absolute;left:150px;top:10px;width:40px;height:20px;border:4px solid;
        border-color:rgb(7,0,0) rgb(8,0,0);transform:rotate(5deg)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    // A square border of one width under a translation travels as one mitered box with its
    // sides' colors (H140), as does a rounded one (H154, H161); a rotated one, as before, in its
    // top side's color.
    let sided = try #require(boxes.first { list.string($0.border) == "rgb(1, 0, 0)" })
    #expect(
      sided.mitered == 1 && sided.borderWidth == 4 && list.string(sided.fill) == "rgb(9, 9, 9)")
    #expect(
      [sided.sideColors.0, sided.sideColors.1, sided.sideColors.2].map { list.string($0) } == [
        "rgb(2, 0, 0)", "rgb(3, 0, 0)", "rgb(4, 0, 0)",
      ])
    let rounded = try #require(boxes.first { list.string($0.border) == "rgb(5, 0, 0)" })
    #expect(rounded.mitered == 1 && rounded.radius == 4)
    let rotated = try #require(boxes.first { list.string($0.border) == "rgb(7, 0, 0)" })
    #expect(rotated.mitered == 0)
  }

  @Test func clipPathsAreSentAsRoundedClips() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:30px;
        clip-path:circle(14px);background:rgb(1,0,0)"></div>
      <div style="position:absolute;left:80px;top:10px;width:50px;height:30px;
        clip-path:inset(3px 5px round 6px);background:rgb(2,0,0)">
        <div style="width:80px;height:10px;background:rgb(3,0,0)"></div></div>
      <div style="position:absolute;left:150px;top:10px;width:40px;height:30px;
        clip-path:polygon(0 0,100% 0,0 100%);background:rgb(4,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    func item(_ fill: String) throws -> LDTXWebWidgetItem {
      try #require(list.items.first { list.string($0.fill) == fill })
    }
    // A circle clips its own box as a rounded clip of its radius about the box's center, and an
    // inset one clips the box and its children to the inset rectangle (H141).
    let circle = try item("rgb(1, 0, 0)")
    #expect(circle.hasClip == 1)
    #expect([circle.clip.0, circle.clip.1, circle.clip.2, circle.clip.3] == [16, 11, 28, 28])
    #expect([circle.clipRadii.0, circle.clipRadii.2] == [14, 14])
    for fill in ["rgb(2, 0, 0)", "rgb(3, 0, 0)"] {
      let inset = try item(fill)
      #expect(inset.hasClip == 1)
      #expect([inset.clip.0, inset.clip.1, inset.clip.2, inset.clip.3] == [85, 13, 40, 24])
      #expect([inset.clipRadii.0, inset.clipRadii.3] == [6, 6])
    }
    // Other shapes are not sent as clips.
    #expect(try item("rgb(4, 0, 0)").hasClip == 0)
  }

  @Test func beforeTextIsSentAsALineBeforeTheText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <style>
      .a::before { content: 'Hi '; color: rgb(1, 0, 0) }
      .b::before { content: 'Big '; color: rgb(2, 0, 0); font-size: 30px }
      </style>
      <body style="margin:0;font:16px Helvetica;color:rgb(0,0,0)">
      <div><span class="a">there</span></div>
      <div><span class="b">here</span></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The string in the element's font is sent as a typeset line in its color, ending where the
    // text after it starts (H142); one in another font is not sent.
    #expect(text.map { list.string($0.source) } == ["Hi ", "there", "here"])
    #expect(list.string(text[0].fill) == "rgb(1, 0, 0)" && text[0].typeset == 1)
    #expect(text[0].x == 0 && text[0].y == text[1].y && text[0].h == text[1].h)
    #expect(abs(text[0].x + text[0].w - text[1].x) <= 1)
  }

  @Test func afterTextIsSentAsALineAfterTheText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <style>
      .a::after { content: ' ok'; color: rgb(1, 0, 0) }
      .b::after { content: ' no'; color: rgb(2, 0, 0) }
      .c::after { content: ' wide'; color: rgb(3, 0, 0) }
      </style>
      <body style="margin:0;font:16px Helvetica;color:rgb(0,0,0)">
      <div><span class="a">done</span></div>
      <div><span class="b" style="text-decoration:underline">lined</span></div>
      <div class="c" style="width:44px">clipped</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The string in the element's font is sent as a typeset line in its color, starting where
    // the text before it ends (H148); one under a decoration, or one past the content edge, is
    // not sent.
    #expect(text.map { list.string($0.source) } == ["done", " ok", "lined", "clipped"])
    #expect(list.string(text[1].fill) == "rgb(1, 0, 0)" && text[1].typeset == 1)
    #expect(text[1].x == text[0].x + text[0].w && text[1].y == text[0].y)
  }

  @Test func beforeBoxesAreSentOnTheBaseline() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <style>
      .a::before { content: ''; display: inline-block; width: 10px; height: 10px; margin-right: 4px;
        background: rgb(1, 0, 0) }
      .b::before { content: ''; display: inline-block; width: 10px; height: 10px; margin-right: 4px;
        background: rgb(2, 0, 0); border-radius: 5px }
      </style>
      <body style="margin:0;font:16px Helvetica;color:rgb(0,0,0)">
      <div class="a">Dot</div>
      <div class="b">Round</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A square box is sent before the text, at the content edge, its bottom on the baseline, and
    // the text starts after its margin (H143); a rounded one is not sent.
    let boxIndex = try #require(list.items.firstIndex { list.string($0.fill) == "rgb(1, 0, 0)" })
    let textIndex = try #require(
      list.items.firstIndex { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    let box = list.items[boxIndex]
    let text = list.items[textIndex]
    #expect([box.x, box.w, box.h] == [0, 10, 10])
    #expect(abs(text.x - 14) <= 1)
    #expect(box.y + box.h > text.y && box.y + box.h < text.y + text.h)
    #expect(boxIndex < textIndex)
    #expect(!list.items.contains { list.string($0.fill) == "rgb(2, 0, 0)" })
  }

  @Test func insetAndOutsetBordersAreSentShaded() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;
        border:4px inset rgb(0,120,200)"></div>
      <div style="position:absolute;left:80px;top:10px;width:40px;height:20px;
        border:4px outset rgb(0,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    // An inset border's top and left sides are darkened and its bottom and right lightened, an
    // outset one's the other way round, except that black is not darkened (H147).
    let colors = boxes.filter { $0.mitered == 1 }.map {
      [$0.border, $0.sideColors.0, $0.sideColors.1, $0.sideColors.2].map { list.string($0) }
    }
    #expect(
      colors == [
        ["rgb(0, 70, 116)", "rgb(0, 153, 255)", "rgb(0, 153, 255)", "rgb(0, 70, 116)"],
        ["rgb(84, 84, 84)", "rgb(0, 0, 0)", "rgb(0, 0, 0)", "rgb(84, 84, 84)"],
      ])
  }

  @Test func grooveAndRidgeBordersAreSentAsTwoShadedBorders() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;
        border:4px groove rgb(0,120,200)"></div>
      <div style="position:absolute;left:80px;top:10px;width:40px;height:20px;
        border:5px ridge rgb(0,120,200)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let borders = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) && $0.mitered == 1
    }
    // The outer half shaded as an inset side for a groove and an outset one for a ridge, then
    // the inner half the other way round, each half as deep as half the width rounded up to
    // device pixels, and both seamed at every corner (H175).
    let (dark, light) = ("rgb(0, 70, 116)", "rgb(0, 153, 255)")
    #expect(
      borders.map {
        [$0.border, $0.sideColors.0, $0.sideColors.1, $0.sideColors.2].map { list.string($0) }
      }
        == [
          [dark, light, light, dark], [light, dark, dark, light],
          [light, dark, dark, light], [dark, light, light, dark],
        ])
    #expect(
      borders.map { [$0.x, $0.y, $0.w, $0.h, $0.borderWidth] } == [
        [10, 10, 48, 28, 2], [12, 12, 44, 24, 2], [80, 10, 50, 30, 2.5], [82.5, 12.5, 45, 25, 2.5],
      ])
    #expect(borders.allSatisfy { $0.seamed == 1 })
  }

  @Test func wavyUnderlinesAreSentAsWaves() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px Helvetica">
      <div style="text-decoration:underline wavy rgb(200,0,0)">Wave main bar</div>
      <div style="text-decoration:overline wavy rgb(0,0,200)">Over</div>
      <div style="text-decoration:underline wavy rgb(201,0,0)">jumpy</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A wavy underline is sent as a wave with WebKit's step and control point distance for the
    // font size, whole over descenders as WebKit strokes it (H157); a wavy overline isn't sent
    // (H155).
    let waves = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindWave.rawValue) }
    #expect(waves.map { list.string($0.fill) } == ["rgb(200, 0, 0)", "rgb(201, 0, 0)"])
    #expect(waves.first?.shadow.0 == 4 && waves.first?.shadow.1 == 1.6875)
    #expect(waves.first?.h == 1.5)
  }

  @Test func roundedBordersOfFourColorsAreSentMitered() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;border:4px solid;
        border-radius:8px;border-color:rgb(1,0,0) rgb(2,0,0) rgb(3,0,0) rgb(4,0,0)"></div>
      <div style="position:absolute;left:80px;top:10px;width:40px;height:20px;border:4px solid;
        border-radius:8px;border-color:rgb(5,0,0) rgb(6,0,0) rgb(5,0,0) rgb(6,0,0)"></div>
      <div style="position:absolute;left:150px;top:10px;width:40px;height:20px;border:4px solid;
        border-radius:8px 4px;border-color:rgb(7,0,0) rgb(8,0,0) rgb(9,0,0) rgb(10,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // Rounded corners of one radius are sent mitered with their radius, whether all four sides
    // differ (H154) or some share a color (H161); others draw in their top side's color, as
    // before.
    let mitered = list.items.filter { $0.mitered == 1 }
    #expect(mitered.map { list.string($0.border) } == ["rgb(1, 0, 0)", "rgb(5, 0, 0)"])
    #expect(mitered.allSatisfy { $0.radius == 8 })
  }

  @Test func insetBordersAreShadedInSinglePrecision() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:40px;height:20px;border:4px inset rgb(200,120,60)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The lightened bottom side's blue is 60 / 200 of 255, 76.5, which WebKit's single
    // precision rounds down (H161).
    let border = list.items.first { $0.mitered == 1 }
    #expect(border.map { list.string($0.sideColors.1) } == "rgb(255, 153, 76)")
  }

  @Test func decimalMarkersAreSentAsTabularText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <ol style="margin:0;padding-left:40px" start="9">
      <li style="color:rgb(3,0,0)">Nine</li>
      <li style="color:rgb(4,0,0)">Ten</li>
      </ol>
      <ol style="margin:0;padding-left:40px" reversed>
      <li style="color:rgb(5,0,0)">Back</li>
      </ol>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // Each item's number and suffix are sent before its text as a typeset line in tabular
    // figures, in the marker's color, ending at the content edge (H149); a reversed list's
    // marker is not sent.
    #expect(text.map { list.string($0.source) } == ["9. ", "Nine", "10. ", "Ten", "Back"])
    let markers = [text[0], text[2]]
    #expect(markers.map { list.string($0.fill) } == ["rgb(3, 0, 0)", "rgb(4, 0, 0)"])
    #expect(
      markers.allSatisfy { $0.typeset == 1 && $0.tabular == 1 && abs($0.x + $0.w - 40) < 0.01 })
    #expect(text[1].tabular == 0)
  }

  @Test func romanAndAlphabeticMarkersAreSentAsText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <ol style="margin:0;padding-left:56px;list-style:lower-roman" start="1994"><li>A</li></ol>
      <ol style="margin:0;padding-left:40px;list-style:upper-roman" start="4"><li>B</li></ol>
      <ol style="margin:0;padding-left:40px;list-style:lower-alpha" start="27"><li>C</li></ol>
      <ol style="margin:0;padding-left:40px;list-style:upper-latin" start="2"><li>D</li></ol>
      <ol style="margin:0;padding-left:40px;list-style:lower-greek"><li>E</li></ol>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // Roman numerals and letters as the counter styles write them (H192); Greek isn't sent.
    #expect(
      text.map { list.string($0.source) } == [
        "mcmxciv. ", "A", "IV. ", "B", "aa. ", "C", "B. ", "D", "E",
      ])
  }

  @Test func strokedTextIsSentAsAStrokedCopyOverTheUnsmoothedText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 20px Helvetica">
      <div style="color:rgb(0,0,160);-webkit-text-stroke:1.5px rgb(200,0,0)">Stroke</div>
      <div style="color:rgb(0,160,0)">Plain</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let lines = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The stroked text is filled without smoothing, with the stroke's width it is filled under,
    // then copied stroked in the stroke's color; other text is sent as before (H153, H166).
    #expect(lines.map { list.string($0.source) } == ["Stroke", "Stroke", "Plain"])
    #expect(
      lines.map { list.string($0.fill) } == ["rgb(0, 0, 160)", "rgb(200, 0, 0)", "rgb(0, 160, 0)"])
    #expect(lines.map(\.unsmoothed) == [1, 0, 0])
    #expect(lines.map(\.shadow.1) == [1.5, 1.5, 0])
    #expect(lines[0].x == lines[1].x && lines[0].y == lines[1].y)
  }

  @Test func blurredInsetShadowsAreSentInsideThePaddingBox() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:40px;height:20px;border:3px solid rgb(0,120,0);box-shadow:inset 4px 3px 5px 2px rgb(0,0,160)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A blurred inset shadow is a shadow item inside the padding box, marked inner (H152).
    let shadow = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) })
    #expect(shadow.inner == 1)
    #expect(list.string(shadow.fill) == "rgb(0, 0, 160)")
    #expect(shadow.x == 13 && shadow.y == 13 && shadow.w == 40 && shadow.h == 20)
    #expect(shadow.shadow.0 == 5 && shadow.shadow.1 == 4 && shadow.shadow.2 == 3)
    #expect(shadow.shadow.3 == 2)
  }

  @Test func boxesUnderADropShadowFilterAreSentWithTheirShadow() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:40px;height:20px;filter:drop-shadow(5px 4px 6px rgb(0,0,160));background:rgb(1,0,0)"></div>
      <div style="margin:10px;width:40px;height:20px;filter:drop-shadow(4px 4px 0 rgb(0,0,0));background:rgb(2,0,0)"></div>
      <div style="margin:10px;width:40px;height:20px;filter:drop-shadow(4px 4px 2px rgb(0,0,0));background:rgb(3,0,0)">Text</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A lone box's shadow is sent before it, offset, and blurred as H145 blurs a box, or sharp
    // without a blur (H151); a box with content is sent without its shadow.
    let blurred = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindBlur.rawValue) })
    #expect(list.string(blurred.fill) == "rgb(0, 0, 160)")
    #expect(blurred.x == 15 && blurred.y == 14 && blurred.w == 40 && blurred.h == 20)
    #expect(
      blurred.shadow.0 == Float(
        max(2, (6 * 3 * (2 * Float.pi).squareRoot() / 4 + 0.5).rounded(.down))) / 2)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    let sharp = try #require(boxes.first { list.string($0.fill) == "rgb(0, 0, 0)" })
    #expect(sharp.x == 14 && sharp.y == 44)
    let order = boxes.map { list.string($0.fill) }
    #expect(order.prefix(3) == ["rgb(1, 0, 0)", "rgb(0, 0, 0)", "rgb(2, 0, 0)"])
    #expect(boxes.filter { list.string($0.fill) == "rgb(0, 0, 0)" }.count == 1)
  }

  @Test func boxesBlendingByMultiplyingAreMarked() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:40px;height:20px;mix-blend-mode:multiply;background:rgb(1,0,0)"></div>
      <div style="width:40px;height:20px;mix-blend-mode:screen;background:rgb(2,0,0)"></div>
      <div style="width:40px;height:20px;mix-blend-mode:multiply;background:rgb(3,0,0)">Text</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    // A lone box that multiplies or screens is marked to blend so (H150, H177); a box with
    // content is sent as before.
    let blends = ["rgb(1, 0, 0)", "rgb(2, 0, 0)", "rgb(3, 0, 0)"].map { fill in
      boxes.first { list.string($0.fill) == fill }?.blend
    }
    #expect(blends == [1, 2, 0])
  }

  @Test func backgroundImagesAreSentAsTiles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    let source =
      "data:image/gif;base64,R0lGODlhAQABAIAAAP8AAP///yH5BAAAAAAALAAAAAABAAEAAAICRAEAOw=="
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;
        background:url(\(source)) 0 0/20px 10px"></div>
      <div style="position:absolute;left:60px;top:10px;width:30px;height:20px;
        background:url(\(source)) 0 0/20px 10px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let images = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindImage.rawValue) }
    // Tiles that cover their box exactly are sent as one image over the box, marked tiled with
    // its first tile (H181, H200); a box they don't cover exactly sends none.
    #expect(images.map { [$0.x, $0.y, $0.w, $0.h] } == [[10, 10, 40, 20]])
    #expect(images.map(\.tiled) == [1])
    #expect(
      images.map { [$0.gradient.0, $0.gradient.1, $0.gradient.2, $0.gradient.3] } == [
        [10, 10, 20, 10]
      ])
    #expect(images.allSatisfy { list.string($0.source) == source })
  }

  @Test func boxesUnderAColorFilterAreSentFiltered() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:40px;height:20px;filter:grayscale(1);background:rgb(255,140,0)"></div>
      <div style="width:40px;height:20px;filter:grayscale(0.5);background:rgb(255,140,0)"></div>
      <div style="width:40px;height:20px;filter:grayscale(1);background:rgb(255,0,1)">Text</div>
      <div style="width:40px;height:20px;filter:hue-rotate(90deg);background:rgb(255,140,0)"></div>
      <div style="width:40px;height:20px;filter:contrast(0.5);background:rgb(255,140,0)"></div>
      <div style="width:40px;height:20px;filter:brightness(0.8) contrast(1.2);background:rgb(255,140,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let fills = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
      .map { list.string($0.fill) }
    // A lone box takes its color through WebKit's matrix in 256ths, truncated, its sum floored
    // and its intercept rounded (H178, H179); a box with content is sent unfiltered.
    #expect(fills.contains("rgb(153, 153, 153)"))
    #expect(fills.contains("rgb(204, 146, 76)"))
    #expect(fills.contains("rgb(255, 0, 1)"))
    #expect(fills.contains("rgb(0, 209, 54)"))
    #expect(fills.contains("rgb(191, 134, 64)"))
    // A list applies each function in turn, contrast in floats rounded (H180).
    #expect(fills.contains("rgb(218, 108, 0)"))
  }

  @Test func underlinesOverDescendersSkipInk() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:20px Helvetica">
      <div style="text-decoration:underline;color:rgb(1,0,0)">gypsy</div>
      <div style="text-decoration:underline;color:rgb(2,0,0)">ACE</div>
      <div style="text-decoration:underline dotted;color:rgb(3,0,0)">gypsy</div>
      <div style="text-decoration:underline double;color:rgb(4,0,0)">gypsy</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    // A solid underline over descenders is sent marked to skip their ink (H156), as is every
    // dash of a dotted one (H160); one over no descenders is sent as before.
    let marks = ["rgb(1, 0, 0)", "rgb(2, 0, 0)", "rgb(3, 0, 0)"].map { fill in
      boxes.first { list.string($0.fill) == fill }?.skipsInk
    }
    #expect(marks == [1, 0, 1])
    let dots = boxes.filter { list.string($0.fill) == "rgb(3, 0, 0)" }
    #expect(dots.count > 1 && dots.allSatisfy { $0.skipsInk == 1 })
    // Both lines of a double one are marked (H159).
    #expect(boxes.filter { list.string($0.fill) == "rgb(4, 0, 0)" }.map(\.skipsInk) == [1, 1])
  }

  @Test func discMarkersAreSentAsCircles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:16px Helvetica">
      <ul style="margin:0;padding-left:40px">
      <li style="color:rgb(3,0,0)">Disc</li>
      <li style="color:rgb(4,0,0);list-style-type:decimal">Decimal</li>
      <li style="color:rgb(5,0,0);list-style-type:square">Square</li>
      </ul>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A disc is sent before its item's text as a unit circle under a map that scales it to the
    // disc and moves it to WebKit's place for it, ending more than 8 pixels before the content
    // edge (H144); a decimal marker is not sent.
    let discIndex = try #require(
      list.items.firstIndex { $0.kind == 0 && list.string($0.fill) == "rgb(3, 0, 0)" })
    let textIndex = try #require(
      list.items.firstIndex { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    let disc = list.items[discIndex]
    #expect([disc.x, disc.y, disc.w, disc.h, disc.radius] == [0, 0, 1, 1, 0.5])
    #expect(disc.m.0 == disc.m.3 && disc.m.1 == 0 && disc.m.2 == 0)
    // Its diameter is a third of Helvetica's ascent, 1577 of its 2048 units to the em raised by
    // 2 pixels, plus a half, in floats rather than layout units (H169).
    #expect(disc.m.0 == (16 * 1577 / 2048 + 2) / 3 + 0.5)
    #expect(disc.m.4 + disc.m.0 < 32 && disc.m.4 > 20)
    #expect(discIndex < textIndex)
    #expect(!list.items.contains { $0.kind == 0 && list.string($0.fill) == "rgb(4, 0, 0)" })
    // A square marker fills the disc's rectangle, a unit square under the same map (H176).
    let square = try #require(
      list.items.first { $0.kind == 0 && list.string($0.fill) == "rgb(5, 0, 0)" })
    #expect([square.x, square.y, square.w, square.h, square.radius] == [0, 0, 1, 1, 0])
    #expect(square.m.0 == disc.m.0 && square.m.3 == disc.m.3 && square.m.4 == disc.m.4)
  }

  @Test func boxesUnderABlurFilterAreSentBlurred() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;filter:blur(2px);
        background:rgb(5,0,0)"></div>
      <div style="position:absolute;left:60px;top:10px;width:40px;height:20px;filter:blur(0.5px);
        background:rgb(6,0,0)"></div>
      <div style="position:absolute;left:110px;top:10px;width:40px;height:20px;filter:blur(2px);
        background:rgb(7,0,0);border-radius:4px"></div>
      <div style="position:absolute;left:160px;top:10px;width:40px;height:20px;filter:blur(2px);
        background:rgb(8,0,0)">Text</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A box alone under a blur filter is sent blurred by half the kernel WebKit sizes for the
    // deviation, at least 2 pixels (H145); a rounded box or one with content is not.
    let blur = UInt8(LDTXWebWidgetItemKindBlur.rawValue)
    let blurred = list.items.filter { $0.kind == blur }
    #expect(blurred.map { list.string($0.fill) } == ["rgb(5, 0, 0)", "rgb(6, 0, 0)"])
    #expect(blurred.map(\.shadow.0) == [2, 1])
    #expect(blurred.map { [$0.x, $0.y, $0.w, $0.h] } == [[10, 10, 40, 20], [60, 10, 40, 20]])
    #expect(list.items.contains { $0.kind == 0 && list.string($0.fill) == "rgb(7, 0, 0)" })
    #expect(list.items.contains { $0.kind == 0 && list.string($0.fill) == "rgb(8, 0, 0)" })
  }

  @Test func doubleBordersAreSentAsTwoBorders() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgb(255,220,0);
        border:6px double rgb(0,0,255);border-radius:10px"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;background:rgb(255,220,0);
        border:6px double rgb(0,0,255)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == 0 && $0.borderWidth > 0 }
    #expect(
      boxes.map { [$0.x, $0.y, $0.w, $0.h, $0.radius, $0.borderWidth] } == [
        [10, 20, 72, 42, 10, 2], [14, 24, 64, 34, 6, 2], [100, 20, 72, 42, 0, 2],
        [104, 24, 64, 34, 0, 2],
      ])
    #expect(
      boxes.map { list.string($0.fill) } == [
        "rgb(255, 220, 0)", "rgba(0, 0, 0, 0)", "rgb(255, 220, 0)", "rgba(0, 0, 0, 0)",
      ])
    // The square one's sides meet on their corners' diagonals (H120).
    #expect(boxes.map(\.mitered) == [0, 0, 1, 1])
  }

  @Test func shadowsAroundTranslucentBoxesAreSentAsParts() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgba(0,0,255,0.4);
        box-shadow:6px 4px 0 1px rgb(220,20,60)"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;background:rgba(0,0,255,0.4);
        border-radius:4px;box-shadow:6px 4px 0 rgb(0,160,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The shadow box (15, 23, 62, 32) outside the border box (10, 20, 60, 30).
    let parts = list.items.filter { list.string($0.fill) == "rgb(220, 20, 60)" }
    #expect(
      parts.map { [$0.x, $0.y, $0.w, $0.h] } == [
        [15, 50, 62, 5], [70, 23, 7, 27],
      ])
    // A rounded box that doesn't cover its shadow sends none.
    #expect(!list.items.contains { list.string($0.fill) == "rgb(0, 160, 0)" })
  }

  @Test func insetShadowsAreSentAsParts() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgb(255,220,0);
        border:2px solid rgb(0,0,255);box-shadow:inset 5px 3px 0 1px rgb(1,0,0),0 0 0 2px rgb(2,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The padding box (12, 22, 60, 30) outside the hole (18, 26, 58, 28): above it and to its left.
    let parts = list.items.filter { list.string($0.fill) == "rgb(1, 0, 0)" }
    #expect(parts.map { [$0.x, $0.y, $0.w, $0.h] } == [[12, 22, 60, 4], [12, 26, 6, 26]])
    // The outer shadow is still sent, under the element.
    #expect(list.items.first.map { list.string($0.fill) } == "rgb(2, 0, 0)")
  }

  @Test func clippedBackgroundsAreSentAtTheirBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;padding:3px;background:rgb(255,220,0);
        border:4px solid rgba(0,0,255,0.3);border-radius:10px;background-clip:content-box"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == 0 }
    // The background inset by the border and padding, its radius shrunk by as much, then the border.
    #expect(
      boxes.map { [$0.x, $0.y, $0.w, $0.h, $0.radius, $0.borderWidth] } == [
        [17, 27, 60, 30, 3, 0], [10, 20, 74, 44, 10, 4],
      ])
    #expect(boxes.map { list.string($0.fill) } == ["rgb(255, 220, 0)", "rgba(0, 0, 0, 0)"])
    // The border is painted in a layer, as over the background WebKit paints it with (H121).
    #expect(boxes.map(\.layered) == [0, 1])
  }

  @Test func dashedBordersAreSentAsRectangles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:90px;height:24px;background:rgb(255,220,0);
        border:3px dashed rgb(0,0,255)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let blue = list.items.filter { list.string($0.fill) == "rgb(0, 0, 255)" }
    // The left side, 30px long: 6px squares at its ends and one 6px dash between 6px gaps.
    let left = blue.filter { $0.x == 10 && $0.w == 3 }.map { [$0.y, $0.h] }
    #expect(left == [[20, 6], [44, 6], [32, 6]])
    // The top side, 96px long: 6px squares, then 9px dashes from a phase of 7.5px.
    let top = blue.filter { $0.y == 20 && $0.h == 3 }.map { [$0.x, $0.w] }
    #expect(top.prefix(4) == [[10, 6], [100, 6], [16, 1.5], [26.5, 9]])
  }

  @Test func dottedBordersAreSentAsSquares() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;background:rgb(255,220,0);
        border:2px dotted rgb(0,0,255)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let blue = list.items.filter { list.string($0.fill) == "rgb(0, 0, 255)" }
    // The top side, 64px long: 2px end squares, then 2px dots after a 1px gap.
    let top = blue.filter { $0.y == 20 && $0.h == 2 }.map { [$0.x, $0.w] }
    #expect(top.prefix(4) == [[10, 2], [72, 2], [13, 2], [17, 2]])
    // The left side, 34px long, after the top and bottom sides' end squares: dots from a whole gap.
    let left = blue.filter { $0.x == 10 && $0.w == 2 }.map { [$0.y, $0.h] }.dropFirst(2)
    #expect(Array(left.prefix(3)) == [[20, 2], [52, 2], [24, 2]])
  }

  @Test func styledOutlinesAreSentAsBorders() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 200, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;outline:6px double rgb(1,0,0)"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;outline:2px dotted rgb(2,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A double outline as two borders a third of its width, the inner one inset by two thirds.
    let double = list.items.filter {
      list.string($0.border) == "rgb(1, 0, 0)" && $0.borderWidth > 0
    }
    #expect(
      double.map { [$0.x, $0.y, $0.w, $0.h, $0.borderWidth] } == [
        [4, 14, 72, 42, 2], [8, 18, 64, 34, 2],
      ])
    #expect(double.map(\.mitered) == [1, 1])
    // A dotted outline as the dotted border's squares around the outline box.
    let dots = list.items.filter { list.string($0.fill) == "rgb(2, 0, 0)" }
    #expect(
      dots.prefix(3).map { [$0.x, $0.y, $0.w, $0.h] } == [
        [98, 18, 2, 2], [160, 18, 2, 2], [101, 18, 2, 2],
      ])
  }

  @Test func hardStopGradientsAreSentAsRectangles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px;width:60px;height:30px;border:2px solid rgb(0,0,0);
        background:linear-gradient(to left, rgb(1,0,0) 15px, rgb(2,0,0) 15px, rgb(2,0,0) 50%, rgb(3,0,0) 50%)"></div>
      <div style="position:absolute;left:100px;top:20px;width:60px;height:30px;
        background:linear-gradient(90deg, rgb(4,0,0), rgb(5,0,0))"></div>
      <div style="position:absolute;left:200px;top:20px;width:60px;height:30px;
        background:linear-gradient(90deg, rgb(6,0,0) 50%, rgba(7,0,0,0.5) 50%)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // From the right edge of the padding box (12, 22, 60, 30): 15px, then to the middle, then the rest.
    let rects = list.items.filter { $0.kind == 0 && $0.borderWidth == 0 }.map {
      [$0.x, $0.y, $0.w, $0.h]
    }
    #expect(rects.prefix(3) == [[57, 22, 15, 30], [42, 22, 15, 30], [12, 22, 30, 30]])
    // A smooth gradient is not sent.
    #expect(!list.items.contains { list.string($0.fill) == "rgb(4, 0, 0)" })
    // A translucent segment is sent as a gradient, which Core Graphics dithers (H167).
    #expect(!list.items.contains { list.string($0.fill) == "rgb(6, 0, 0)" })
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    #expect(
      gradients.map { list.string($0.source) }.contains(
        "rgb(6, 0, 0) 0.5;rgba(7, 0, 0, 0.5) 0.5"))
  }

  @Test func overflowClipsCutSquareBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 300, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:10px;top:20px">
        <div style="overflow:hidden;width:40px;height:20px;border:1px solid rgb(0,0,0)">
          <div style="margin:-4px 0 0 -6px;width:60px;height:34px;background:rgb(1,0,0)"></div>
          <div style="margin-top:20px;height:10px;background:rgb(2,0,0)"></div>
          <div style="position:absolute;left:30px;top:10px;width:30px;height:20px;background:rgb(3,0,0)"></div>
        </div>
        <div style="overflow-x:clip;width:40px;height:20px">
          <div style="margin-left:-6px;width:60px;height:34px;background:rgb(4,0,0)"></div>
        </div>
      </div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let rect = { (fill: String) in
      list.items.filter { list.string($0.fill) == fill }.map { [$0.x, $0.y, $0.w, $0.h] }
    }
    // Cut to the padding box (11, 21, 40, 20); a box wholly outside it is dropped.
    #expect(rect("rgb(1, 0, 0)") == [[11, 21, 40, 20]])
    #expect(rect("rgb(2, 0, 0)").isEmpty)
    // The positioned child's containing block is outside the clip, so it escapes it.
    #expect(rect("rgb(3, 0, 0)") == [[40, 30, 30, 20]])
    // Clipped on one axis only.
    #expect(rect("rgb(4, 0, 0)") == [[10, 42, 40, 34]])
  }

  @Test func underlinesAreSentAsBoxesUnderTheirText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline rgb(200,0,0)">Underlined 123</div>
      <div>Plain <span style="text-decoration:underline rgb(0,0,200)">marked</span></div>
      <div style="text-decoration:underline">jumpy</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let kinds = list.items.map(\.kind)
    let underlines = list.items.enumerated().filter { $0.element.kind == 0 && $0.element.h < 3 }
    // One under the block's text, one under the span's, and one under the line whose glyphs
    // may descend through it, marked for the renderer to skip their ink (H156).
    #expect(underlines.count == 3)
    #expect(underlines.map(\.element.skipsInk) == [0, 0, 1])
    for (index, box) in underlines {
      // Each is painted just before its line, below the baseline by the auto offset of 1px.
      #expect(kinds[index + 1] == UInt8(LDTXWebWidgetItemKindText.rawValue))
      let text = list.items[index + 1]
      // Under the line's box, which a span's text starts within a pixel after (H115).
      #expect(text.x - box.x >= 0 && text.x - box.x < 1)
      #expect(box.w == text.w)
      #expect(box.y > text.y + 17 && box.y < text.y + text.h)
    }
  }

  @Test func overlinesAndLineThroughsAreSentAsBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:overline line-through rgb(200,0,0)">Both 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = UInt8(LDTXWebWidgetItemKindText.rawValue)
    let kinds = list.items.map(\.kind)
    let line = try #require(kinds.firstIndex(of: text))
    try #require(line > 0 && line + 1 < kinds.count)
    // The overline is painted before the text, at the box top, and the line-through after it,
    // across the middle of the glyphs.
    let overline = list.items[line - 1]
    let lineThrough = list.items[line + 1]
    #expect(kinds[line - 1] == 0 && kinds[line + 1] == 0)
    #expect(overline.y == list.items[line].y.rounded() && overline.h < 3)
    #expect(lineThrough.y > list.items[line].y + 9 && lineThrough.y < list.items[line].y + 14)
  }

  @Test func doubleDecorationsAreSentAsTwoBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline double rgb(200,0,0)">Double 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let kinds = list.items.map(\.kind)
    let line = try #require(kinds.firstIndex(of: UInt8(LDTXWebWidgetItemKindText.rawValue)))
    try #require(line >= 2)
    // Two lines before the text, the second two thicknesses below the first.
    let first = list.items[line - 2]
    let second = list.items[line - 1]
    #expect(kinds[line - 2] == 0 && kinds[line - 1] == 0)
    #expect(first.h < 3 && second.h == first.h && second.y == first.y + 2 * first.h)
  }

  @Test func dottedAndDashedDecorationsAreSentAsParts() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline dotted rgb(200,0,0) 2px">Dots</div>
      <div style="text-decoration:underline dashed rgb(0,0,200) 2px">Dashes</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    for (fill, length) in [("rgb(200, 0, 0)", Float(2)), ("rgb(0, 0, 200)", 4)] {
      let parts = boxes(list, fill: fill)
      #expect(parts.count > 2)
      // Parts a thickness (dots) or two (dashes) long, as far apart, the last one cut.
      for (part, next) in zip(parts, parts.dropFirst()) {
        #expect(part.w == length && part.h == 2 && next.x == part.x + 2 * length)
      }
      #expect(parts.last!.w <= length)
    }
  }

  @Test func lineThroughsStartAtTheUnroundedBoxTop() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:absolute;left:8px;height:56px;font:400 18px system-ui;\
      text-decoration:line-through rgb(200,0,0);transform:rotate(3deg)">Rotated 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let line = try #require(boxes(list, fill: "rgb(200, 0, 0)").first)
    // The text box's top is -0.0996, half the leading of a 21px line over the font's 21.2; its
    // client rect rounds it to -0.0938, which would put the line's origin past device row 18.
    let m = line.m
    let y = 2 * (m.1 * line.x + m.3 * line.y + m.5)
    #expect(abs(y - 18) < 1e-3)
  }

  @Test func translatedDecorationsAreSentWhereTheyLand() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline rgb(200,0,0);transform:translate(10.25px,0.3px)">Moved 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let line = try #require(boxes(list, fill: "rgb(200, 0, 0)").first)
    let text = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    // The text keeps its element's translation; the underline is sent untransformed on whole
    // device pixels, where WebKit's graphics context snaps it.
    #expect(text.m.4 == 10.25 && text.m.5 == 0.3)
    #expect(line.m.4 == 0 && line.m.5 == 0)
    #expect(line.x == text.x + 10.5 && (line.y * 2).rounded() == line.y * 2)
  }

  @Test func scaledDecorationsStartOnDevicePixels() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline line-through rgb(200,0,0);transform:scale(1.13,0.87)">\
      Scaled 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let lines = boxes(list, fill: "rgb(200, 0, 0)")
    let text = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    #expect(lines.count == 2)
    // Each line keeps its element's scale, with its origin in the map's translation on the device
    // pixel WebKit's graphics context snaps it to, where the renderer won't snap it again.
    for line in lines {
      #expect(line.x == 0 && line.y == 0)
      #expect(line.m.0 == text.m.0 && line.m.3 == text.m.3)
      #expect((line.m.4 * 2).rounded() == line.m.4 * 2 && (line.m.5 * 2).rounded() == line.m.5 * 2)
    }
  }

  @Test func rotatedDecorationsStartOnDevicePixels() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="text-decoration:underline line-through rgb(200,0,0);transform:rotate(3deg)">\
      Rotated 123</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let lines = boxes(list, fill: "rgb(200, 0, 0)")
    let text = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    #expect(lines.count == 2)
    // The renderer snaps a box in its own coordinates before its rotation, which would undo the
    // device pixel WebKit snaps the line's origin to, so the origin travels in the translation.
    for line in lines {
      #expect(line.x == 0 && line.y == 0)
      #expect(line.m.0 == text.m.0 && line.m.1 == text.m.1 && line.m.2 == text.m.2)
      #expect((line.m.4 * 2).rounded() == line.m.4 * 2 && (line.m.5 * 2).rounded() == line.m.5 * 2)
    }
  }

  @Test func clippedItemsCarryTheirClip() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="margin:8px;overflow:hidden;width:70px;height:13px;white-space:nowrap">Clipped text runs on</div>
      <div style="margin:8px;overflow:hidden;width:40px;height:24px">
      <div style="width:10px;height:10px;background:rgb(0,160,0)"></div>
      <div style="margin:-4px 0 0 -6px;width:60px;height:34px;border:3px solid rgb(0,0,255)"></div></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    let bordered = try #require(list.items.first { $0.borderWidth == 3 })
    // The text is cut by its own element's overflow, the bordered box by its parent's, both in
    // canvas pixels; the box inside the clip carries none.
    #expect(
      text.hasClip == 1 && [text.clip.0, text.clip.1, text.clip.2, text.clip.3] == [8, 8, 70, 13])
    #expect(bordered.hasClip == 1 && [bordered.clip.0, bordered.clip.1] == [8, 29])
    #expect(boxes(list, fill: "rgb(0, 160, 0)").first?.hasClip == 0)
  }

  @Test func cornersOfDifferentRadiiAreSentEach() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(0,0,255);border-radius:0 12px 4px 8px"></div>
      <div style="width:60px;height:30px;background:rgb(0,160,0);border-radius:6px"></div>
      <div style="width:60px;height:30px;background:rgb(255,0,0);border:2px solid rgb(0,0,0);
      border-radius:3px 9px"></div></body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let blue = try #require(boxes(list, fill: "rgb(0, 0, 255)").first)
    let green = try #require(boxes(list, fill: "rgb(0, 160, 0)").first)
    let red = try #require(boxes(list, fill: "rgb(255, 0, 0)").first)
    // The largest radius is the box's; equal corners, and a bordered box's, send none.
    #expect(
      blue.radius == 12
        && [blue.radii.0, blue.radii.1, blue.radii.2, blue.radii.3] == [0, 12, 4, 8])
    #expect(green.radius == 6 && green.radii.0 == 0 && green.radii.1 == 0)
    #expect(red.radius == 3 && red.radii.1 == 0)
  }

  @Test func smoothGradientsAreSentWithTheirLineAndStops() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:80px;height:40px;border:2px solid rgb(0,0,0);
      background:linear-gradient(90deg,rgb(255,0,0),rgb(0,255,0),rgb(0,0,255) 60px)"></div>
      <div style="width:40px;height:40px;background:linear-gradient(0.5turn,rgba(255,0,0,0.5) 25%,rgb(0,0,255))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    try #require(gradients.count == 2)
    // The padding box, a line across it through its center, and the middle stop spread halfway
    // between its neighbors, the last in pixels a fraction of the line.
    let across = gradients[0]
    #expect([across.x, across.y, across.w, across.h] == [2, 2, 80, 40])
    #expect(
      [across.gradient.0, across.gradient.1, across.gradient.2, across.gradient.3]
        == [2, 22, 82, 22])
    #expect(
      list.string(across.source)
        == "rgb(255, 0, 0) 0;rgb(0, 255, 0) 0.375;rgb(0, 0, 255) 0.75")
    // A half turn runs down.
    let down = gradients[1]
    #expect(
      [down.gradient.0, down.gradient.1, down.gradient.2, down.gradient.3] == [20, 44, 20, 84])
    #expect(list.string(down.source) == "rgba(255, 0, 0, 0.5) 0.25;rgb(0, 0, 255) 1")
    // Under a border WebKit paints the gradient through a pattern of its padding box (H123).
    #expect(gradients.map(\.tiled) == [1, 0])
  }

  @Test func smallCapsAreMarked() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="font:400 18px system-ui;font-variant:small-caps">Small</div>
      <div style="font:400 18px system-ui">Caps</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    #expect(text.map { list.string($0.source) } == ["Small", "Caps"])
    #expect(text.map(\.smallCaps) == [1, 0])
  }

  @Test func sizedGradientsAreSentATileAnItem() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:64px;height:32px;\
      background:linear-gradient(45deg,rgb(200,0,0),rgb(0,0,200)) 0 0/16px 16px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // Eight tiles, row by row, each a gradient laid out over its own tile (H204).
    #expect(gradients.count == 8)
    #expect(gradients.map(\.x) == [0, 16, 32, 48, 0, 16, 32, 48])
    #expect(gradients.map(\.y) == [0, 0, 0, 0, 16, 16, 16, 16])
    #expect(gradients.allSatisfy { $0.w == 16 && $0.h == 16 })
    #expect(Set(gradients.map { $0.gradient.2 - $0.x }).count == 1)
  }

  @Test func layeredBackgroundGradientsAreSentBottomFirst() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:70px;height:30px;background:linear-gradient(rgb(255,255,255),rgb(0,0,0)),\
      linear-gradient(to right,rgb(200,0,0),rgb(0,0,200))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // The last listed layer, the horizontal one, is painted first (H215).
    try #require(gradients.count == 2)
    #expect(gradients[0].gradient.1 == gradients[0].gradient.3)
    #expect(gradients[1].gradient.0 == gradients[1].gradient.2)
  }

  @Test func gradientColorHintsBecomeNineStops() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:70px;height:30px;\
      background:linear-gradient(to right,rgb(200,0,0),30%,rgb(0,0,200))"></div>
      <div style="width:70px;height:30px;\
      background:linear-gradient(to right,rgb(200,0,0),50%,rgb(0,0,200))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    try #require(gradients.count == 2)
    let stops = gradients.map { list.string($0.source)?.split(separator: ";") ?? [] }
    // A hint at 30% becomes nine stops between the two colors, two before it; one midway is
    // dropped (H214).
    #expect(stops.map(\.count) == [11, 2])
    #expect(stops[0][3].hasSuffix(" 0.3") || stops[0][3].hasSuffix(" 0.30000001192092896"))
  }

  @Test func ellipticalShadowsSendTheirVerticalRadius() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:70px;height:26px;background:rgb(255,255,255);\
      border-radius:30px / 12px;box-shadow:0 2px 6px rgba(0,0,0,0.5)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The shadow carries the box's horizontal radii and its vertical one (H212).
    let shadows = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) }
    #expect(shadows.count == 1)
    #expect(shadows.first.map { [$0.radii.0, $0.radii.2, $0.radiusY] } == [30, 30, 12])
  }

  @Test func roundedDashedOutlinesAreSentAsDashedBorderItems() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;padding:10px">
      <div style="width:50px;height:20px;outline:2px dashed rgb(0,0,160);outline-offset:2px;\
      border-radius:6px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // Around the outline box, the radius grown by the offset and the width (H221).
    let borders = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue)
    }
    #expect(
      borders.map { [$0.x, $0.y, $0.w, $0.h, $0.radius, $0.borderWidth] } == [
        [6, 6, 58, 28, 10, 2]
      ])
    #expect(borders.map { list.string($0.border) } == [nil])
  }

  @Test func dashedSidesOfOtherColorsAreClippedAtTheirCorners() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:26px;border:2px dashed rgb(200,0,0);\
      border-left-color:rgb(0,0,200);border-right-color:rgb(0,0,200)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // Each side's corner squares are cut along the corners' diagonals into polygons of its
    // color, as WebKit clips a mitered dashed side (H226): one per corner for each side.
    let paths = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindPath.rawValue) }
    #expect(paths.count == 8)
    #expect(paths.filter { list.string($0.fill) == "rgb(200, 0, 0)" }.count == 4)
    #expect(paths.filter { list.string($0.fill) == "rgb(0, 0, 200)" }.count == 4)
    // The top left corner square of the top side, from the corner along the diagonal.
    #expect(list.string(paths[0].source) == "0 0 4 0 4 2 2 2")
  }

  @Test func oneSidedDashedBordersSendOnlyThatSide() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:26px;background:rgb(240,240,240);\
      border-bottom:2px dashed rgb(0,0,160)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The background, then the bottom side's corner squares and dashes alone, its full width
    // long (H220).
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    #expect(boxes.count > 3)
    let dashes = boxes.dropFirst()
    #expect(
      dashes.allSatisfy { $0.y == 26 && $0.h == 2 && list.string($0.fill) == "rgb(0, 0, 160)" })
    #expect(dashes.first.map { [$0.x, $0.w] } == [0, 4])
    #expect(dashes.map { $0.x + $0.w }.max() == 60)
  }

  @Test func opacityFiltersFoldIntoOpacity() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(200,0,0);filter:opacity(0.4)"></div>
      <div style="width:60px;height:30px;background:rgb(0,0,200);opacity:0.5;filter:opacity(50%)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A filter of one opacity() function multiplies the element's opacity, as WebKit
    // composites it (H219).
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    #expect(boxes.map(\.opacity) == [0.4, 0.25])
  }

  @Test func roundedBordersOfUnevenSidesAreSentAsRings() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(240,240,240);\
      border-left:4px solid rgb(200,0,0);border-radius:6px 6px 6px 3px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The border and the background travel as one ring over the box, its corners' radii and
    // its sides' widths with it (H217).
    let rings = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindRing.rawValue) }
    #expect(rings.count == 1)
    #expect(!list.items.contains { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) })
    let ring = try #require(rings.first)
    #expect(list.string(ring.fill) == "rgb(200, 0, 0)")
    #expect(list.string(ring.border) == "rgb(240, 240, 240)")
    #expect([ring.x, ring.y, ring.w, ring.h] == [0, 0, 64, 30])
    #expect([ring.radii.0, ring.radii.1, ring.radii.2, ring.radii.3] == [6, 6, 6, 3])
    #expect([ring.shadow.0, ring.shadow.1, ring.shadow.2, ring.shadow.3] == [0, 0, 0, 4])
  }

  @Test func roundedInsetShadowsSendThePaddingBoxRadii() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:60px;height:30px;background:rgb(255,255,255);\
      border:2px solid rgb(0,0,0);border-radius:10px 6px 1px 0;\
      box-shadow:inset 0 2px 6px rgba(0,0,0,0.5)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A blurred inset shadow in a rounded box carries the padding box's radii, each the
    // border's less the border width, at least 0 (H216).
    let shadows = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) }
    #expect(shadows.count == 1)
    #expect(shadows.first?.inner == 1)
    #expect(
      shadows.first.map {
        [$0.x, $0.y, $0.w, $0.h, $0.radii.0, $0.radii.1, $0.radii.2, $0.radii.3]
      }
        == [12, 12, 60, 30, 8, 4, 0, 0])
  }

  @Test func roundedDashedBordersAreSentAsDashedBorderItems() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:26px;border:2px dashed rgb(0,0,160);border-radius:8px"></div>
      <div style="width:60px;height:26px;border:2px dotted rgb(0,0,160);border-radius:8px;\
      background:rgb(240,240,200)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The rounded background, then the border over the border box (H208).
    let borders = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue)
    }
    // A dotted one too, marked dotted (H209).
    #expect(borders.map(\.dotted) == [0, 1])
    // The second's background travels with it, painted in its layer; the first has none.
    #expect(borders.map { list.string($0.border) } == [nil, "rgb(240, 240, 200)"])
    #expect(!list.items.contains { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) })
    #expect(
      borders.first.map { [$0.x, $0.y, $0.w, $0.h, $0.radius, $0.borderWidth] } == [
        0, 0, 64, 30, 8, 2,
      ])
    #expect(borders.first.flatMap { list.string($0.fill) } == "rgb(0, 0, 160)")
  }

  @Test func polygonClippedBoxesAreSentAsPaths() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(200,60,0);\
      clip-path:polygon(0 0,100% 50%,0 100%)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The triangle's vertices in canvas pixels, in place of the box (H207).
    let paths = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindPath.rawValue) }
    #expect(paths.count == 1)
    #expect(paths.first.flatMap { list.string($0.source) } == "0 0 60 15 0 30")
    #expect(!list.items.contains { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) })
  }

  @Test func ellipticalCornersSendTheirVerticalRadius() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:70px;height:30px;background:rgb(0,120,200);border-radius:30px / 12px"></div>
      <div style="width:70px;height:30px;background:rgb(0,120,200);border-radius:12px"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    // Elliptical corners send their vertical radius; circular ones send none (H206).
    #expect(boxes.map(\.radius) == [30, 12])
    #expect(boxes.map(\.radiusY) == [12, 0])
  }

  @Test func placedGradientsAreSentOverTheirTiles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:70px;height:34px;background:radial-gradient(circle,rgb(255,255,0),\
      rgb(0,140,0)) center/30px 20px no-repeat rgb(230,230,255)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // One gradient over the centered tile, above the background color (H205).
    #expect(gradients.count == 1)
    #expect(gradients.first.map { [$0.x, $0.y, $0.w, $0.h] } == [20, 7, 30, 20])
  }

  @Test func gradientsAreLaidOutOverTheirBoxesSnappedToDevicePixels() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:5.3px 0 0 10.2px;width:97.3px;height:21.7px;\
      background:linear-gradient(170deg,rgb(0,120,0),rgb(220,200,0))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradient = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) })
    // Each edge rounded to the nearest device pixel, the line laid out over the snapped box
    // (H197).
    let ratio = try await host.webView.evaluateJavaScript("devicePixelRatio") as? Double
    let scale = Float(try #require(ratio))
    for edge in [gradient.x, gradient.y, gradient.x + gradient.w, gradient.y + gradient.h] {
      #expect((edge * scale).rounded() == edge * scale)
    }
    #expect(abs(gradient.w - 97.3) <= 0.5 / scale && gradient.w != 97.3)
  }

  @Test func gradientTextIsSentAsALayerOfBlackTextAndASourceInGradient() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="font:700 24px system-ui;color:rgba(0,0,0,0);background-clip:text;\
      -webkit-background-clip:text;background-image:linear-gradient(90deg,rgb(200,0,0),rgb(0,0,200))">Gradient</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A group of the text in black and the gradient composited into it source in, then the
    // transparent text itself (H196).
    let kinds = list.items.map(\.kind)
    let group = try #require(kinds.firstIndex(of: UInt8(LDTXWebWidgetItemKindGroup.rawValue)))
    #expect(list.items[group].glyphCount == 2)
    let text = list.items[group + 1]
    let gradient = list.items[group + 2]
    #expect(text.kind == UInt8(LDTXWebWidgetItemKindText.rawValue))
    #expect(list.string(text.fill) == "rgb(0, 0, 0)")
    #expect(list.string(text.source) == "Gradient")
    #expect(gradient.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue))
    #expect(gradient.blend == 3)
    #expect(gradient.w == 400)
  }

  @Test func emphasisMarksAreSentAsHalfSizeText() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="font:400 20px 'Hiragino Sans';text-emphasis:dot rgb(200,0,0)">強、調</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    let marks = text.filter { $0.emphasis != 0 }
    // One mark over each ideograph, none over the comma, at half the text's size above it, each
    // carrying the cluster it marks, over whose glyph LDTX centers it (H195).
    #expect(marks.map { list.string($0.source) } == ["\u{2022}強", "\u{2022}調"])
    #expect(marks.map(\.glyphCount) == [1, 1])
    #expect(marks.allSatisfy { $0.fontSize == 10 })
    let body = try #require(text.first { $0.emphasis == 0 })
    #expect(marks.allSatisfy { $0.y + $0.h <= body.y + 1 })
  }

  @Test func uprightClustersOfVerticalTextAreMarked() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="height:120px;font:400 14px 'Hiragino Sans';writing-mode:vertical-rl">縦書き、AB</div>
      <div style="font:400 14px 'Hiragino Sans'">横</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    let upright = text.filter { $0.upright != 0 }
    // Kana and ideographs, one cluster each; punctuation, Latin and horizontal text aren't.
    #expect(upright.map { list.string($0.source) } == ["縦", "書", "き"])
    #expect(upright.map(\.y) == [0, 14, 28])
    // The column's right side on a device pixel, the left of where it lies, as WebKit draws it
    // (H188).
    #expect(upright.allSatisfy { (($0.x + $0.w) * 2).rounded(.down) == ($0.x + $0.w) * 2 })
    #expect(text.contains { list.string($0.source) == "横" && $0.upright == 0 })
  }

  @Test func filledSVGCirclesAreSentAsRoundBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <svg width="40" height="40" style="display:block"><circle cx="12.5" cy="14" r="7" fill="rgb(200,40,40)"/>
      <circle cx="30" cy="26" r="9" fill="rgb(0,0,200)" stroke="black"/></svg>
      <svg width="40" height="40" viewBox="0 0 20 20" style="display:block">
      <circle cx="10" cy="10" r="5" fill="rgb(0,0,200)"/></svg>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
        && list.string($0.fill) != "rgba(0, 0, 0, 0)"
    }
    // The filled circle as a box around it rounded to a circle; the stroked one with its stroke
    // as a border, grown by half its width (H191); the one under a view box isn't sent.
    try #require(boxes.count == 2)
    #expect([boxes[1].m.4, boxes[1].m.5, boxes[1].w, boxes[1].h] == [20.5, 16.5, 19, 19])
    #expect([boxes[1].radius, boxes[1].borderWidth] == [9.5, 1])
    #expect(list.string(boxes[1].border) == "rgb(0, 0, 0)")
    // Placed by a translation, which the renderer doesn't snap (H186).
    #expect([boxes[0].m.4, boxes[0].m.5] == [5.5, 7])
    #expect(
      [boxes[0].x, boxes[0].y, boxes[0].w, boxes[0].h, boxes[0].radius] == [0, 0, 14, 14, 7])
    #expect(list.string(boxes[0].fill) == "rgb(200, 40, 40)")
  }

  @Test func gradientBorderImagesAreSentAsGradientRegions() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:20px;height:10px;border:5px solid rgb(0,0,0);
      border-image:linear-gradient(rgb(255,0,0),rgb(0,0,255)) 2"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The box without its border, then eight regions of the gradient, each with its slice's
    // line stretched over it (H194): the top left corner stretches the image's top 2 pixels
    // of 20 over 5.
    let boxes = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) }
    #expect(boxes.allSatisfy { $0.borderWidth == 0 })
    let regions = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    try #require(regions.count == 8)
    let corner = regions[0]
    #expect([corner.x, corner.y, corner.w, corner.h] == [0, 0, 5, 5])
    #expect(abs(corner.gradient.1) < 1e-4 && abs(corner.gradient.3 - 50) < 1e-4)
    #expect(list.string(corner.source) == "rgb(255, 0, 0) 0;rgb(0, 0, 255) 1")
  }

  @Test func filledSVGEllipsesAreSentAsScaledCircles() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <svg width="80" height="40" style="display:block">
      <ellipse cx="15" cy="20" rx="12" ry="6" fill="rgb(200,0,80)"/></svg>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
        && list.string($0.fill) != "rgba(0, 0, 0, 0)"
    }
    // A circle of the horizontal radius, halved down its height by its map (H193).
    try #require(boxes.count == 1)
    let e = boxes[0]
    #expect([e.m.0, e.m.1, e.m.2, e.m.3, e.m.4, e.m.5] == [1, 0, 0, 0.5, 3, 14])
    #expect([e.x, e.y, e.w, e.h, e.radius] == [0, 0, 24, 24, 12])
  }

  @Test func filledSVGRectanglesAreSentAsBoxes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <svg width="100" height="40" style="display:block">
      <rect x="2" y="3" width="20" height="14" fill="rgb(0,140,60)"/>
      <rect x="26" y="4" width="17" height="22" rx="5" fill="rgb(200,90,0)"/>
      <rect x="48" y="10" width="18" height="18" ry="18" fill="rgb(90,0,160)"/>
      <rect x="70" y="2" width="20" height="20" rx="4" ry="6" fill="rgb(0,0,0)"/></svg>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let boxes = list.items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
        && list.string($0.fill) != "rgba(0, 0, 0, 0)"
    }
    // A radius stands for both when the other is auto and is clamped to half a side; elliptical
    // corners aren't sent.
    try #require(boxes.count == 3)
    #expect(
      boxes.map { [$0.m.4, $0.m.5, $0.w, $0.h] } == [
        [2, 3, 20, 14], [26, 4, 17, 22], [48, 10, 18, 18],
      ])
    #expect(boxes.map(\.radius) == [0, 5, 9])
  }

  @Test func boxesUnderAGradientMaskAreSentWithTheMaskDestinationIn() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:30px;background:rgb(0,0,255);
      mask-image:linear-gradient(to right,black,rgba(0,0,0,0.25) 40%,transparent)"></div>
      <div style="width:60px;height:30px;background:rgb(0,0,255);opacity:0.5;
      mask-image:linear-gradient(to right,black,rgba(0,0,0,0.25) 40%,transparent)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // A group of the box and the mask's own gradient composited into it destination in (H199).
    let group = try #require(
      list.items.firstIndex { $0.kind == UInt8(LDTXWebWidgetItemKindGroup.rawValue) })
    #expect(list.items[group].glyphCount == 2)
    let box = list.items[group + 1]
    let mask = list.items[group + 2]
    #expect(box.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue))
    #expect(list.string(box.fill) == "rgb(0, 0, 255)")
    #expect(mask.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) && mask.blend == 4)
    #expect([mask.x, mask.y, mask.w, mask.h] == [0, 0, 60, 30])
    #expect(
      list.string(mask.source) == "rgb(0, 0, 0) 0;rgba(0, 0, 0, 0.25) 0.4;rgba(0, 0, 0, 0) 1")
    // Under opacity, the box's color at each of the mask's alphas, as one gradient (H183).
    let folded = try #require(
      list.items.first {
        $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) && $0.blend == 0
      })
    #expect(
      list.string(folded.source)
        == "rgb(0, 0, 255) 0;rgba(0, 0, 255, 0.25) 0.4;rgba(0, 0, 255, 0) 1")
  }

  @Test func radialGradientsAreSentWithTheirCenterAndRadii() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 300))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;background:radial-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;background:radial-gradient(circle at 20px 5px,rgb(255,0,0),rgb(0,0,255) 10px)"></div>
      <div style="width:60px;height:20px;background:radial-gradient(closest-side at 25% calc(100% - 4px),rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;background:radial-gradient(30px 10px,rgb(255,0,0),rgb(0,0,255) 45px)"></div>
      <div style="width:60px;height:20px;border:2px solid rgb(0,0,0);background:radial-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    try #require(gradients.count == 5)
    #expect(gradients.allSatisfy { $0.radial == 1 })
    let lines = gradients.map { [$0.gradient.0, $0.gradient.1, $0.gradient.2, $0.gradient.3] }
    // Farthest-corner by default: an ellipse with the farthest sides' ratio through the corner.
    #expect(lines[0] == [30, 10, Float(30 * 2.0.squareRoot()), Float(10 * 2.0.squareRoot())])
    // A circle's farthest corner, its stop in pixels along the radius.
    let radius = Float(hypot(40.0, 15.0))
    #expect(lines[1] == [20, 25, radius, radius])
    let location = list.string(gradients[1].source)?.split(separator: " ").last.flatMap {
      Double($0)
    }
    #expect(abs((location ?? 0) - 10 / hypot(40.0, 15.0)) < 1e-9)
    // The closest sides from a center in percent and calc().
    #expect(lines[2] == [15, 56, 15, 4])
    // Explicit radii, lengthened to a stop beyond the horizontal one.
    #expect(lines[3] == [30, 70, 45, 15])
    #expect(list.string(gradients[3].source) == "rgb(255, 0, 0) 0;rgb(0, 0, 255) 1")
    // The padding box under a border, without the linear gradients' tiling.
    #expect(lines[4] == [32, 92, Float(30 * 2.0.squareRoot()), Float(10 * 2.0.squareRoot())])
    #expect(gradients.map(\.tiled) == [0, 0, 0, 0, 0])
  }

  @Test func conicGradientsAreSentWithTheirCenterAndAngle() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;background:conic-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;background:conic-gradient(from 0.25turn at 25% 5px,rgb(255,0,0),rgb(0,255,0) 90deg,rgb(0,0,255) 75%)"></div>
      <div style="width:60px;height:20px;background:conic-gradient(rgba(255,0,0,0.5),rgb(0,0,255))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // Translucent stops are sent too, for the renderer to interpolate premultiplied (H130).
    try #require(gradients.count == 3)
    #expect(list.string(gradients[2].source) == "rgba(255, 0, 0, 0.5) 0;rgb(0, 0, 255) 1")
    #expect(gradients.allSatisfy { $0.conic == 1 && $0.radial == 0 })
    #expect(
      [gradients[0].gradient.0, gradients[0].gradient.1, gradients[0].gradient.2] == [30, 10, 0])
    #expect(list.string(gradients[0].source) == "rgb(255, 0, 0) 0;rgb(0, 0, 255) 1")
    // A starting angle in radians, and stops in degrees and percent as fractions of a turn.
    #expect([gradients[1].gradient.0, gradients[1].gradient.1] == [15, 25])
    #expect(abs(gradients[1].gradient.2 - .pi / 2) < 1e-6)
    #expect(
      list.string(gradients[1].source)
        == "rgb(255, 0, 0) 0;rgb(0, 255, 0) 0.25;rgb(0, 0, 255) 0.75")
  }

  @Test func repeatingGradientsAreSentWithTheirStopsRepeated() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;background:repeating-linear-gradient(rgb(255,0,0) 25%,rgb(0,0,255) 50%)"></div>
      <div style="width:60px;height:20px;background:repeating-linear-gradient(90deg,rgb(255,0,0),rgb(0,0,255) 10px)"></div>
      <div style="width:60px;height:20px;background:repeating-linear-gradient(rgb(255,0,0) 5px,rgb(0,0,255) 5px)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // A period of no length, a solid color in WebKit, isn't sent.
    try #require(gradients.count == 2)
    let line = { (g: LDTXWebWidgetItem) in [g.gradient.0, g.gradient.1, g.gradient.2, g.gradient.3]
    }
    // The stops repeat back past 0 and on past 1, a copy of the last stop where the first begins
    // and of the first where the last ends, as WebKit's StyleGradient repeats them.
    #expect(zip(line(gradients[0]), [30, 0, 30, 20]).allSatisfy { abs($0 - $1) < 1e-6 })
    let (red, blue) = ("rgb(255, 0, 0)", "rgb(0, 0, 255)")
    let repeated = [
      "\(red) -0.25", "\(blue) 0", "\(red) 0", "\(blue) 0.25", "\(red) 0.25", "\(blue) 0.5",
      "\(red) 0.5", "\(blue) 0.75", "\(red) 0.75", "\(blue) 1", "\(red) 1", "\(blue) 1.25",
    ]
    #expect(list.string(gradients[0].source) == repeated.joined(separator: ";"))
    #expect(line(gradients[1]) == [0, 30, 60, 30])
    let stops = try #require(list.string(gradients[1].source)).split(separator: ";")
    #expect(stops.count == 14)
    #expect(stops.first == "\(red) 0")
    #expect(stops.last?.hasPrefix(blue) == true)
  }

  @Test func repeatingRadialGradientsRepeatToTheFarthestCorner() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;background:repeating-radial-gradient(circle 10px at 0px 0px,rgb(255,0,0) 4px,rgb(0,0,255) 10px)"></div>
      <div style="width:60px;height:20px;background:repeating-radial-gradient(circle 10px at 0px 0px,rgba(255,0,0,0.5) 4px,rgb(0,0,255) 10px)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // A translucent stop cut at the center isn't sent.
    try #require(gradients.count == 1)
    let item = gradients[0]
    #expect(item.radial == 1)
    // The stops reach past the farthest corner, 63.2 pixels away, and the radii grow to them.
    #expect(item.gradient.2 > 63.2)
    #expect(item.gradient.2 == item.gradient.3)
    // The copy of the last stop before the first, cut at the center, takes the color a third of
    // the way from red to blue.
    let stops = try #require(list.string(item.source)).split(separator: ";")
    #expect(stops.first?.hasPrefix("color(srgb 0.666") == true)
    #expect(stops.first?.hasSuffix(" 0") == true)
    // Then the copy of the last stop and the first stop at 4 pixels, of 64 once lengthened.
    #expect(stops[1].hasPrefix("rgb(0, 0, 255) 0.0625"))
    #expect(stops[2].hasPrefix("rgb(255, 0, 0) 0.0625"))
    #expect(abs(item.gradient.2 - 64) < 1e-4)
  }

  @Test func conicStopsOutsideATurnAreCutToItsEnds() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;background:conic-gradient(rgb(255,0,0) -90deg,rgb(0,0,255) 270deg,rgb(0,255,0) 450deg)"></div>
      <div style="width:60px;height:20px;background:repeating-conic-gradient(rgb(255,0,0) 25%,rgb(0,0,255) 50%)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    try #require(gradients.count == 2)
    #expect(gradients.allSatisfy { $0.conic == 1 })
    // Stops before 0 and after 1 move to the ends in the colors there, a quarter of the way from
    // red to blue and halfway from blue to green.
    #expect(
      list.string(gradients[0].source)
        == "color(srgb 0.75 0 0.25) 0;rgb(0, 0, 255) 0.75;color(srgb 0 0.5 0.5) 1")
    // A repeating one's stops repeat over the turn. The copy of the first before 0 is cut to the
    // color at 0, blue, and the copy of the last after 1 to the color at 1, red.
    let (red, blue) = ("rgb(255, 0, 0)", "rgb(0, 0, 255)")
    let repeated = [
      "color(srgb 0 0 1) 0", "\(blue) 0", "\(red) 0", "\(blue) 0.25", "\(red) 0.25",
      "\(blue) 0.5", "\(red) 0.5", "\(blue) 0.75", "\(red) 0.75", "\(blue) 1", "\(red) 1",
      "color(srgb 1 0 0) 1",
    ]
    #expect(list.string(gradients[1].source) == repeated.joined(separator: ";"))
  }

  @Test func roundedGradientsAreSentWithTheirCorners() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="width:60px;height:20px;border-radius:8px 2px 0 4.5px;background:linear-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;border-radius:8px / 4px;background:linear-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;border-radius:15px;background:linear-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      <div style="width:60px;height:20px;border-radius:4px;border:1px solid rgb(0,0,0);background:linear-gradient(rgb(255,0,0),rgb(0,0,255))"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let gradients = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue) }
    // Elliptical corners, corners CSS would scale down, and corners with a border aren't sent.
    try #require(gradients.count == 1)
    let radii = gradients[0].radii
    #expect([radii.0, radii.1, radii.2, radii.3] == [8, 2, 0, 4.5])
  }

  @Test func blurredShadowsAreSentAsShadowItems() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:60px;height:30px;background:rgb(0,0,255);
      box-shadow:4px 4px 6px rgba(0,0,0,0.5),-2px 1px 3px 2px rgb(0,160,0)"></div>
      <div style="margin:10px;width:60px;height:30px;background:rgb(255,0,0);border-radius:4px;
      box-shadow:4px 4px 6px rgba(0,0,0,0.5)"></div>
      <div style="margin:10px;width:60px;height:30px;background:rgb(255,0,0);border-radius:8px / 4px;
      box-shadow:4px 4px 6px rgba(0,0,0,0.5)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let shadows = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) }
    // The square box's two, the last listed first, at its border box; the rounded box's one
    // with its corner radii (H118); the elliptical box's with its vertical radius too (H212).
    try #require(shadows.count == 4)
    #expect(
      shadows[..<2].allSatisfy {
        [$0.x, $0.y, $0.w, $0.h] == [10, 10, 60, 30] && list.string($0.border) == "rgb(0, 0, 255)"
          && [$0.radii.0, $0.radii.1, $0.radii.2, $0.radii.3] == [0, 0, 0, 0]
      })
    let rounded = shadows[2]
    #expect([rounded.x, rounded.y, rounded.w, rounded.h] == [10, 50, 60, 30])
    #expect([rounded.radii.0, rounded.radii.1, rounded.radii.2, rounded.radii.3] == [4, 4, 4, 4])
    #expect(rounded.radiusY == 0)
    #expect(shadows[3].radii.0 == 8 && shadows[3].radiusY == 4)
    #expect(list.string(shadows[0].fill) == "rgb(0, 160, 0)")
    let values0 = shadows[0].shadow
    #expect([values0.0, values0.1, values0.2, values0.3] == [3, -2, 1, 2])
    #expect(list.string(shadows[1].fill) == "rgba(0, 0, 0, 0.5)")
    let values1 = shadows[1].shadow
    #expect([values1.0, values1.1, values1.2, values1.3] == [6, 4, 4, 0])
  }

  @Test func blurredShadowsMixWithHardOnesInTheirOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="margin:10px;width:60px;height:30px;background:rgb(255,255,255);
      box-shadow:3px 3px 0 rgb(0,160,0),5px 5px 6px rgba(0,0,0,0.5),-2px 0 0 rgb(200,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    // The last listed first: the red box, the blurred shadow, then the green box (H119).
    let red = try #require(list.items.firstIndex { list.string($0.fill) == "rgb(200, 0, 0)" })
    let blurred = try #require(
      list.items.firstIndex { $0.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) })
    let green = try #require(list.items.firstIndex { list.string($0.fill) == "rgb(0, 160, 0)" })
    #expect(red < blurred && blurred < green)
    #expect(list.items[red].kind == 0 && list.items[green].kind == 0)
  }

  @Test func spanTextStartsWhereItsBoxDoes() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0"><p style="margin:0;font:400 18px system-ui">Plain <span>marked</span> text</p></body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let marked = try #require(
      list.items.first {
        $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) && list.string($0.source) == "marked"
      })
    // WebKit snaps the first cluster's rect down to 43; the span's text starts at its box,
    // "Plain " later (H115).
    #expect(marked.x > 43 && marked.x < 43.1)
  }

  @Test func roundedClipsCarryTheirPaddingBoxRadii() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0">
      <div style="position:relative;margin:8px;overflow:hidden;width:60px;height:40px;
      border:2px solid rgb(0,0,0);border-radius:12px 0 6px 1px">
      <div style="margin:-4px 0 0 -6px;width:80px;height:60px;background:rgb(0,0,255)"></div>
      <div style="position:absolute;left:20px;top:10px;width:10px;height:10px;background:rgb(0,160,0)"></div>
      <div style="position:absolute;left:1px;top:1px;width:10px;height:10px;background:rgb(255,0,0)"></div>
      </div></body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let blue = try #require(boxes(list, fill: "rgb(0, 0, 255)").first)
    // The padding box's radii: each border radius less the 2px borders beside it, none below 0.
    #expect(
      blue.hasClip == 1
        && [blue.clip.0, blue.clip.1, blue.clip.2, blue.clip.3] == [10, 10, 60, 40])
    #expect(
      [blue.clipRadii.0, blue.clipRadii.1, blue.clipRadii.2, blue.clipRadii.3] == [10, 0, 4, 0])
    // A box inside the clip and clear of its corners carries none; one in a corner does.
    #expect(boxes(list, fill: "rgb(0, 160, 0)").first?.hasClip == 0)
    #expect(boxes(list, fill: "rgb(255, 0, 0)").first?.hasClip == 1)
  }

  @Test func translucentLayersOfSeveralItemsAreSentAsGroups() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="opacity:0.5;background:rgb(0,0,255)">Group
      <div style="opacity:0.5;width:10px;height:10px;background:rgb(255,0,0)"></div>
      <div style="opacity:0.4;background:rgb(0,160,0)">Inner</div></div>
      <div style="opacity:0.5;width:10px;height:10px;background:rgb(6,0,0)"></div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let group = UInt8(LDTXWebWidgetItemKindGroup.rawValue)
    let kinds = list.items.map(\.kind)
    // The outer layer holds its background, its text, a single translucent box and an inner
    // group of two; each opacity is relative to the group holding it. The lone box is no group.
    #expect(kinds == [group, 0, 2, 0, group, 0, 2, 0])
    #expect(list.items[0].glyphCount == 6 && list.items[4].glyphCount == 2)
    #expect(list.items.map(\.opacity) == [0.5, 1, 1, 0.5, 0.4, 1, 1, 0.5])
  }

  @Test func overflowingLinesAreCutWithAnEllipsis() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui">
      <div style="width:110px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">Ellipsis cuts this long line</div>
      <div style="width:110px;white-space:nowrap;overflow:hidden">Ellipsis cuts this long line</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
      .compactMap { list.string($0.source) }
    // WebKit shows "Ellipsis cuts…", the ellipsis drawn on its own; without text-overflow the
    // line is sent whole.
    #expect(text == ["Ellipsis cuts", "\u{2026}", "Ellipsis cuts this long line"])
  }

  @Test func spacedLinesAreCutWithAnEllipsis() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="width:130px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;letter-spacing:1.5px">Spaced out words here</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The spacing counts toward each prefix, so the line is cut and not sent whole.
    try #require(text.count == 2)
    #expect(list.string(text[1].source) == "\u{2026}")
    #expect(text[1].x <= 8 + 130)
  }

  @Test func anEllipsisAtASpaceMovesByItsWordSpacing() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="width:130px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;letter-spacing:1.5px;word-spacing:4px">Spaced out words here</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    try #require(text.count == 2)
    // The space after "out" doesn't fit, but WebKit still moves the ellipsis by its 4px.
    #expect(list.string(text[0].source) == "Spaced out")
    #expect(abs(text[1].x - (text[0].x + text[0].w + 4)) < 0.001)
  }

  @Test func lineClampsEndTheirLastLineWithAnEllipsis() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 200))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 16px system-ui;color:rgb(0,0,0)">
      <div style="width:150px;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden">Clamped text runs on over several lines until it is cut</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // One ellipsis, after the second line and within the block.
    let ellipses = text.filter { list.string($0.source) == "\u{2026}" }
    try #require(ellipses.count == 1)
    let lines = text.filter { list.string($0.source) != "\u{2026}" }.sorted { $0.y < $1.y }
    try #require(lines.count >= 2)
    #expect(abs(ellipses[0].y - lines[1].y) < 1 && ellipses[0].x + ellipses[0].w <= 150.01)
  }

  @Test func ellipsesCutAcrossInlineChildren() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 100))
    host.loadHTMLString(
      """
      <body style="margin:0;font:400 18px system-ui;color:rgb(0,0,0)">
      <div style="width:130px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">Plain words <b style="color:rgb(0,0,200)">then bold</b> and more</div>
      </body>
      """, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    // The bold text is cut, the ellipsis follows it in the block's regular black font, and the
    // text after the bold element, which WebKit hides, is not sent.
    #expect(text.map { list.string($0.source) } == ["Plain words", "th", "\u{2026}"])
    let ellipsis = try #require(text.last)
    #expect(ellipsis.fontWeight == 400 && list.string(ellipsis.fill) == "rgb(0, 0, 0)")
  }

  @Test func emojiSequencesAreSingleGlyphs() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 100))
    host.loadHTMLString(emojiPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let list = try await host.renderFrame(at: 0)
    let text = try #require(
      list.items.first { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) })
    let glyphs = list.glyphs[Int(text.glyphStart)..<Int(text.glyphStart + text.glyphCount)]
    #expect(glyphs.map(\.length) == [1, 4, 2, 4, 8, 1])
    // A typeset line leaves glyph positions to LDTX; a measured one has them in order.
    #expect(text.typeset != 0 || zip(glyphs, glyphs.dropFirst()).allSatisfy { $0.x < $1.x })
  }

  /// Capitalize continues a word from text before the node in ways WebKit picks
  /// (docs/web-widget-display-list.md, H31); its own innerText says what it drew.
  @Test func capitalizedTextMatchesWebKit() async throws {
    let cases = [
      "<div>waffle</div><div class=c>hello world</div>",
      "<div>waffle</div>\n<div class=c>hello world</div>",
      "<span>waffle</span><span class=c>hello world</span>",
      "<span>waffle</span> <span class=c>hello world</span>",
      "<div style=display:none>waffle</div><div class=c>hello world</div>",
      "<div>x</div><div><img><span class=c>hello world</span></div>",
      "<div>waffle</div><div style=position:absolute class=c>hello world</div>",
      "<div>waffle</div><div style=position:absolute><span class=c>hello world</span></div>",
      "<div>waffle</div>\n<div style=position:absolute class=c>hello world</div>",
      "<div>waffle</div><div style=float:left class=c>hello world</div>",
      "<div>waffle</div><div style=display:inline-block class=c>hello world</div>",
      "<div>waffle</div><div style=position:relative class=c>hello world</div>",
      "<div>waffle</div><div style=position:absolute></div>"
        + "<div style=position:absolute class=c>hello world</div>",
      "<div style=display:flex><span>waffle</span><span class=c>hello world</span></div>",
      "<div>waffle</div><div style=position:absolute><div class=c>hello world</div></div>",
      "<div>waffle</div><div style=position:absolute> <span class=c>hello world</span></div>",
    ]
    // Each section is a stacking context, so that its items stay in document order among the
    // others' (H81).
    let page =
      "<!doctype html><meta charset=utf-8><style>.c{text-transform:capitalize}"
      + "section{position:relative;z-index:0}</style><body>"
      + cases.map { "<section>\($0)</section>" }.joined()
    let host = try WebWidgetHost(viewportSize: CGSize(width: 800, height: 600))
    host.loadHTMLString(page, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    let shown = try #require(
      try await host.webView.callAsyncJavaScript(
        "return [...document.querySelectorAll('.c')].map(e => e.innerText)", arguments: [:],
        in: nil, contentWorld: .defaultClient) as? [String])
    let list = try await host.renderFrame(at: 0)
    let captured = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
      .compactMap { list.string($0.source) }.filter { $0.lowercased() == "hello world" }
    #expect(Set(shown) == ["Hello World", "hello World"])
    #expect(captured == shown)
  }

  @Test func animatedFramesArriveAsDeltasAndMatchWholeCaptures() async throws {
    let partial = try WebWidgetHost(viewportSize: CGSize(width: 640, height: 400))
    let whole = try WebWidgetHost(viewportSize: CGSize(width: 640, height: 400))
    whole.capturesWholeFrames = true
    for host in [partial, whole] {
      host.loadHTMLString(animatedPage, baseURL: URL(string: "https://widget.invalid/"))
      try await host.waitUntilReady()
    }
    var moved = 0
    var previous: WebWidgetDisplayList?
    for frame in 0..<20 {
      let time = Double(frame) * 77
      let list = try await partial.renderFrame(at: time)
      expectClose(list, try await whole.renderFrame(at: time))
      if let previous, previous.items.map(\.m.4) != list.items.map(\.m.4) { moved += 1 }
      previous = list
    }
    #expect(moved == 19)
    #expect(partial.deltaCount == 19 && whole.deltaCount == 0)

    // A DOM change is captured whole, and a list the host no longer holds is sent again whole.
    for host in [partial, whole] {
      _ = try await host.webView.evaluateJavaScript(
        "document.getElementById('p').textContent = 'changed'")
    }
    #expect(lines(try await partial.renderFrame(at: 2000)).contains("changed"))
    #expect(partial.deltaCount == 19)
    partial.frameStates = [:]
    expectClose(try await partial.renderFrame(at: 2100), try await whole.renderFrame(at: 2100))
    #expect(partial.deltaCount == 19)
    _ = try await partial.renderFrame(at: 2200)
    #expect(partial.deltaCount == 20)
  }

  @Test func reusedTextLinesMatchAFreshCapture() async throws {
    // Each change applies on top of the ones before it. Moves reuse lines shifted, under no map,
    // a translation by whole layout units, one by less, and a rotation.
    let changes = [
      "", "document.getElementById('a').textContent = 'Line tWo'",
      "document.getElementById('b').style.color = 'red'",
      "document.getElementById('d').style.letterSpacing = '2px'",
      "document.getElementById('c').style.left = '17px'",
      "document.getElementById('c').style.top = '23.37%'",
      "document.getElementById('e').style.fontFamily = 'Times'",
      "document.getElementById('f').style.width = '120px'",
      "document.getElementById('c').style.transform = 'translateX(10.5px)'",
      "document.getElementById('c').style.left = '29px'",
      "document.getElementById('c').style.transform = 'translateX(10.3px)'",
      "document.getElementById('c').style.left = '41.7px'",
      "document.getElementById('c').style.transform = 'rotate(10deg)'",
      "document.getElementById('c').style.left = '13px'",
    ]
    let warm = try WebWidgetHost(viewportSize: CGSize(width: 640, height: 400))
    warm.loadHTMLString(linesPage, baseURL: URL(string: "https://widget.invalid/"))
    try await warm.waitUntilReady()
    for (step, change) in changes.enumerated() {
      _ = try await warm.webView.evaluateJavaScript(change + ";0")
      let list = try await warm.renderFrame(at: Double(step))
      let fresh = try WebWidgetHost(viewportSize: CGSize(width: 640, height: 400))
      fresh.loadHTMLString(linesPage, baseURL: URL(string: "https://widget.invalid/"))
      try await fresh.waitUntilReady()
      _ = try await fresh.webView.evaluateJavaScript(changes[...step].joined(separator: ";") + ";0")
      let expected = try await fresh.renderFrame(at: Double(step))
      #expect(list.items.count == expected.items.count, "step \(step)")
      #expect(
        list.items.withUnsafeBytes { Data($0) } == expected.items.withUnsafeBytes { Data($0) },
        "step \(step)")
      #expect(
        list.glyphs.withUnsafeBytes { Data($0) } == expected.glyphs.withUnsafeBytes { Data($0) },
        "step \(step)")
      #expect(list.strings == expected.strings, "step \(step)")
    }
  }

  @Test func renderingBeforeLoadFails() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 100, height: 100))
    await #expect(throws: WebWidgetError.notReady) { try await host.renderFrame(at: 0) }
    await #expect(throws: WebWidgetError.notReady) { try await host.advance(to: 0) }
  }
}
