// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import XCTest

/// Checks that the LDTXWebWidget package's resource bundle is embedded in `LDTX.app`, so the
/// host finds its bundled clock.js, capture.js and loopback-fetch.js scripts at run time.
@MainActor
final class WebWidgetResourceHostedTests: XCTestCase {
  func testBundledScriptsResolveInTheAppHost() throws {
    let host = try WebWidgetHost(viewportSize: CGSize(width: 320, height: 240))
    XCTAssertEqual(host.webView.frame.size, CGSize(width: 320, height: 240))
  }
}
