// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A color from a captured display list, as premultiplied sRGB components in [0, 1].
public struct WebWidgetColor: Sendable, Equatable {
  public var red: Float
  public var green: Float
  public var blue: Float
  public var alpha: Float

  public static let transparent = WebWidgetColor(red: 0, green: 0, blue: 0, alpha: 0)

  /// Makes a color from straight (not premultiplied) sRGB components, clamped to [0, 1].
  public init(red: Float, green: Float, blue: Float, alpha: Float) {
    let a = Self.unit(alpha)
    self.red = Self.unit(red) * a
    self.green = Self.unit(green) * a
    self.blue = Self.unit(blue) * a
    self.alpha = a
  }

  /// Makes a color from the wire's RGBA: straight 8-bit sRGB, red in the lowest byte.
  public init(rgba: UInt32) {
    func channel(_ shift: UInt32) -> Float { Float((rgba >> shift) & 0xFF) / 255 }
    self.init(red: channel(0), green: channel(8), blue: channel(16), alpha: channel(24))
  }

  private static func unit(_ value: Float) -> Float {
    value.isFinite ? min(max(value, 0), 1) : 0
  }
}
