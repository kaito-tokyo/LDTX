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

/// Resolves the RTMPS destination of a Workspace's Twitch output for the selected Canvas.
public enum WorkspaceV4TwitchRTMPSDestinationResolver {
  public static func resolve(
    output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    configurations: [TwitchStreamKeyConfiguration],
    streamKeyID: String?
  ) throws -> YouTubeRTMPSDestinations {
    guard let configuration = configurations.first(where: { $0.id == streamKeyID }) else {
      throw WorkspaceV4TwitchOutputError.missingStreamKey
    }
    let destination = try configuration.destination()
    if (output.twitchSettings?.canvas ?? .unspecified).usesPortrait {
      return try YouTubeRTMPSDestinations(portrait: destination)
    }
    return try YouTubeRTMPSDestinations(landscape: destination)
  }
}
