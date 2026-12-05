// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWebWidget
import Testing

@Suite struct ColorTests {
  private func expectColor(
    _ css: String, _ red: Float, _ green: Float, _ blue: Float, _ alpha: Float,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    guard let color = WebWidgetColor(css: css) else {
      Issue.record("\(css) did not parse", sourceLocation: sourceLocation)
      return
    }
    let expected = [red * alpha, green * alpha, blue * alpha, alpha]
    let actual = [color.red, color.green, color.blue, color.alpha]
    for (a, e) in zip(actual, expected) {
      #expect(abs(a - e) < 1e-4, "\(css): \(actual) != \(expected)", sourceLocation: sourceLocation)
    }
  }

  @Test func parsesLegacyRGB() {
    expectColor("rgb(255, 128, 0)", 1, 128 / 255, 0, 1)
    expectColor("rgba(0, 0, 255, 0.5)", 0, 0, 1, 0.5)
    expectColor("RGBA(10%, 20%, 30%, 40%)", 0.1, 0.2, 0.3, 0.4)
  }

  @Test func parsesModernSyntax() {
    expectColor("rgb(255 0 0 / 0.25)", 1, 0, 0, 0.25)
    expectColor("rgb(0 255 0)", 0, 1, 0, 1)
  }

  @Test func premultipliesAndClamps() {
    let color = WebWidgetColor(css: "rgba(300, -5, 255, 2)")
    #expect(color == WebWidgetColor(red: 1, green: 0, blue: 1, alpha: 1))
    #expect(WebWidgetColor(css: "rgba(255, 255, 255, 0)") == .transparent)
  }

  @Test func parsesTransparent() {
    #expect(WebWidgetColor(css: "transparent") == .transparent)
  }

  @Test func parsesColorFunction() {
    expectColor("color(srgb 1 0.5 0)", 1, 0.5, 0, 1)
    expectColor("color(srgb 0 0 1 / 0.5)", 0, 0, 1, 0.5)
    // Display P3 white and black are the same in sRGB.
    expectColor("color(display-p3 1 1 1)", 1, 1, 1, 1)
    expectColor("color(display-p3 0 0 0 / 50%)", 0, 0, 0, 0.5)
    // Display P3 red lies outside sRGB and is clipped to sRGB red.
    expectColor("color(display-p3 1 0 0)", 1, 0, 0, 1)
  }

  @Test(arguments: [
    "oklch(0.7 0.1 200)", "hsl(120, 50%, 50%)", "#ff0000", "red", "rgb(1, 2)", "rgb(1, 2, 3, 4, 5)",
    "color(rec2020 1 0 0)", "rgb(a, b, c)", "rgb(1 2 3 / 4 5)", "", "rgb(1, 2 3)",
  ])
  func rejectsOtherSyntax(_ css: String) {
    #expect(WebWidgetColor(css: css) == nil)
  }
}
