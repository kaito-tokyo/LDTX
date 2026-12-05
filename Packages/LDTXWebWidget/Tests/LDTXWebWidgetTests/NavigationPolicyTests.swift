// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWebWidget
import Testing

@Suite struct NavigationPolicyTests {
  @Test(arguments: [
    "https://example.com/widget", "HTTP://example.com", "about:blank", "about:srcdoc",
    "data:text/html,hi",
    "blob:https://example.com/0b6c",
  ])
  func allowsWebSchemes(_ string: String) {
    #expect(WebWidgetNavigationPolicy.allows(URL(string: string)))
  }

  @Test(arguments: [
    "file:///etc/passwd", "about:config", "javascript:alert(1)", "ftp://example.com",
    "x-apple-helpbasic://", "mailto:someone@example.com", "relative/path",
  ])
  func refusesOtherSchemes(_ string: String) {
    #expect(!WebWidgetNavigationPolicy.allows(URL(string: string)))
  }

  @Test func refusesMissingURL() {
    #expect(!WebWidgetNavigationPolicy.allows(nil))
  }
}
