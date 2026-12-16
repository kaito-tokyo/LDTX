// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A streaming error tagged with the service it came from.
///
/// YouTube and Twitch share the RTMPS publisher, whose errors name no service, and both can
/// stream at once. The tag keeps the underlying error, so its public diagnostic is unchanged.
public enum WorkspaceStreamingOutputError: LocalizedError {
  case youtube(any Error)
  case twitch(any Error)

  public var errorDescription: String? {
    switch self {
    case .youtube(let error): "YouTube: \(error.localizedDescription)"
    case .twitch(let error): "Twitch: \(error.localizedDescription)"
    }
  }

  /// Tags an error from YouTube output unless it already names YouTube.
  static func youtube(tagging error: any Error) -> any Error {
    error is WorkspaceV4YouTubeOutputError || error is Self ? error : Self.youtube(error)
  }

  /// Tags an error from Twitch output unless it already names Twitch.
  static func twitch(tagging error: any Error) -> any Error {
    error is WorkspaceV4TwitchOutputError || error is Self ? error : Self.twitch(error)
  }
}

/// Diagnostics for one output attempt. Cleanup never replaces the initiating error.
struct WorkspaceOutputFailures {
  enum Phase: String {
    case output, visionArchive, recordingFinalization, youtubeFinalization, twitchFinalization
  }

  struct Secondary {
    let error: NSError
    let phase: Phase
  }

  private(set) var primary: NSError?
  private(set) var secondary: [Secondary] = []

  mutating func record(_ error: any Error, phase: Phase) {
    if primary == nil {
      primary = error as NSError
    } else {
      secondary.append(Secondary(error: error as NSError, phase: phase))
    }
  }
}
