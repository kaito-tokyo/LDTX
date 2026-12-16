// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What an output start will send and record, shown for the user to start or cancel.
public struct OutputStartPlan: Identifiable, Equatable, Sendable {
  public enum Destination: Equatable, Sendable {
    case twitch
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

  public init(
    title: String, warning: String?, warningLink: Link? = nil, streams: [Stream],
    twitchAudioBitRate: Int
  ) {
    self.title = title
    self.warning = warning
    self.warningLink = warningLink
    self.streams = streams
    self.twitchAudioBitRate = twitchAudioBitRate
  }

  /// The upload in bits per second: every Twitch track plus its audio.
  public var uploadBitRate: Int {
    let video = streams.filter { $0.destination == .twitch }.reduce(0) { $0 + $1.bitRate }
    return video + twitchAudioBitRate
  }

  /// The H.264 encodes the start runs; a stream sharing a Twitch track adds none.
  public var encodeCount: Int { streams.filter { !$0.sharesTwitchTrack }.count }

  /// Pixels per second the hardware encoder has to process across all encodes.
  public var encoderPixelRate: Int {
    streams.filter { !$0.sharesTwitchTrack }
      .reduce(0) { $0 + $1.width * $1.height * $1.frameRate }
  }

}
