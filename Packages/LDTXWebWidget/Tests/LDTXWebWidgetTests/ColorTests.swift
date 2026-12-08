// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWebWidget
import Testing

@Suite struct ColorTests {
  @Test func unpacksAndPremultipliesWireColors() {
    let color = WebWidgetColor(rgba: 0x8000_FF33)
    let alpha: Float = 128 / 255
    #expect(color.red == 0.2 * alpha && color.green == 1 * alpha && color.blue == 0)
    #expect(color.alpha == alpha)
    #expect(WebWidgetColor(rgba: 0x00FF_FFFF) == .transparent)
  }
}
