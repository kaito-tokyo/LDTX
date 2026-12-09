// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import XCTest

/// Checks which parts of a page capture.js walks: it skips everything under display: none but
/// still lists iframes there, so child frames line up with their iframes, and it keeps visible
/// content under a parent with visibility: hidden. WebWidgetHost scripts run only in the app host.
@MainActor
final class WebWidgetCaptureHostedTests: XCTestCase {
  static let page = """
    <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px -apple-system">
    <div style="display:none"><span>gone</span>
      <iframe srcdoc="<body style='margin:0'>hiddenframe"></iframe></div>
    <iframe style="position:absolute;left:0;top:100px;width:200px;height:50px;border:0"
      srcdoc="<body style='margin:0;font:20px -apple-system'>visibleframe"></iframe>
    <div style="visibility:hidden">veiled <span style="visibility:visible">shown</span></div>
    <div style="transform:translateX(10px)">moved</div>
    """

  func testCaptureSkipsHiddenSubtreesAndKeepsFramesInOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 240))
    host.loadHTMLString(Self.page, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let lines = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
      .compactMap { list.string($0.source) }
    XCTAssertEqual(Set(lines), ["visibleframe", "shown", "moved"])
    let moved = try XCTUnwrap(
      list.items.first {
        $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) && list.string($0.source) == "moved"
      })
    XCTAssertEqual(moved.m.4, 10)
  }

  static let animatedFramePage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0">
    <style>@keyframes p { to { translate: 100px 0 } }</style>
    <iframe style="position:absolute;left:20px;top:30px;width:300px;height:80px;border:0;
      animation:p 1s linear forwards" srcdoc="<style>@keyframes c { to { translate: 50px 0 } }</style>
      <body style='margin:0;font:20px -apple-system'>
      <div style='animation:c 1s linear forwards'>child</div>"></iframe>
    """

  /// Frames where only transforms animate are sent as deltas; an iframe that moves takes its
  /// child frame's items with it, and the child's own animation adds to that.
  func testAnimatedFramesMoveIframeContent() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 480, height: 200))
    host.loadHTMLString(Self.animatedFramePage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    func child(at time: Double) async throws -> LDTXWebWidgetItem {
      let list = try await host.renderFrame(at: time)
      return try XCTUnwrap(
        list.items.first {
          $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) && list.string($0.source) == "child"
        })
    }
    let start = try await child(at: 0)
    let left = start.m.4 + start.m.0 * start.x
    XCTAssertEqual(start.clip.0, 20, accuracy: 1e-3)
    for time in stride(from: 50.0, through: 1000, by: 50) {
      let item = try await child(at: time)
      XCTAssertEqual(item.m.4 + item.m.0 * item.x - left, 0.15 * Float(time), accuracy: 1e-2)
      XCTAssertEqual(item.clip.0, 20 + 0.1 * Float(time), accuracy: 1e-2)
    }
  }

  static let clippedPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0">
    <style>@keyframes m { to { translate: 100px 0 } }</style>
    <div style="position:absolute;left:10px;top:20px;width:100px;height:50px;overflow:hidden;
      border:2px solid #000;border-radius:10px 20px / 5px 8px;animation:m 1s linear forwards">
      <div style="width:300px;height:300px;background:#00f"></div></div>
    """

  /// An overflow clip is sent with its padding box's elliptical radii, its border with the
  /// element's own, and the clip follows the element's animated transform frame by frame.
  func testCaptureSendsRoundedClipsThatFollowTheirElement() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 120))
    host.loadHTMLString(Self.clippedPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    func floats<T>(_ tuple: T) -> [Float] {
      Mirror(reflecting: tuple).children.map { $0.value as! Float }
    }
    let list = try await host.renderFrame(at: 0)
    let border = try XCTUnwrap(list.items.first { $0.border == 0xFF00_0000 })
    XCTAssertEqual(floats(border.radii), [10, 5, 20, 8, 10, 5, 20, 8])
    XCTAssertEqual(border.hasClip, 0)
    for time in stride(from: 0.0, through: 1000, by: 250) {
      let list = try await host.renderFrame(at: time)
      let inside = try XCTUnwrap(list.items.first { $0.fill == 0xFFFF_0000 })
      XCTAssertEqual(inside.hasClip, 1)
      XCTAssertEqual(inside.clip.0, 12 + 0.1 * Float(time), accuracy: 1e-2)
      XCTAssertEqual([inside.clip.1, inside.clip.2, inside.clip.3], [22, 100, 50])
      XCTAssertEqual(floats(inside.clipRadii), [8, 3, 18, 6, 8, 3, 18, 6])
    }
  }

  static let paintedPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0">
    <style>@keyframes m { to { translate: 100px 0 } }</style>
    <div style="position:absolute;left:20px;top:30px;width:100px;height:40px;
      border:2px dashed rgb(0,0,255);border-radius:10px;
      background:rgb(255,0,0) linear-gradient(to right,rgb(0,255,0),rgb(0,0,255));
      box-shadow:3px 4px 5px 1px rgb(0,0,0),inset 0 0 4px rgb(255,255,255);
      animation:m 1s linear forwards"></div>
    """

  /// A box's paintings are sent in CSS's paint order, the outer shadow under its background
  /// color, then its gradient, its inset shadow and its border, and the gradient is cut by a
  /// rounded clip of its own that follows the element's animated transform.
  func testCaptureSendsPaintingsInPaintOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 120))
    host.loadHTMLString(Self.paintedPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let paint = UInt8(LDTXWebWidgetItemKindPaint.rawValue)
    let kinds = list.items.map { $0.kind == paint ? Int($0.tag) : -Int($0.kind) - 1 }
    XCTAssertEqual(
      kinds,
      [
        Int(LDTXWebWidgetTagShadow.rawValue), -Int(LDTXWebWidgetItemKindBox.rawValue) - 1,
        Int(LDTXWebWidgetTagGradient.rawValue), Int(LDTXWebWidgetTagInsetShadow.rawValue),
        Int(LDTXWebWidgetTagDashedBorder.rawValue),
      ])
    let radii = [Float](repeating: 10, count: 8)
    let inner = [Float](repeating: 8, count: 8)
    let black: UInt32 = 0xFF00_0000
    XCTAssertEqual(
      list.paints,
      [
        WebWidgetPaint(
          .shadow(radii: radii, color: black, background: 0, blur: 5, dx: 3, dy: 4, spread: 1),
          width: 104, height: 44),
        // The gradient spans the padding box, its positioning area, and paints the border box.
        WebWidgetPaint(
          .gradient(
            shape: LDTXWebWidgetGradientLinear, geometry: [2, 22, 102, 22],
            stops: [.init(color: 0xFF00_FF00, offset: 0), .init(color: 0xFFFF_0000, offset: 1)]),
          width: 104, height: 44),
        WebWidgetPaint(
          .insetShadow(radii: inner, color: 0xFFFF_FFFF, blur: 4, dx: 0, dy: 0, spread: 0),
          width: 100, height: 40),
        WebWidgetPaint(
          .dashedBorder(radii: radii, width: 2, color: 0xFFFF_0000, background: 0, dotted: false),
          width: 104, height: 44),
      ])
    for time in stride(from: 0.0, through: 1000, by: 250) {
      let list = try await host.renderFrame(at: time)
      let gradient = try XCTUnwrap(
        list.items.first { $0.tag == UInt8(LDTXWebWidgetTagGradient.rawValue) })
      XCTAssertEqual(gradient.hasClip, 1)
      XCTAssertEqual(gradient.clip.0, 20 + 0.1 * Float(time), accuracy: 1e-2)
      XCTAssertEqual([gradient.clip.1, gradient.clip.2, gradient.clip.3], [30, 104, 44])
      XCTAssertEqual(
        Mirror(reflecting: gradient.clipRadii).children.map { $0.value as! Float }, radii)
    }
  }

  static let decoratedPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px Helvetica">
    <div style="position:absolute;left:10px;top:10px;text-decoration:underline line-through;
      text-shadow:1px 2px 3px rgb(0,0,255),2px 2px 0 rgb(0,255,0);
      -webkit-text-stroke:1px rgb(255,0,0)">gap</div>
    <div style="position:absolute;left:10px;top:60px;font:20px 'Hiragino Sans';
      -webkit-text-emphasis:filled circle rgb(255,0,0)">文字</div>
    """

  /// A line's text shadows are sent under it, the one listed last first, a blurred one as a
  /// text shadow; then its underline, which skips the line's ink, the line, its stroke and its
  /// line-through. Emphasis marks follow their line, one for each cluster.
  func testCaptureSendsTextVariantsInPaintOrder() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 120))
    host.loadHTMLString(Self.decoratedPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let paint = UInt8(LDTXWebWidgetItemKindPaint.rawValue)
    let text = UInt8(LDTXWebWidgetItemKindText.rawValue)
    let kinds = list.items.map { item -> String in
      switch item.kind {
      case paint:
        switch list.paints[Int(item.source)].shape {
        case .text(_, let color, let stroke, let blur):
          stroke > 0 ? "stroke" : blur > 0 ? "shadow" : "fill:\(color)"
        case .inkSkippingLine: "underline"
        case .emphasisMark: "mark"
        default: "paint"
        }
      case text: "text:\(item.fill)"
      default: "box:\(item.fill)"
      }
    }
    XCTAssertEqual(
      kinds,
      [
        "text:\(0xFF00_FF00 as UInt32)", "shadow", "underline", "text:\(0xFF00_0000 as UInt32)",
        "stroke", "box:\(0xFF00_0000 as UInt32)", "text:\(0xFF00_0000 as UInt32)", "mark",
        "mark",
      ])
    let underline = try XCTUnwrap(
      list.paints.lazy.compactMap { paint -> WebWidgetPaint.Text? in
        if case .inkSkippingLine(_, let text) = paint.shape { text } else { nil }
      }.first)
    XCTAssertEqual(underline.text, "gap")
    XCTAssertEqual(underline.font.family, "Helvetica")
    XCTAssertLessThan(underline.y, 0)
  }

  static let loweredPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0">
    <div style="position:absolute;left:10px;top:10px;width:40px;height:20px;background:rgb(255,0,0);
      outline:2px solid rgb(0,0,255);outline-offset:3px"></div>
    <div style="position:absolute;left:60px;top:10px;width:40px;height:20px;background:rgb(255,0,0);
      filter:blur(3px)"></div>
    <div style="position:absolute;left:110px;top:10px;width:40px;height:20px;background:rgb(255,0,0);
      filter:drop-shadow(rgb(0,0,0) 1px 2px 3px)"></div>
    <div style="position:absolute;left:160px;top:10px;width:40px;height:20px;background:rgb(255,0,0);
      clip-path:polygon(0 0, 100% 0, 50% 100%)"></div>
    <div style="position:absolute;left:10px;top:50px;width:40px;height:20px;
      clip-path:ellipse(10px 5px at 20px 10px)"><div style="height:20px;background:rgb(0,255,0)"></div></div>
    """

  /// Outlines become borders around the grown border box, a blur or a drop shadow filter on a
  /// box that holds nothing a blurred fill or a shadow, a polygon clip path on such a box a
  /// polygon, and an ellipse clip path a rounded clip of the element that cuts what it holds.
  func testCaptureLowersOutlinesFiltersAndClipPaths() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 120))
    host.loadHTMLString(Self.loweredPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let outline = try XCTUnwrap(list.items.first { $0.border == 0xFFFF_0000 })
    XCTAssertEqual([outline.x, outline.y, outline.w, outline.h], [5, 5, 50, 30])
    XCTAssertEqual(outline.borderWidth, 2)
    let shapes = list.paints.map(\.shape)
    XCTAssertTrue(shapes.contains(.blurredFill(color: 0xFF00_00FF, deviation: 3)))
    XCTAssertTrue(
      shapes.contains(
        .shadow(
          radii: Array(repeating: 0, count: 8), color: 0xFF00_0000, background: 0, blur: 6, dx: 1,
          dy: 2, spread: 0)))
    XCTAssertTrue(
      shapes.contains(
        .polygon(color: 0xFF00_00FF, points: [SIMD2(0, 0), SIMD2(40, 0), SIMD2(20, 20)])))
    let inside = try XCTUnwrap(list.items.first { $0.fill == 0xFF00_FF00 })
    XCTAssertEqual(inside.hasClip, 1)
    XCTAssertEqual([inside.clip.0, inside.clip.1, inside.clip.2, inside.clip.3], [20, 55, 20, 10])
    XCTAssertEqual(
      Mirror(reflecting: inside.clipRadii).children.map { $0.value as! Float },
      [10, 5, 10, 5, 10, 5, 10, 5])
  }

  static let transformedPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px -apple-system">
    <div style="position:absolute;left:40px;top:60px;width:100px;height:20px;background:#f00;
      rotate:90deg;transform-origin:0 0"></div>
    <div style="position:absolute;left:200px;top:100px;width:120px;transform:rotate(30deg)">
      <div style="margin-left:7px;transform:rotate(15deg)">nested</div></div>
    """

  /// Positions are rebuilt from transformed bounding boxes rather than read with transforms
  /// taken off, and the individual transform properties count as transforms.
  func testCaptureRebuildsLayoutPositionsUnderTransforms() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 400, height: 300))
    host.loadHTMLString(Self.transformedPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let box = try XCTUnwrap(
      list.items.first {
        $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
          && $0.fill == 0xFF00_00FF
      })
    XCTAssertEqual(box.x, 40, accuracy: 1e-3)
    XCTAssertEqual(box.y, 60, accuracy: 1e-3)
    // rotate: 90deg about (40, 60).
    XCTAssertEqual(box.m.0, 0, accuracy: 1e-5)
    XCTAssertEqual(box.m.1, 1, accuracy: 1e-5)
    XCTAssertEqual(box.m.4, 100, accuracy: 1e-3)
    XCTAssertEqual(box.m.5, 20, accuracy: 1e-3)

    let nested = try XCTUnwrap(
      list.items.first {
        $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) && list.string($0.source) == "nested"
      })
    XCTAssertEqual(nested.x, 207, accuracy: 1e-3)
    XCTAssertEqual(atan2(Double(nested.m.1), Double(nested.m.0)) * 180 / .pi, 45, accuracy: 1e-3)
  }
}

extension WebWidgetCaptureHostedTests {
  static let wrappedPage = """
    <!doctype html><meta charset="utf-8"><body style="margin:0;font:20px Helvetica">
    <div style="width:120px">alpha   beta gamma <b>delta</b> epsilon</div>
    <div style="letter-spacing:2px">spaced</div>
    <div style="word-spacing:3px">two words</div>
    <div style="width:60px">東京大阪京都名古屋</div>
    <div style="text-autospace:normal">a漢</div>
    """

  /// Text is read a line at a time and laid out by LDTX, except where WebKit spaces glyphs in
  /// ways CoreText is not told about, such as text-autospace next to CJK. Letter- and
  /// word-spacing are sent with the line.
  /// White space collapses as in CSS, including at the wrap before "epsilon". An element's own
  /// text comes before its children's.
  func testCaptureReadsTextByLine() async throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 240))
    host.loadHTMLString(Self.wrappedPage, baseURL: URL(string: "https://widget.invalid/"))
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(500))

    let list = try await host.renderFrame(at: 0)
    let lines = list.items.filter { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
    XCTAssertEqual(
      lines.compactMap { list.string($0.source) },
      [
        "alpha beta", "gamma", "epsilon", "delta", "spaced", "two words", "東京大", "阪京都", "名古屋",
        "a漢",
      ])
    XCTAssertEqual(lines.map(\.typeset), [1, 1, 1, 1, 1, 1, 1, 1, 1, 0])
    XCTAssertEqual(lines.map(\.letterSpacing), [0, 0, 0, 0, 2, 0, 0, 0, 0, 0])
    XCTAssertEqual(lines.map(\.wordSpacing), [0, 0, 0, 0, 0, 3, 0, 0, 0, 0])
    XCTAssertEqual(Set(lines.prefix(2).map(\.x)), [0])
    XCTAssertLessThan(lines[0].y, lines[1].y)
  }
}
