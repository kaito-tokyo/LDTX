// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

/// A bounded local-time presentation rather than an unrestricted text API.
///
/// Coordinates are normalized to the Program canvas. The Clock runtime reads
/// its own current-time provider; frame timestamps are intentionally absent
/// from this persisted definition.
public struct TextOverlayComponent: ProgramComponentParameters {
  /// Nil retains the legacy fixed-extent Program representation. Workspace Clocks
  /// specify a pixel font size and use destinationWidth/Height as layer scales.
  public var fontSize: Float?
  /// A resolved native RTFD overlay shares the retained texture lifecycle with Clock.
  /// Nil selects the clock formatter; an empty RTFD document renders no text.
  public var resolvedRTFD: Data? = nil
  public var destinationX: Float
  public var destinationY: Float
  public var destinationWidth: Float
  public var destinationHeight: Float
  public var showsSeconds: Bool
  public var uses24HourTime: Bool
  public var foregroundRed: Float
  public var foregroundGreen: Float
  public var foregroundBlue: Float
  public var foregroundAlpha: Float
  public var showsDate: Bool
  public var usesSystemTimeZone: Bool
  public var utcOffsetMinutes: Int32
  public var outlines: [ClockTextOutline]

  enum CodingKeys: String, CodingKey {
    case fontSize
    case destinationX
    case destinationY
    case destinationWidth
    case destinationHeight
    case showsSeconds
    case uses24HourTime
    case foregroundColor
    case showsDate
    case usesSystemTimeZone
    case utcOffsetMinutes
    case outlines
    case resolvedRTFD
  }

  public init(
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationWidth: Float = 1,
    destinationHeight: Float = 1,
    fontSize: Float? = nil,
    showsSeconds: Bool = true,
    uses24HourTime: Bool = true,
    foregroundRed: Float = 1,
    foregroundGreen: Float = 1,
    foregroundBlue: Float = 1,
    foregroundAlpha: Float = 1,
    showsDate: Bool = false,
    usesSystemTimeZone: Bool = true,
    utcOffsetMinutes: Int32 = 0,
    outlines: [ClockTextOutline] = []
  ) {
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationWidth = destinationWidth
    self.destinationHeight = destinationHeight
    self.fontSize = fontSize
    self.showsSeconds = showsSeconds
    self.uses24HourTime = uses24HourTime
    self.foregroundRed = foregroundRed
    self.foregroundGreen = foregroundGreen
    self.foregroundBlue = foregroundBlue
    self.foregroundAlpha = foregroundAlpha
    self.showsDate = showsDate
    self.usesSystemTimeZone = usesSystemTimeZone
    self.utcOffsetMinutes = utcOffsetMinutes
    self.outlines = Array(outlines.prefix(2))
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    destinationWidth = try container.decodeIfPresent(Float.self, forKey: .destinationWidth) ?? 1
    destinationHeight = try container.decodeIfPresent(Float.self, forKey: .destinationHeight) ?? 1
    fontSize = try container.decodeIfPresent(Float.self, forKey: .fontSize)
    showsSeconds = try container.decodeIfPresent(Bool.self, forKey: .showsSeconds) ?? true
    uses24HourTime = try container.decodeIfPresent(Bool.self, forKey: .uses24HourTime) ?? true
    let foreground =
      try container.decodeIfPresent(CSSRGBAColor.self, forKey: .foregroundColor)
      ?? CSSRGBAColor(red: 1, green: 1, blue: 1, alpha: 1)
    foregroundRed = foreground.red
    foregroundGreen = foreground.green
    foregroundBlue = foreground.blue
    foregroundAlpha = foreground.alpha
    showsDate = try container.decodeIfPresent(Bool.self, forKey: .showsDate) ?? false
    usesSystemTimeZone =
      try container.decodeIfPresent(Bool.self, forKey: .usesSystemTimeZone) ?? true
    utcOffsetMinutes = try container.decodeIfPresent(Int32.self, forKey: .utcOffsetMinutes) ?? 0
    outlines = Array(
      (try container.decodeIfPresent([ClockTextOutline].self, forKey: .outlines) ?? []).prefix(2))
    resolvedRTFD = try container.decodeIfPresent(Data.self, forKey: .resolvedRTFD)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationWidth, forKey: .destinationWidth)
    try container.encode(destinationHeight, forKey: .destinationHeight)
    try container.encodeIfPresent(fontSize, forKey: .fontSize)
    try container.encode(showsSeconds, forKey: .showsSeconds)
    try container.encode(uses24HourTime, forKey: .uses24HourTime)
    try container.encode(
      CSSRGBAColor(
        red: foregroundRed,
        green: foregroundGreen,
        blue: foregroundBlue,
        alpha: foregroundAlpha
      ),
      forKey: .foregroundColor
    )
    try container.encode(showsDate, forKey: .showsDate)
    try container.encode(usesSystemTimeZone, forKey: .usesSystemTimeZone)
    try container.encode(utcOffsetMinutes, forKey: .utcOffsetMinutes)
    try container.encode(Array(outlines.prefix(2)), forKey: .outlines)
    try container.encodeIfPresent(resolvedRTFD, forKey: .resolvedRTFD)
  }
}

public struct ClockTextOutline: Codable, Equatable, Sendable {
  public var thickness: Float
  public var color: String

  public init(thickness: Float = 1, color: String = "#000000") {
    self.thickness = thickness
    self.color = color
  }
}
