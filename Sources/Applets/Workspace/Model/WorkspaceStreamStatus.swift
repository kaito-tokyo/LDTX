// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs

/// Sender-side status only. A publisher sending media does not imply a public broadcast.
public struct WorkspaceStreamStatus: Equatable, Sendable {
  /// Twitch Dual Format uses one connection for all of its video tracks.
  public enum Destination: CaseIterable, Sendable {
    case youtubeLandscape, youtubePortrait, twitch
  }

  public enum Phase: Equatable, Sendable {
    case connecting, sending
    case reconnecting(attempt: Int)
    case stopped
  }

  public private(set) var phase: Phase = .connecting
  public private(set) var reconnectAttempts = 0
  /// Audio and video samples discarded across completed reconnects, not a frame count.
  public private(set) var droppedSamples = 0

  public init() {}

  public mutating func receive(_ event: RTMPSPublisherEvent) {
    switch event {
    case .connecting: self = Self()
    case .firstVideoKeyFrameSent: phase = .sending
    case .reconnecting(let attempt):
      phase = .reconnecting(attempt: attempt)
      reconnectAttempts += 1
    case .resumed(let count):
      phase = .sending
      droppedSamples += count
    case .stopped: phase = .stopped
    default: break
    }
  }
}
