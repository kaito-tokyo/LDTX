// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import LDTXYouTubeRTMPS

public enum WorkspaceV4TwitchOutputError: LocalizedError, Equatable {
  case missingStreamKey

  public var errorDescription: String? {
    switch self {
    case .missingStreamKey:
      "Select a Twitch Stream Key before starting Twitch output."
    }
  }
}

/// The H.264 encoding Twitch output uses.
public enum WorkspaceV4TwitchVideoEncoding {
  /// The highest video bit rate sent to Twitch. Twitch Inspector reports 6 Mbps of video plus
  /// AAC audio as too high; this leaves room for audio and RTMP overhead below that limit.
  public static let maximumVideoBitRate = 5_000_000

  /// Whether Twitch needs its own encoder because the Canvas's bit rate exceeds the limit.
  /// Otherwise Twitch shares the Canvas's main H.264 output.
  public static func needsDedicatedEncoder(canvasVideoBitRate: Int) -> Bool {
    canvasVideoBitRate > maximumVideoBitRate
  }
}

/// Resolves the RTMPS destination of a Workspace's Twitch output for the selected Canvas.
public enum WorkspaceV4TwitchRTMPSDestinationResolver {
  /// The selected Twitch stream key configuration.
  public static func configuration(
    configurations: [TwitchStreamKeyConfiguration], streamKeyID: String?
  ) throws -> TwitchStreamKeyConfiguration {
    guard let configuration = configurations.first(where: { $0.id == streamKeyID }) else {
      throw WorkspaceV4TwitchOutputError.missingStreamKey
    }
    return configuration
  }

  public static func resolve(
    output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    configurations: [TwitchStreamKeyConfiguration],
    streamKeyID: String?
  ) throws -> YouTubeRTMPSDestinations {
    let destination = try self.configuration(
      configurations: configurations, streamKeyID: streamKeyID
    ).destination()
    if (output.twitchSettings?.canvas ?? .unspecified).usesPortrait {
      return try YouTubeRTMPSDestinations(portrait: destination)
    }
    return try YouTubeRTMPSDestinations(landscape: destination)
  }
}
