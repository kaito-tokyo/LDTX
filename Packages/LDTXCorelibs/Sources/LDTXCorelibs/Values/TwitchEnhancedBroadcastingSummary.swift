// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// What a running Twitch Enhanced Broadcasting stream sends, shown to the user while it runs.
public struct TwitchEnhancedBroadcastingSummary: Equatable, Sendable {
  public struct Track: Equatable, Sendable {
    public var isPortrait: Bool
    public var width: Int
    public var height: Int
    public var frameRate: Int
    /// Bits per second.
    public var bitRate: Int

    public init(isPortrait: Bool, width: Int, height: Int, frameRate: Int, bitRate: Int) {
      self.isPortrait = isPortrait
      self.width = width
      self.height = height
      self.frameRate = frameRate
      self.bitRate = bitRate
    }
  }

  public var tracks: [Track]
  /// The configured limits; `nil` is Auto.
  public var maximumVideoTracks: Int?
  /// Kilobits per second; `nil` is Auto.
  public var maximumAggregateBitrateKbps: Int?
  /// The bit rate of the separate VOD audio track in bits per second; `nil` when the VOD gets
  /// the live audio.
  public var vodAudioBitRate: Int?

  public init(
    tracks: [Track], maximumVideoTracks: Int?, maximumAggregateBitrateKbps: Int?,
    vodAudioBitRate: Int? = nil
  ) {
    self.tracks = tracks
    self.maximumVideoTracks = maximumVideoTracks
    self.maximumAggregateBitrateKbps = maximumAggregateBitrateKbps
    self.vodAudioBitRate = vodAudioBitRate
  }

  /// The total video bit rate in bits per second.
  public var aggregateBitRate: Int { tracks.reduce(0) { $0 + $1.bitRate } }
}
