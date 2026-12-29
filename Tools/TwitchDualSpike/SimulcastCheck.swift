// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXMP4
@testable import LDTXProgramRuntime
@testable import LDTXRTMPS
import LDTXTwitchEnhancedBroadcasting
@testable import LDTXWorkspaceAppletService

/// Offline only. Both services use real packetizers and separate in-memory RTMP peers.
@MainActor
struct SimulcastCheck {
  let youtube: RTMPSWorkspaceService
  let receiver: Loopback
  let subscriptions: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)]
  let rate: Int
  let reconnect: Bool

  init(
    plan: TwitchEnhancedBroadcastingPlan,
    output: WorkspaceV4RecordingSession.TwitchMultitrackOutput,
    reconnect: Bool,
    failureHandler: @escaping RTMPSWorkspaceService.FailureHandler
  ) throws {
    let settings = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4.with {
      $0.youtubeEnabled = true
      $0.twitchEnabled = true
      $0.twitchSettings = .with { $0.mode = .dualFormat }
      $0.youtubeSettings = .with { $0.ingestMode = .landscapeRtmps }
    }
    let canvas = SegmentedMP4WriterConfiguration(
      width: 1920, height: 1080, frameRate: Probe.fps, videoBitRate: 6_800_000)
    let route = try WorkspaceV4YouTubeRoute(output: settings).sharing(plan, canvas: canvas)
    guard plan.ingestURL.host == "loopback.invalid", !route.encodesLandscape,
      let track = route.sharedLandscape, let hub = try route.sharedHub(in: output)
    else { throw SpikeError.plan }
    rate = track.bitRate
    self.reconnect = reconnect
    let peer = Loopback(ids: [0], youtube: true, interruptOnce: reconnect)
    receiver = peer
    let destinations = try RTMPSDestinations(
      landscape: RTMPSDestination(ingestionURL: plan.ingestURL, streamName: "offline-youtube"))
    youtube = RTMPSWorkspaceService(
      destinations: destinations,
      publisher: YouTubeDualRTMPSPublisher { _ in
        RTMPSPublisher(
          transport: peer, options: .init(reconnectDelays: reconnect ? [.milliseconds(100)] : []))
      },
      videoEncodingMetadata: route.metadata(for: [
        .landscape: .init(frameRate: Double(canvas.frameRate), bitRate: canvas.videoBitRate)
      ]), failureHandler: failureHandler)
    subscriptions = route.subscribe(
      youtube, landscapeHub: hub, portraitHub: ProgramOutputMediaHub())
  }

  func verify(twitch: Loopback) async throws {
    try await receiver.verifyYouTube()
    let left = await twitch.pictures
    let right = await receiver.pictures
    let expected = reconnect ? left.filter { $0.key < 1000 || $0.key >= 2000 } : left
    guard await twitch.connections == 1, await receiver.connections == (reconnect ? 2 : 1),
      await receiver.firstVideoTimes == (reconnect ? [0, 2000] : [0]),
      !left.isEmpty, expected == right, await receiver.videoRate == Double(rate) / 1000,
      await twitch.videoRate == Double(rate) / 1000, await twitch.audioRate == 160
    else { throw SpikeError.media }
    if reconnect {
      guard left.count - right.count == Probe.fps else { throw SpikeError.media }
      print("YouTube resumed on the next IDR at 2000 ms. Twitch remained connected.")
    }
    print("Matched", right.count, "H.264 pictures and timestamps at", rate, "bps")
    print("Twitch AAC 160 kbps + VOD, YouTube AAC 128 kbps, no Twitch BPM on YouTube")
  }
}
