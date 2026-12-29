// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What an output start will send and record, shown for the user to start or cancel.
public struct OutputStartPlan: Identifiable, Equatable, Sendable {
  public enum Destination: Equatable, Sendable {
    case twitch
    case youtube
    case recording
  }

  public struct Stream: Equatable, Sendable {
    public var destination: Destination
    public var isPortrait: Bool
    public var width: Int
    public var height: Int
    public var frameRate: Int
    /// Bits per second.
    public var bitRate: Int
    /// Whether the stream reuses a Twitch track's encode instead of encoding on its own.
    public var sharesTwitchTrack: Bool

    public init(
      destination: Destination, isPortrait: Bool, width: Int, height: Int, frameRate: Int,
      bitRate: Int, sharesTwitchTrack: Bool = false
    ) {
      self.destination = destination
      self.isPortrait = isPortrait
      self.width = width
      self.height = height
      self.frameRate = frameRate
      self.bitRate = bitRate
      self.sharesTwitchTrack = sharesTwitchTrack
    }
  }

  /// A link inside the warning: text that appears in it and the page it opens.
  public struct Link: Equatable, Sendable {
    public var text: String
    public var url: URL

    public init(text: String, url: URL) {
      self.text = text
      self.url = url
    }
  }

  public let id = UUID()
  public var title: String
  /// Twitch's warning about this configuration, if it gave one.
  public var warning: String?
  public var warningLink: Link?
  public var streams: [Stream]
  /// Bits per second of audio sent with the Twitch tracks.
  public var twitchAudioBitRate: Int
  /// Total audio rate across the active YouTube ingest connections.
  public var youtubeAudioBitRate: Int

  public init(
    title: String, warning: String?, warningLink: Link? = nil, streams: [Stream],
    twitchAudioBitRate: Int, youtubeAudioBitRate: Int = 0
  ) {
    self.title = title
    self.warning = warning
    self.warningLink = warningLink
    self.streams = streams
    self.twitchAudioBitRate = twitchAudioBitRate
    self.youtubeAudioBitRate = youtubeAudioBitRate
  }

  /// Each network destination uploads its own copy, including reused video.
  public var uploadBitRate: Int {
    let video = streams.filter { $0.destination != .recording }.reduce(0) { $0 + $1.bitRate }
    return video + twitchAudioBitRate + youtubeAudioBitRate
  }

  /// Twitch owns one encoder per rendition. Recording and YouTube can also share the
  /// same Canvas encoder when neither reads a Twitch rendition.
  private var encodes: [Stream] {
    var seenCanvases = Set<Bool>()
    return streams.filter { stream in
      stream.destination == .twitch
        || (!stream.sharesTwitchTrack && seenCanvases.insert(stream.isPortrait).inserted)
    }
  }

  public var encodeCount: Int { encodes.count }

  /// Pixels per second the hardware encoder has to process across all encodes.
  public var encoderPixelRate: Int {
    encodes.reduce(0) { $0 + $1.width * $1.height * $1.frameRate }
  }

}
