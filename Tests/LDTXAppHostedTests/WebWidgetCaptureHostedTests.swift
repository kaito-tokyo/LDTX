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
}
