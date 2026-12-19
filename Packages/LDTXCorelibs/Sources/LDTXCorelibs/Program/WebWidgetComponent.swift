// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

/// A web page overlay. The page is laid out for its viewport, in CSS pixels, and its
/// retained texture is placed like a font-sized Clock: destinationX/Y are Canvas-normalized
/// origins and destinationWidth/Height are Canvas-normalized extents after layer scaling.
/// Which loopback HTTP services a Web Widget page may reach through fetch.
public enum WebWidgetLoopbackFetchAccess: Codable, Hashable, Sendable {
  /// No loopback service.
  case denied
  /// Loopback services on these ports only.
  case ports(Set<Int>)
  /// Loopback services on every port. The default.
  case allPorts
}

public struct WebWidgetComponent: ProgramComponentParameters {
  /// The frame rate used when a Web Widget does not specify one.
  public static let defaultFrameRate: Int = 30

  public var url: String
  public var viewportWidth: Int
  public var viewportHeight: Int
  public var frameRate: Int
  public var loopbackFetch: WebWidgetLoopbackFetchAccess
  /// Whether the page's audio is captured for its audio channel. Off by default.
  public var capturesAudio: Bool
  public var destinationX: Float
  public var destinationY: Float
  public var destinationWidth: Float
  public var destinationHeight: Float

  enum CodingKeys: String, CodingKey {
    case url
    case viewportWidth
    case viewportHeight
    case frameRate
    case loopbackFetch
    case capturesAudio
    case destinationX
    case destinationY
    case destinationWidth
    case destinationHeight
  }

  public init(
    url: String = "",
    viewportWidth: Int = 0,
    viewportHeight: Int = 0,
    frameRate: Int = WebWidgetComponent.defaultFrameRate,
    loopbackFetch: WebWidgetLoopbackFetchAccess = .allPorts,
    capturesAudio: Bool = false,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationWidth: Float = 0,
    destinationHeight: Float = 0
  ) {
    self.url = url
    self.viewportWidth = viewportWidth
    self.viewportHeight = viewportHeight
    self.frameRate = frameRate
    self.loopbackFetch = loopbackFetch
    self.capturesAudio = capturesAudio
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationWidth = destinationWidth
    self.destinationHeight = destinationHeight
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
    viewportWidth = try container.decodeIfPresent(Int.self, forKey: .viewportWidth) ?? 0
    viewportHeight = try container.decodeIfPresent(Int.self, forKey: .viewportHeight) ?? 0
    frameRate =
      try container.decodeIfPresent(Int.self, forKey: .frameRate) ?? Self.defaultFrameRate
    loopbackFetch =
      try container.decodeIfPresent(WebWidgetLoopbackFetchAccess.self, forKey: .loopbackFetch)
      ?? .allPorts
    capturesAudio = try container.decodeIfPresent(Bool.self, forKey: .capturesAudio) ?? false
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    destinationWidth = try container.decodeIfPresent(Float.self, forKey: .destinationWidth) ?? 0
    destinationHeight = try container.decodeIfPresent(Float.self, forKey: .destinationHeight) ?? 0
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(url, forKey: .url)
    try container.encode(viewportWidth, forKey: .viewportWidth)
    try container.encode(viewportHeight, forKey: .viewportHeight)
    try container.encode(frameRate, forKey: .frameRate)
    try container.encode(loopbackFetch, forKey: .loopbackFetch)
    try container.encode(capturesAudio, forKey: .capturesAudio)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationWidth, forKey: .destinationWidth)
    try container.encode(destinationHeight, forKey: .destinationHeight)
  }
}
