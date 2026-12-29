// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXMP4
import LDTXProgramRuntime
import LDTXRTMPS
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

    private static func route(_ mode: Ldtx_Workspace_V4_YouTubeIngestMode)
      -> WorkspaceV4YouTubeRoute
    {
      let output = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4.with {
        $0.youtubeEnabled = true
        $0.youtubeSettings = .with { $0.ingestMode = mode }
      }
      return WorkspaceV4YouTubeRoute(output: output)
    }

    @Test("LUB-1082.4: Use the current full-size Landscape rendition and count its upload twice")
    func shareCurrentLandscapeTrack() throws {
      var plan = Self.dualFormat()
      plan.videoTracks[0].bitRate = 7_100_000
      plan.videoTracks.swapAt(0, 2)
      plan.vodAudioTrack = .init(trackID: 1, bitRate: 160_000)
      var canvas = Self.canvas(1920, 1080)
      canvas.videoBitRate = 6_800_000
      let route = try Self.route(.landscapeRtmps).sharing(plan, canvas: canvas)
      #expect(route.sharedLandscape?.trackID == 0)
      #expect(route.sharedLandscape?.bitRate == 7_100_000)
      #expect(!route.encodesLandscape && !route.portrait)
      let confirmation = WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: true, recordsLandscape: true, recordsPortrait: true,
        landscapeEncoding: canvas, portraitEncoding: Self.canvas(1080, 1920), youtube: route)
      #expect(confirmation.title == "Start YouTube + Twitch Dual Format?")
      let youtube = confirmation.streams.filter { $0.destination == .youtube }
      #expect(youtube.count == 1)
      #expect(youtube.first?.sharesTwitchTrack == true)
      #expect(youtube.first?.bitRate == 7_100_000)
      #expect(confirmation.encodeCount == 5)
      #expect(confirmation.encoderPixelRate == 317_952_000)
      #expect(confirmation.uploadBitRate == 16_600_000 + 320_000 + 7_100_000 + 128_000)
      #expect(canvas.videoBitRate == 6_800_000)
    }

    @Test("LUB-1082.5: Refuse a start without a compatible Landscape track")
    func refuseIncompatibleLandscape() throws {
      let route = Self.route(.landscapeRtmps)
      let canvas = Self.canvas(1920, 1080)
      var plan = Self.dualFormat()
      for invalid in [
        Self.track(0, canvas: 1, 1920, 1080, 60, 8_000_000),
        Self.track(0, canvas: 0, 1920, 1080, 60, 5_999_999),
        Self.track(0, canvas: 0, 1920, 1080, 30, 8_000_000),
        Self.track(0, canvas: 0, 1280, 720, 60, 8_000_000),
      ] {
        plan.videoTracks[0] = invalid
        #expect(throws: WorkspaceV4YouTubeOutputError.incompatibleLandscapeTrack) {
          try route.sharing(plan, canvas: canvas)
        }
      }
      plan.videoTracks[0] = Self.track(0, canvas: 0, 1920, 1080, 60, 6_000_000)
      #expect(try route.sharing(plan, canvas: canvas).sharedLandscape?.trackID == 0)
      plan.videoTracks[0].keyFrameIntervalSeconds = 5
      #expect(throws: WorkspaceV4YouTubeOutputError.incompatibleLandscapeTrack) {
        try route.sharing(plan, canvas: canvas)
      }
      var thirty = canvas
      thirty.frameRate = 30
      plan.videoTracks[0] = Self.track(0, canvas: 0, 1920, 1080, 30, 5_000_000)
      #expect(try route.sharing(plan, canvas: thirty).sharedLandscape?.frameRate == 30)
      #expect(try Self.route(.portraitRtmps).sharing(plan, canvas: canvas).sharedLandscape == nil)
    }

    @Test("LUB-1082.6: Share both top tracks with YouTube and recording in Dual Format")
    func shareBoth() throws {
      let landscape = Self.canvas(1920, 1080)
      let portrait = Self.canvas(1080, 1920)
      let plan = Self.dualFormat()
      let route = try Self.route(.dualRtmps).sharing(plan, canvas: landscape)
        .sharingPortrait(plan, canvas: portrait)
      #expect(!route.encodesLandscape && !route.encodesPortrait)
      #expect(route.sharedPortrait?.trackID == 3)
      #expect(route.metadata(for: [:])[.portrait]?.bitRate == 5_000_000)
      let start = WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: true, recordsLandscape: true, recordsPortrait: true,
        landscapeEncoding: landscape, portraitEncoding: portrait, youtube: route)
      #expect(start.encodeCount == 5)
      #expect(start.encoderPixelRate == 317_952_000)
      #expect(start.uploadBitRate == 29_916_000)
      #expect(start.streams.suffix(4).allSatisfy { $0.sharesTwitchTrack })
      let vertical = Self.route(.portraitRtmps)
      #expect(vertical.encodesPortrait)
      var other = plan
      other.videoTracks.append(Self.track(6, canvas: 1, 1080, 1920, 60, 6_400_000))
      #expect(try vertical.sharingPortrait(other, canvas: portrait).sharedPortrait?.trackID == 6)
      for invalid in [
        Self.track(3, canvas: 1, 720, 1280, 60, 5_000_000),
        Self.track(3, canvas: 1, 1080, 1920, 30, 5_000_000),
        Self.track(3, canvas: 1, 1080, 1920, 60, 4_999_999),
      ] {
        #expect(throws: WorkspaceV4YouTubeOutputError.incompatiblePortraitTrack) {
          try vertical.sharingPortrait(Self.dualFormat(portraitTop: invalid), canvas: portrait)
        }
      }
    }

    @Test("Keep YouTube-only metadata and Portrait, and count a shared Canvas just once")
    func keepYouTubeSettings() throws {
      let portrait = Self.canvas(1080, 1920)
      let landscape = Self.canvas(1920, 1080)
      let route = Self.route(.dualRtmps)
      let metadata: [RTMPSCanvas: RTMPSVideoEncodingMetadata] = [
        .landscape: .init(frameRate: 60, bitRate: 6_800_000),
        .portrait: .init(frameRate: 60, bitRate: portrait.videoBitRate),
      ]
      #expect(route.encodesLandscape && route.portrait)
      #expect(route.metadata(for: metadata) == metadata)
      let plan = Self.dualFormat(portraitTop: Self.track(3, canvas: 1, 720, 1280, 60, 4_500_000))
      let shared = try route.sharing(plan, canvas: landscape)
      #expect(shared.metadata(for: metadata)[.landscape]?.bitRate == 7_500_000)
      #expect(shared.metadata(for: metadata)[.portrait] == metadata[.portrait])
      #expect(!shared.encodesLandscape && shared.portrait)
      let confirmation = WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: true, recordsLandscape: true, recordsPortrait: true,
        landscapeEncoding: landscape, portraitEncoding: portrait, youtube: shared)
      #expect(confirmation.encodeCount == 6)
      #expect(confirmation.youtubeAudioBitRate == 256_000)
      #expect(confirmation.streams.filter { $0.destination == .youtube }.count == 2)
      #expect(route.metadata(for: metadata)[.landscape]?.bitRate == 6_800_000)
      let off = WorkspaceV4YouTubeRoute(output: .init())
      #expect(try off.sharing(plan, canvas: landscape).sharedLandscape == nil)
      #expect(!off.encodesLandscape && !off.portrait)
    }
  }
}
