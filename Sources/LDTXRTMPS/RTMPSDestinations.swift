// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

public enum RTMPSCanvas: String, Sendable, Equatable, Hashable {
  case landscape
  case portrait
}

/// One or two Canvas destinations used by an RTMPS publishing session.
public struct RTMPSDestinations: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let landscape: RTMPSDestination?
  public let portrait: RTMPSDestination?

  public init(
    landscape: RTMPSDestination? = nil,
    portrait: RTMPSDestination? = nil
  ) throws {
    guard landscape != nil || portrait != nil,
      landscape != portrait,
      landscape?.streamName != portrait?.streamName
    else { throw RTMPSError.invalidDestination }
    self.landscape = landscape
    self.portrait = portrait
  }

  public init(_ dual: YouTubeDualRTMPSDestinations) {
    landscape = dual.landscape
    portrait = dual.portrait
  }

  public var canvases: Set<RTMPSCanvas> {
    var result: Set<RTMPSCanvas> = []
    if landscape != nil { result.insert(.landscape) }
    if portrait != nil { result.insert(.portrait) }
    return result
  }

  public func destination(for canvas: RTMPSCanvas) -> RTMPSDestination? {
    switch canvas {
    case .landscape: landscape
    case .portrait: portrait
    }
  }

  public var description: String { "RTMPSDestinations(<redacted>)" }
  public var debugDescription: String { description }
}

/// Reflection shows no stored values, matching the redacted description.
extension RTMPSDestinations: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
