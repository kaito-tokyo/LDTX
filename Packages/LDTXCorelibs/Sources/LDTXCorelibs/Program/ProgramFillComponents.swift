// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

struct CSSRGBAColor: Codable, Equatable, Sendable {
  var red: Float
  var green: Float
  var blue: Float
  var alpha: Float

  init(red: Float, green: Float, blue: Float, alpha: Float) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let string = try container.decode(String.self)
    guard let color = Self.parse(string) else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription:
          "Expected rgba(<red> <green> <blue> / <alpha>) with RGB integers 0...255 and alpha 0...1."
      )
    }
    self = color
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(cssString)
  }

  private var cssString: String {
    let red = Self.u8String(red)
    let green = Self.u8String(green)
    let blue = Self.u8String(blue)
    let alpha = Self.alphaString(alpha)
    return "rgba(\(red) \(green) \(blue) / \(alpha))"
  }

  private static func parse(_ string: String) -> CSSRGBAColor? {
    let prefix = "rgba("
    let suffix = ")"
    guard string.hasPrefix(prefix), string.hasSuffix(suffix) else {
      return nil
    }
    let body = String(string.dropFirst(prefix.count).dropLast(suffix.count))
    let parts = body.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 5,
      parts[3] == "/",
      let red = UInt8(parts[0]),
      let green = UInt8(parts[1]),
      let blue = UInt8(parts[2]),
      let alpha = Float(parts[4]),
      alpha >= 0,
      alpha <= 1
    else {
      return nil
    }
    return CSSRGBAColor(
      red: Float(red) / 255,
      green: Float(green) / 255,
      blue: Float(blue) / 255,
      alpha: alpha
    )
  }

  private static func u8String(_ value: Float) -> String {
    String(min(max(Int((value * 255).rounded()), 0), 255))
  }

  private static func alphaString(_ value: Float) -> String {
    let clamped = min(max(value, 0), 1)
    if clamped == 0 || clamped == 1 {
      return String(Int(clamped))
    }
    return String(format: "%.6g", Double(clamped))
  }
}

public struct FillSolidColorComponent: ProgramComponentParameters {
  public var red: Float
  public var green: Float
  public var blue: Float
  public var alpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case color0
    case clip
  }

  public init(
    red: Float = 0.95,
    green: Float = 0.20,
    blue: Float = 0.18,
    alpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    red = color0.red
    green = color0.green
    blue = color0.blue
    alpha = color0.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(
      CSSRGBAColor(red: red, green: green, blue: blue, alpha: alpha), forKey: .color0)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillLinearGradientComponent: ProgramComponentParameters {
  public var startX: Float
  public var startY: Float
  public var endX: Float
  public var endY: Float
  public var startRed: Float
  public var startGreen: Float
  public var startBlue: Float
  public var startAlpha: Float
  public var endRed: Float
  public var endGreen: Float
  public var endBlue: Float
  public var endAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case startX
    case startY
    case endX
    case endY
    case color0
    case color1
    case clip
  }

  public init(
    startX: Float = 0,
    startY: Float = 0,
    endX: Float = 1,
    endY: Float = 1,
    startRed: Float = 0.10,
    startGreen: Float = 0.72,
    startBlue: Float = 0.95,
    startAlpha: Float = 1,
    endRed: Float = 0.08,
    endGreen: Float = 0.16,
    endBlue: Float = 0.50,
    endAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.startX = startX
    self.startY = startY
    self.endX = endX
    self.endY = endY
    self.startRed = startRed
    self.startGreen = startGreen
    self.startBlue = startBlue
    self.startAlpha = startAlpha
    self.endRed = endRed
    self.endGreen = endGreen
    self.endBlue = endBlue
    self.endAlpha = endAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    startX = try container.decode(Float.self, forKey: .startX)
    startY = try container.decode(Float.self, forKey: .startY)
    endX = try container.decode(Float.self, forKey: .endX)
    endY = try container.decode(Float.self, forKey: .endY)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    startRed = color0.red
    startGreen = color0.green
    startBlue = color0.blue
    startAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    endRed = color1.red
    endGreen = color1.green
    endBlue = color1.blue
    endAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(startX, forKey: .startX)
    try container.encode(startY, forKey: .startY)
    try container.encode(endX, forKey: .endX)
    try container.encode(endY, forKey: .endY)
    try container.encode(
      CSSRGBAColor(red: startRed, green: startGreen, blue: startBlue, alpha: startAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: endRed, green: endGreen, blue: endBlue, alpha: endAlpha), forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillRadialGradientComponent: ProgramComponentParameters {
  public var centerX: Float
  public var centerY: Float
  public var innerRadius: Float
  public var outerRadius: Float
  public var innerRed: Float
  public var innerGreen: Float
  public var innerBlue: Float
  public var innerAlpha: Float
  public var outerRed: Float
  public var outerGreen: Float
  public var outerBlue: Float
  public var outerAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case centerX
    case centerY
    case innerRadius
    case outerRadius
    case color0
    case color1
    case clip
  }

  public init(
    centerX: Float = 0.5,
    centerY: Float = 0.5,
    innerRadius: Float = 0,
    outerRadius: Float = 0.72,
    innerRed: Float = 0.96,
    innerGreen: Float = 0.96,
    innerBlue: Float = 0.98,
    innerAlpha: Float = 1,
    outerRed: Float = 0.42,
    outerGreen: Float = 0.10,
    outerBlue: Float = 0.80,
    outerAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.centerX = centerX
    self.centerY = centerY
    self.innerRadius = innerRadius
    self.outerRadius = outerRadius
    self.innerRed = innerRed
    self.innerGreen = innerGreen
    self.innerBlue = innerBlue
    self.innerAlpha = innerAlpha
    self.outerRed = outerRed
    self.outerGreen = outerGreen
    self.outerBlue = outerBlue
    self.outerAlpha = outerAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    centerX = try container.decode(Float.self, forKey: .centerX)
    centerY = try container.decode(Float.self, forKey: .centerY)
    innerRadius = try container.decode(Float.self, forKey: .innerRadius)
    outerRadius = try container.decode(Float.self, forKey: .outerRadius)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    innerRed = color0.red
    innerGreen = color0.green
    innerBlue = color0.blue
    innerAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    outerRed = color1.red
    outerGreen = color1.green
    outerBlue = color1.blue
    outerAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(centerX, forKey: .centerX)
    try container.encode(centerY, forKey: .centerY)
    try container.encode(innerRadius, forKey: .innerRadius)
    try container.encode(outerRadius, forKey: .outerRadius)
    try container.encode(
      CSSRGBAColor(red: innerRed, green: innerGreen, blue: innerBlue, alpha: innerAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: outerRed, green: outerGreen, blue: outerBlue, alpha: outerAlpha),
      forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillConicGradientComponent: ProgramComponentParameters {
  public var centerX: Float
  public var centerY: Float
  public var startAngleRadians: Float
  public var startRed: Float
  public var startGreen: Float
  public var startBlue: Float
  public var startAlpha: Float
  public var endRed: Float
  public var endGreen: Float
  public var endBlue: Float
  public var endAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case centerX
    case centerY
    case startAngleRadians
    case color0
    case color1
    case clip
  }

  public init(
    centerX: Float = 0.5,
    centerY: Float = 0.5,
    startAngleRadians: Float = 0,
    startRed: Float = 0.95,
    startGreen: Float = 0.18,
    startBlue: Float = 0.60,
    startAlpha: Float = 1,
    endRed: Float = 0.12,
    endGreen: Float = 0.75,
    endBlue: Float = 0.90,
    endAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.centerX = centerX
    self.centerY = centerY
    self.startAngleRadians = startAngleRadians
    self.startRed = startRed
    self.startGreen = startGreen
    self.startBlue = startBlue
    self.startAlpha = startAlpha
    self.endRed = endRed
    self.endGreen = endGreen
    self.endBlue = endBlue
    self.endAlpha = endAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    centerX = try container.decode(Float.self, forKey: .centerX)
    centerY = try container.decode(Float.self, forKey: .centerY)
    startAngleRadians = try container.decode(Float.self, forKey: .startAngleRadians)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    startRed = color0.red
    startGreen = color0.green
    startBlue = color0.blue
    startAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    endRed = color1.red
    endGreen = color1.green
    endBlue = color1.blue
    endAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(centerX, forKey: .centerX)
    try container.encode(centerY, forKey: .centerY)
    try container.encode(startAngleRadians, forKey: .startAngleRadians)
    try container.encode(
      CSSRGBAColor(red: startRed, green: startGreen, blue: startBlue, alpha: startAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: endRed, green: endGreen, blue: endBlue, alpha: endAlpha), forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillClip: Codable, Equatable, Sendable {
  public var top: Float
  public var right: Float
  public var bottom: Float
  public var left: Float

  public init(top: Float = 0, right: Float = 0, bottom: Float = 0, left: Float = 0) {
    self.top = top
    self.right = right
    self.bottom = bottom
    self.left = left
  }
}
