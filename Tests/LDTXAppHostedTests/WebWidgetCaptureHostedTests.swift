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
          && list.string($0.fill) == "rgb(255, 0, 0)"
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
    <div style="width:60px">東京大阪京都名古屋</div>
    <div style="text-autospace:normal">a漢</div>
    """

  /// Text is read a line at a time and laid out by LDTX, except where WebKit spaces glyphs in
  /// ways CoreText is not told about, such as letter-spacing, or text-autospace next to CJK.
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
      ["alpha beta", "gamma", "epsilon", "delta", "spaced", "東京大", "阪京都", "名古屋", "a漢"])
    XCTAssertEqual(lines.map(\.typeset), [1, 1, 1, 1, 0, 1, 1, 1, 0])
    XCTAssertEqual(Set(lines.prefix(2).map(\.x)), [0])
    XCTAssertLessThan(lines[0].y, lines[1].y)
  }
}
