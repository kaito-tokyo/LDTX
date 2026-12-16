// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXMP4
import LDTXTwitchEnhancedBroadcasting
@testable import LDTXWorkspaceAppletService
import Testing

extension OutputTestSuite {
  @Suite
  struct WorkspaceV4RecordingTrackReuseUnitTestSuite {
    private static func track(
      _ id: Int, canvas: Int, _ width: Int, _ height: Int, _ frameRate: Int, _ bitRate: Int
    ) -> TwitchEnhancedBroadcastingVideoTrack {
      TwitchEnhancedBroadcastingVideoTrack(
        trackID: id, canvasIndex: canvas, width: width, height: height, frameRate: frameRate,
        bitRate: bitRate, profile: .high, keyFrameIntervalSeconds: 2)
    }

    /// The Dual Format tracks Twitch issued for an M2 Pro at 1080p60.
    private static let dualFormat = [
      track(0, canvas: 0, 1920, 1080, 60, 7_500_000),
      track(1, canvas: 0, 1280, 720, 60, 3_500_000),
      track(2, canvas: 0, 640, 360, 30, 500_000),
      track(3, canvas: 1, 1080, 1920, 60, 5_000_000),
      track(4, canvas: 1, 360, 640, 30, 500_000),
    ]

    private static func canvas(_ width: Int, _ height: Int, _ frameRate: Int)
      -> SegmentedMP4WriterConfiguration
    {
      SegmentedMP4WriterConfiguration(
        width: width, height: height, frameRate: frameRate, videoBitRate: 12_000_000)
    }

    @Test("LUB-1080.1: Reuse the track that matches the Canvas")
    func reuseMatchingTrack() {
      expectEqual(
        WorkspaceV4RecordingTrackReuse.track(
          in: Self.dualFormat, isPortrait: false, canvas: Self.canvas(1920, 1080, 60))?.trackID, 0)
      expectEqual(
        WorkspaceV4RecordingTrackReuse.track(
          in: Self.dualFormat, isPortrait: true, canvas: Self.canvas(1080, 1920, 60))?.trackID, 3)
    }

    @Test("LUB-1080.2: Encode the Canvas when no track matches")
    func noMatchingTrack() {
      // A 720x1280 vertical top track does not match a 1080x1920 Canvas.
      let tracks = Self.dualFormat.map { track in
        track.trackID == 3 ? Self.track(3, canvas: 1, 720, 1280, 60, 4_500_000) : track
      }
      expectTrue(
        WorkspaceV4RecordingTrackReuse.track(
          in: tracks, isPortrait: true, canvas: Self.canvas(1080, 1920, 60)) == nil)
      // A 30 fps Canvas does not match 60 fps tracks, and no plan has no tracks.
      expectTrue(
        WorkspaceV4RecordingTrackReuse.track(
          in: Self.dualFormat, isPortrait: false, canvas: Self.canvas(1920, 1080, 30)) == nil)
      expectTrue(
        WorkspaceV4RecordingTrackReuse.track(
          in: [], isPortrait: false, canvas: Self.canvas(1920, 1080, 60)) == nil)
    }

    @Test("LUB-1080.3: Announce the reused track's bit rate")
    func writerConfigurationUsesTrackBitRate() {
      let canvas = Self.canvas(1920, 1080, 60)
      var expected = canvas
      expected.videoBitRate = 7_500_000
      expectEqual(
        WorkspaceV4RecordingTrackReuse.writerConfiguration(
          canvas, recordingFrom: Self.dualFormat[0]), expected)
      expectEqual(
        WorkspaceV4RecordingTrackReuse.writerConfiguration(canvas, recordingFrom: nil), canvas)
    }
  }
}
