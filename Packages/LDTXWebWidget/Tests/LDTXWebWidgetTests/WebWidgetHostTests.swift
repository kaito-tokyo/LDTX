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

  @Test func renderingBeforeLoadFails() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 100, height: 100))
    await #expect(throws: WebWidgetError.notReady) { try await host.renderFrame(at: 0) }
  }
}
