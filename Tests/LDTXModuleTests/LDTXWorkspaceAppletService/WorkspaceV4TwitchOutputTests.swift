// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXTwitchEnhancedBroadcasting
@testable import LDTXWorkspaceAppletService
import LDTXYouTubeRTMPS
import Testing

@Suite("Workspace V4 Twitch output", .tags(.easy))
struct WorkspaceV4TwitchOutputUnitTestSuite {
  private static let configuration = TwitchStreamKeyConfiguration(
    id: "twitch", name: "Main", streamKey: "live_123_abc")

  @Test("An unspecified Twitch Canvas sends Landscape to the default server")
  func unspecifiedCanvasSendsLandscape() throws {
    let destinations = try WorkspaceV4TwitchRTMPSDestinationResolver.resolve(
      output: .init(), configurations: [Self.configuration], streamKeyID: "twitch")

    expectEqual(destinations.canvases, [.landscape])
    expectEqual(destinations.landscape?.streamName, "live_123_abc")
    expectEqual(
      destinations.landscape?.ingestionURL.absoluteString,
      "rtmps://ingest.global-contribute.live-video.net/app")
  }

  @Test("A Portrait Twitch Canvas sends Portrait only")
  func portraitCanvasSendsPortrait() throws {
    var output = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    output.twitchSettings = .with { $0.canvas = .portrait }

    let destinations = try WorkspaceV4TwitchRTMPSDestinationResolver.resolve(
      output: output, configurations: [Self.configuration], streamKeyID: "twitch")

    expectEqual(destinations.canvases, [.portrait])
    expectEqual(destinations.portrait?.streamName, "live_123_abc")
  }

  @Test(
    "Enhanced Broadcasting plans Landscape, and Dual Format adds Portrait",
    arguments: [
      (Ldtx_Workspace_V4_TwitchBroadcastMode.enhancedBroadcasting, [1920]),
      (.dualFormat, [1920, 1080]),
    ])
  func enhancedBroadcastingCanvases(
    mode: Ldtx_Workspace_V4_TwitchBroadcastMode, widths: [Int]
  ) {
    let canvases = WorkspaceV4TwitchEnhancedBroadcasting.canvases(
      mode: mode, landscape: .init(width: 1920, height: 1080, frameRate: 60),
      portrait: .init(width: 1080, height: 1920, frameRate: 60))
    expectEqual(canvases.map(\.width), widths)
  }

  @Test("Saved Enhanced Broadcasting limits are sent, and unset limits stay Auto")
  func enhancedBroadcastingLimits() {
    let service = WorkspaceV4TwitchEnhancedBroadcasting(clientVersion: "1.0")
    let canvases = [TwitchClientConfigurationCanvas(width: 1920, height: 1080, frameRate: 60)]
    let limited = service.request(
      settings: .with {
        $0.maximumVideoTracks = 3
        $0.maximumAggregateBitrateKbps = 8_000
      }, streamKey: "live_123_abc", canvases: canvases)
    let automatic = service.request(settings: nil, streamKey: "live_123_abc", canvases: canvases)

    expectEqual(limited.maximumVideoTracks, 3)
    expectEqual(limited.maximumAggregateBitrateKbps, 8_000)
    expectEqual(automatic.maximumVideoTracks, nil)
    expectEqual(automatic.maximumAggregateBitrateKbps, nil)
  }

  @Test("Twitch gets its own encoder only above the Twitch bit rate limit")
  func dedicatedEncoderOnlyAboveLimit() {
    let limit = WorkspaceV4TwitchVideoEncoding.maximumVideoBitRate
    expectEqual(limit, 5_000_000)
    expectTrue(WorkspaceV4TwitchVideoEncoding.needsDedicatedEncoder(canvasVideoBitRate: 6_000_000))
    expectTrue(!WorkspaceV4TwitchVideoEncoding.needsDedicatedEncoder(canvasVideoBitRate: limit))
    expectTrue(!WorkspaceV4TwitchVideoEncoding.needsDedicatedEncoder(canvasVideoBitRate: 4_000_000))
  }

  @Test("Twitch output requires an assigned, existing stream key")
  func requiresAssignedStreamKey() {
    for streamKeyID in [nil, "missing"] {
      #expect(throws: WorkspaceV4TwitchOutputError.missingStreamKey) {
        try WorkspaceV4TwitchRTMPSDestinationResolver.resolve(
          output: .init(), configurations: [Self.configuration], streamKeyID: streamKeyID)
      }
    }
  }

  @Test("Streaming errors name the service and keep the underlying diagnostic")
  func streamingErrorsNameTheService() {
    let twitch = WorkspaceStreamingOutputError.twitch(tagging: YouTubeRTMPSError.connectionFailed)
    let youtube = WorkspaceStreamingOutputError.youtube(
      tagging: YouTubeRTMPSError.connectionFailed)

    expectEqual(
      twitch.localizedDescription, "Twitch: The secure connection to the RTMPS ingest failed.")
    expectEqual(
      youtube.localizedDescription, "YouTube: The secure connection to the RTMPS ingest failed.")
    expectEqual(PublicErrorDiagnostic(twitch).caseName, "twitch")
    expectEqual(PublicErrorDiagnostic(twitch).underlying.map(\.caseName), ["connectionFailed"])
  }

  @Test("Errors that already name their service are not tagged again")
  func serviceSpecificErrorsAreNotTaggedAgain() {
    let missing = WorkspaceStreamingOutputError.twitch(
      tagging: WorkspaceV4TwitchOutputError.missingStreamKey)
    let tagged = WorkspaceStreamingOutputError.twitch(
      tagging: WorkspaceStreamingOutputError.twitch(tagging: YouTubeRTMPSError.notPublishing))

    expectEqual(missing as? WorkspaceV4TwitchOutputError, .missingStreamKey)
    expectEqual(tagged.localizedDescription, "Twitch: The RTMPS publisher is not connected.")
  }
}
