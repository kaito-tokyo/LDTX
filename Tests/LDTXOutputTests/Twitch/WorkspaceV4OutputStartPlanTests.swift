// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXMP4
import LDTXTwitchEnhancedBroadcasting
@testable import LDTXWorkspaceAppletService
import Testing

extension OutputTestSuite {
  @Suite
  struct WorkspaceV4OutputStartPlanUnitTestSuite {
    private static func track(
      _ id: Int, canvas: Int, _ width: Int, _ height: Int, _ frameRate: Int, _ bitRate: Int
    ) -> TwitchEnhancedBroadcastingVideoTrack {
      TwitchEnhancedBroadcastingVideoTrack(
        trackID: id, canvasIndex: canvas, width: width, height: height, frameRate: frameRate,
        bitRate: bitRate, profile: .high, keyFrameIntervalSeconds: 2)
    }

    /// The Dual Format configuration Twitch issued for an M2 Pro at 1080p60.
    private static func dualFormat(
      status: TwitchEnhancedBroadcastingStatus = .success,
      portraitTop: TwitchEnhancedBroadcastingVideoTrack = track(
        3, canvas: 1, 1080, 1920, 60, 5_000_000)
    ) -> TwitchEnhancedBroadcastingPlan {
      TwitchEnhancedBroadcastingPlan(
        configID: "config", status: status,
        ingestURL: URL(string: "rtmps://ingest.example/app")!, streamName: "name",
        videoTracks: [
          track(0, canvas: 0, 1920, 1080, 60, 7_500_000),
          track(1, canvas: 0, 1280, 720, 60, 3_500_000),
          track(2, canvas: 0, 640, 360, 30, 500_000),
          portraitTop,
          track(4, canvas: 1, 360, 640, 30, 500_000),
        ],
        audioBitRate: 160_000, audioChannels: 2)
    }

    private static func canvas(_ width: Int, _ height: Int)
      -> SegmentedMP4WriterConfiguration
    {
      SegmentedMP4WriterConfiguration(
        width: width, height: height, frameRate: 60, videoBitRate: 12_000_000)
    }

    private static func make(
      _ plan: TwitchEnhancedBroadcastingPlan, recordsLandscape: Bool = true,
      recordsPortrait: Bool = true
    ) -> OutputStartPlan {
      WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: true, recordsLandscape: recordsLandscape,
        recordsPortrait: recordsPortrait, landscapeEncoding: canvas(1920, 1080),
        portraitEncoding: canvas(1080, 1920))
    }

    @Test("LUB-1082.1: List every Twitch track and recorded Canvas")
    func listStreams() {
      let plan = Self.make(Self.dualFormat())
      expectEqual(plan.title, "Start Twitch Dual Format?")
      expectEqual(
        plan.streams.map(\.destination),
        Array(repeating: .twitch, count: 5) + [.recording, .recording])
      expectEqual(
        plan.streams.suffix(2),
        [
          .init(
            destination: .recording, isPortrait: false, width: 1920, height: 1080, frameRate: 60,
            bitRate: 7_500_000, sharesTwitchTrack: true),
          .init(
            destination: .recording, isPortrait: true, width: 1080, height: 1920, frameRate: 60,
            bitRate: 5_000_000, sharesTwitchTrack: true),
        ])
      expectEqual(plan.warning, nil)
    }

    @Test("LUB-1082.2: Total the upload and the encoder load")
    func totals() {
      let shared = Self.make(Self.dualFormat())
      // 17 Mbps of video plus 160 kbps of audio; recording adds no upload.
      expectEqual(shared.uploadBitRate, 17_160_000)
      // Recording from the Twitch tracks adds no encode.
      expectEqual(shared.encodeCount, 5)
      expectEqual(shared.encoderPixelRate, 317_952_000)
      // A 720x1280 vertical top track leaves the Portrait Canvas its own encode.
      let own = Self.make(
        Self.dualFormat(portraitTop: Self.track(3, canvas: 1, 720, 1280, 60, 4_500_000)))
      expectEqual(
        own.streams.last,
        .init(
          destination: .recording, isPortrait: true, width: 1080, height: 1920, frameRate: 60,
          bitRate: 12_000_000, sharesTwitchTrack: false))
      expectEqual(own.encodeCount, 6)
      expectEqual(
        own.encoderPixelRate, 317_952_000 - 1080 * 1920 * 60 + 720 * 1280 * 60 + 1080 * 1920 * 60)
    }

    @Test("LUB-1082.3: Carry Twitch's warning")
    func warning() {
      expectEqual(
        Self.make(Self.dualFormat(status: .warning("Driver is old."))).warning, "Driver is old.")
      // Twitch's "Click here" opens the page it links to.
      var linked = Self.dualFormat(status: .warning("Click here to review."))
      let url = URL(string: "https://help.twitch.tv/")!
      linked.statusLink = .init(text: "Click here", url: url)
      expectEqual(Self.make(linked).warningLink, .init(text: "Click here", url: url))
      linked.status = .success
      expectEqual(Self.make(linked).warningLink, nil)
      expectEqual(
        Self.make(Self.dualFormat(status: .warning(""))).warning,
        "Twitch reports that this Mac may not stream this configuration smoothly.")
    }
  }
}
