// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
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
}
