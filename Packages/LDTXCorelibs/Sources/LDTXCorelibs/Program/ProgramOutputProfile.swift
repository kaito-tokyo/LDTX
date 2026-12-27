// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// The complete contract for an output that can be streamed or recorded by LDTX.
public struct ProgramOutputProfile: Equatable, Sendable {
  public let id: String
  public let width: Int
  public let height: Int
  public let frameRate: Int
  public let videoBitRate: Int
  public let audioSampleRate: Int
  public let audioChannelCount: Int
  public let audioBitRate: Int
  public let targetSegmentDurationSeconds: Int

  public init(
    id: String, width: Int, height: Int, frameRate: Int, videoBitRate: Int,
    audioSampleRate: Int, audioChannelCount: Int, audioBitRate: Int,
    targetSegmentDurationSeconds: Int
  ) {
    self.id = id
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.videoBitRate = videoBitRate
    self.audioSampleRate = audioSampleRate
    self.audioChannelCount = audioChannelCount
    self.audioBitRate = audioBitRate
    self.targetSegmentDurationSeconds = targetSegmentDurationSeconds
  }

  /// The video bit rate of a 1080p60 Canvas that has no configured one. This is the rate YouTube
  /// recommends for H.264 live ingestion at 1080p60; its minimum is 6 Mbps.
  public static let default1080p60VideoBitRate = 17_000_000

  public static let sdr1080p60 = Self(
    id: "sdr-1080p60",
    width: 1_920,
    height: 1_080,
    frameRate: 60,
    videoBitRate: default1080p60VideoBitRate,
    audioSampleRate: 48_000,
    audioChannelCount: 2,
    audioBitRate: 128_000,
    targetSegmentDurationSeconds: 2
  )

  public static let sdrPortrait1080p60 = Self(
    id: "sdr-portrait-1080p60",
    width: 1_080,
    height: 1_920,
    frameRate: 60,
    videoBitRate: default1080p60VideoBitRate,
    audioSampleRate: 48_000,
    audioChannelCount: 2,
    audioBitRate: 128_000,
    targetSegmentDurationSeconds: 2
  )

  public func withVideoBitRate(_ videoBitRate: Int) -> Self {
    Self(
      id: id, width: width, height: height, frameRate: frameRate,
      videoBitRate: videoBitRate, audioSampleRate: audioSampleRate,
      audioChannelCount: audioChannelCount, audioBitRate: audioBitRate,
      targetSegmentDurationSeconds: targetSegmentDurationSeconds)
  }

}
