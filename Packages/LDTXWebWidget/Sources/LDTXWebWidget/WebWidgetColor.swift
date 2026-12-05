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

  /// Parses a computed CSS color: `rgb()`, `rgba()`, `transparent`, `color(srgb …)` and
  /// `color(display-p3 …)`. Returns nil for any other syntax, which callers draw as transparent.
  public init?(css: String) {
    let text = css.trimmingCharacters(in: .whitespaces).lowercased()
    if text == "transparent" {
      self = .transparent
      return
    }
    guard let open = text.firstIndex(of: "("), text.hasSuffix(")") else { return nil }
    let function = text[..<open].trimmingCharacters(in: .whitespaces)
    let body = text[text.index(after: open)..<text.index(before: text.endIndex)]
    switch function {
    case "rgb", "rgba":
      guard let parts = Self.components(body), parts.channels.count == 3,
        let channels = Self.rgbChannels(parts.channels),
        let alpha = Self.alpha(parts.alpha)
      else { return nil }
      self.init(red: channels[0], green: channels[1], blue: channels[2], alpha: alpha)
    case "color":
      guard let parts = Self.components(body), parts.channels.count == 4,
        let alpha = Self.alpha(parts.alpha)
      else { return nil }
      let values = parts.channels.dropFirst().map { Self.number($0, percentScale: 1) }
      guard values.allSatisfy({ $0 != nil }) else { return nil }
      let rgb = values.map { $0! }
      switch parts.channels[0] {
      case "srgb":
        self.init(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: alpha)
      case "display-p3":
        let srgb = Self.displayP3ToSRGB(SIMD3(rgb[0], rgb[1], rgb[2]))
        self.init(red: srgb.x, green: srgb.y, blue: srgb.z, alpha: alpha)
      default:
        return nil
      }
    default:
      return nil
    }
  }

  private static func unit(_ value: Float) -> Float {
    value.isFinite ? min(max(value, 0), 1) : 0
  }

  /// Splits a function body into channel tokens and an optional alpha token. Accepts both the
  /// legacy comma syntax and the modern space syntax with `/ alpha`.
  private static func components(_ body: Substring) -> (channels: [String], alpha: String?)? {
    if body.contains(",") {
      let parts = body.split(separator: ",", omittingEmptySubsequences: false).map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      guard parts.allSatisfy({ !$0.isEmpty && !$0.contains(" ") && !$0.contains("/") }) else {
        return nil
      }
      switch parts.count {
      case 3: return (parts, nil)
      case 4: return (Array(parts.prefix(3)), parts[3])
      default: return nil
      }
    }
    let halves = body.split(separator: "/", omittingEmptySubsequences: false)
    guard halves.count <= 2 else { return nil }
    let channels = halves[0].split(separator: " ").map(String.init)
    let alpha = halves.count == 2 ? halves[1].trimmingCharacters(in: .whitespaces) : nil
    guard alpha.map({ !$0.isEmpty && !$0.contains(" ") }) ?? true else { return nil }
    return (channels, alpha)
  }

  private static func rgbChannels(_ tokens: [String]) -> [Float]? {
    let values = tokens.map { number($0, percentScale: 255) }
    guard values.allSatisfy({ $0 != nil }) else { return nil }
    return values.map { $0! / 255 }
  }

  private static func alpha(_ token: String?) -> Float? {
    guard let token else { return 1 }
    return number(token, percentScale: 1)
  }

  /// A number, or a percentage of `percentScale`. `none` counts as zero.
  private static func number(_ token: String, percentScale: Float) -> Float? {
    if token == "none" { return 0 }
    if token.hasSuffix("%") {
      guard let value = Float(token.dropLast()), value.isFinite else { return nil }
      return value / 100 * percentScale
    }
    guard let value = Float(token), value.isFinite else { return nil }
    return value
  }

  /// Converts gamma-encoded Display P3 to gamma-encoded sRGB, clipping out-of-gamut values.
  static func displayP3ToSRGB(_ p3: SIMD3<Float>) -> SIMD3<Float> {
    func linear(_ v: Float) -> Float {
      let a = abs(v)
      let l = a <= 0.04045 ? a / 12.92 : pow((a + 0.055) / 1.055, 2.4)
      return v < 0 ? -l : l
    }
    func encoded(_ v: Float) -> Float {
      let a = abs(v)
      let e = a <= 0.0031308 ? a * 12.92 : 1.055 * pow(a, 1 / 2.4) - 0.055
      return v < 0 ? -e : e
    }
    let l = SIMD3(linear(p3.x), linear(p3.y), linear(p3.z))
    // Linear Display P3 to linear sRGB (both D65).
    let r = 1.2249401 * l.x - 0.2249404 * l.y + 0.0000001 * l.z
    let g = -0.0420569 * l.x + 1.0420571 * l.y - 0.0000001 * l.z
    let b = -0.0196376 * l.x - 0.0786361 * l.y + 1.0982735 * l.z
    return SIMD3(encoded(r), encoded(g), encoded(b))
  }
}
