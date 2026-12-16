// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXTwitchEnhancedBroadcasting

public enum WorkspaceV4TwitchEnhancedBroadcastingError: LocalizedError, Equatable {
  /// The configuration was fetched and accepted, but LDTX cannot send its tracks yet.
  case publishingUnavailable

  public var errorDescription: String? {
    switch self {
    case .publishingUnavailable:
      "Enhanced Broadcasting and Dual Format cannot be sent yet. Choose Standard in the Twitch output settings."
    }
  }
}

/// Builds a Workspace's GetClientConfiguration request and validates Twitch's answer.
public struct WorkspaceV4TwitchEnhancedBroadcasting: Sendable {
  public var client: TwitchClientConfigurationClient
  public var systemInformation: @Sendable () -> TwitchSystemInformation
  public var clientVersion: String

  public init(
    client: TwitchClientConfigurationClient = .init(),
    systemInformation: @escaping @Sendable () -> TwitchSystemInformation = {
      .current()
    },
    clientVersion: String = Bundle.main.object(
      forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
  ) {
    self.client = client
    self.systemInformation = systemInformation
    self.clientVersion = clientVersion
  }

  /// The Canvases a mode asks Twitch to plan for: Landscape, then Portrait for Dual Format.
  public static func canvases(
    mode: Ldtx_Workspace_V4_TwitchBroadcastMode,
    landscape: TwitchClientConfigurationCanvas,
    portrait: TwitchClientConfigurationCanvas
  ) -> [TwitchClientConfigurationCanvas] {
    mode.usesDualFormat ? [landscape, portrait] : [landscape]
  }

  public func request(
    settings: Ldtx_Workspace_V4_TwitchOutputSettings?,
    streamKey: String,
    canvases: [TwitchClientConfigurationCanvas]
  ) -> TwitchClientConfigurationRequest {
    TwitchClientConfigurationRequest(
      streamKey: streamKey, clientVersion: clientVersion, system: systemInformation(),
      canvases: canvases,
      maximumVideoTracks: settings?.maximumVideoTracks.map(Int.init),
      maximumAggregateBitrateKbps: settings?.maximumAggregateBitrateKbps.map(Int.init))
  }

  /// Asks Twitch for the tracks to send and validates them against the Canvases.
  public func plan(
    settings: Ldtx_Workspace_V4_TwitchOutputSettings?,
    streamKey: String,
    canvases: [TwitchClientConfigurationCanvas],
    keyFrameIntervalSeconds: Int
  ) async throws -> TwitchEnhancedBroadcastingPlan {
    let response = try await client.fetch(
      request(settings: settings, streamKey: streamKey, canvases: canvases))
    return try TwitchEnhancedBroadcastingPlan(
      response: response, canvases: canvases, keyFrameIntervalSeconds: keyFrameIntervalSeconds)
  }
}
