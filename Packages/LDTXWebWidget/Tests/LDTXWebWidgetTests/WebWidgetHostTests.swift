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

  @Test func renderingBeforeLoadFails() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 100, height: 100))
    await #expect(throws: WebWidgetError.notReady) { try await host.renderFrame(at: 0) }
    await #expect(throws: WebWidgetError.notReady) { try await host.advance(to: 0) }
  }
}
