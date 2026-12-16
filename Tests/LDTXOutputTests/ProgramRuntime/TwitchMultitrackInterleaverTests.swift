// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXProgramRuntime
import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct TwitchMultitrackInterleaverUnitTestSuite {
    @Test("LUB-1077: Release media in decode order once every stream has media waiting")
    func releaseInDecodeOrderOnceEveryStreamWaits() {
      var interleaver = TwitchMultitrackInterleaver(videoTrackIDs: [0, 1])
      interleaver.append(Self.video(trackID: 1, at: 0))
      interleaver.append(Self.video(trackID: 0, at: 0))
      interleaver.append(Self.video(trackID: 0, at: 16))
      #expect(interleaver.drainReady().isEmpty)
      interleaver.append(Self.audio(at: 0))
      interleaver.append(Self.audio(at: 21))
      let released = interleaver.drainReady()

      // Track 1 has nothing after 0, so track 0 at 16 waits for it.
      #expect(released.map(\.stream) == [-1, 0, 1])
      #expect(released.map(\.milliseconds) == [0, 0, 0])
      interleaver.append(Self.video(trackID: 1, at: 33))
      // Audio at 21 still waits: track 0 may yet deliver something before it.
      #expect(interleaver.drainReady().map(\.milliseconds) == [16])
      interleaver.append(Self.video(trackID: 0, at: 33))
      #expect(interleaver.drainReady().map(\.milliseconds) == [21])
    }

    @Test("LUB-1077: Release media a stalled stream would hold back")
    func releaseMediaAStalledStreamWouldHoldBack() {
      var interleaver = TwitchMultitrackInterleaver(
        videoTrackIDs: [0, 1], maximumSpanMilliseconds: 100)
      interleaver.append(Self.video(trackID: 0, at: 0))
      interleaver.append(Self.audio(at: 50))
      #expect(interleaver.drainReady().isEmpty)
      interleaver.append(Self.video(trackID: 0, at: 101))
      let released = interleaver.drainReady()

      #expect(released.map(\.milliseconds) == [0])
      #expect(interleaver.count == 2)
    }

    @Test("LUB-1077: The VOD audio track is a stream of its own, released after the live audio")
    func vodAudioTrackIsAStreamOfItsOwn() {
      var interleaver = TwitchMultitrackInterleaver(audioTrackIDs: [0, 1], videoTrackIDs: [0])
      interleaver.append(Self.video(trackID: 0, at: 0))
      interleaver.append(Self.audio(at: 0))
      #expect(interleaver.drainReady().isEmpty)
      interleaver.append(Self.audio(at: 0, trackID: 1))
      let released = interleaver.drainReady()

      #expect(released.map(\.stream) == [-1, -2, 0])
    }

    static func video(trackID: UInt8, at milliseconds: Int64)
      -> TwitchMultitrackInterleaver.Media
    {
      .video(
        YouTubeRTMPSVideoSample(
          avccData: Data([1]), presentationTime: .init(milliseconds: milliseconds),
          decodeTime: .init(milliseconds: milliseconds), isKeyFrame: true),
        trackID: trackID, arrival: Date())
    }

    static func audio(at milliseconds: Int64, trackID: UInt8 = 0)
      -> TwitchMultitrackInterleaver.Media
    {
      .audio(
        YouTubeRTMPSAudioSample(
          rawAACData: Data([1]), presentationTime: .init(milliseconds: milliseconds)),
        trackID: trackID)
    }
  }
}
