// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXTwitchEnhancedBroadcasting

#if LDTX_TWITCH_KEY_QUERY_AUDIT
  import OSLog
#endif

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
    canvases: [TwitchClientConfigurationCanvas],
    vodTrackAudio: Bool = false
  ) -> TwitchClientConfigurationRequest {
    TwitchClientConfigurationRequest(
      streamKey: streamKey, clientVersion: clientVersion, system: systemInformation(),
      canvases: canvases,
      maximumVideoTracks: settings?.maximumVideoTracks.map(Int.init),
      maximumAggregateBitrateKbps: settings?.maximumAggregateBitrateKbps.map(Int.init),
      vodTrackAudio: vodTrackAudio)
  }

  /// Asks Twitch for the tracks to send and validates them against the Canvases.
  ///
  /// `vodTrackAudio` asks for a separate VOD audio track; LDTX asks for it only when the VOD mix
  /// differs from the live mix.
  public func plan(
    settings: Ldtx_Workspace_V4_TwitchOutputSettings?,
    streamKey: String,
    canvases: [TwitchClientConfigurationCanvas],
    keyFrameIntervalSeconds: Int,
    vodTrackAudio: Bool = false
  ) async throws -> TwitchEnhancedBroadcastingPlan {
    let request = request(
      settings: settings, streamKey: streamKey, canvases: canvases, vodTrackAudio: vodTrackAudio)
    #if LDTX_TWITCH_KEY_QUERY_AUDIT
      let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "TwitchKeyQueryAudit")
      let requestQuery = (request.jsonObject["authentication"] as? String)
        .flatMap(TwitchStreamKeyConfiguration.query(in:))
      let hasRequestQuery = requestQuery?.isEmpty == false
      logger.notice("configuration key query present=\(hasRequestQuery, privacy: .public)")
      // An audit build must never start a public Twitch broadcast.
      guard requestQuery == "bandwidthtest=true" else { throw RTMPSError.invalidDestination }
    #endif
    let response = try await withCheckedThrowingContinuation { continuation in
      client.fetch(request) { continuation.resume(with: $0) }
    }
    let plan = try TwitchEnhancedBroadcastingPlan(
      response: response, canvases: canvases, keyFrameIntervalSeconds: keyFrameIntervalSeconds,
      streamKeyQuery: TwitchStreamKeyConfiguration.query(in: streamKey))
    #if LDTX_TWITCH_KEY_QUERY_AUDIT
      let publishQuery = TwitchStreamKeyConfiguration.query(in: plan.streamName)
      let expected = (requestQuery ?? "") + "&clientConfigId=\(plan.configID)"
      let queriesMatch = publishQuery?.utf8.elementsEqual(expected.utf8) == true
      logger.notice(
        "plan key query matches configuration=\(queriesMatch, privacy: .public)"
      )
      guard queriesMatch else { throw RTMPSError.invalidDestination }
    #endif
    return plan
  }
}
