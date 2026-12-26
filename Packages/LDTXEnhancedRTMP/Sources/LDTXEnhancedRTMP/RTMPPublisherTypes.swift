// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Where a publisher sends: an `rtmps` or `rtmp` ingestion URL whose single path component is
/// the RTMP application, and the stream name (key) to publish. Callers validate the URL; the
/// publisher only reads its scheme, host, port and path. Descriptions redact the stream name.
public struct RTMPDestination: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let ingestionURL: URL
  public let streamName: String

  public init(ingestionURL: URL, streamName: String) {
    self.ingestionURL = ingestionURL
    self.streamName = streamName
  }

  /// Only an `rtmp` URL is sent as plain TCP.
  var usesTLS: Bool { ingestionURL.scheme?.lowercased() != "rtmp" }

  /// The URL's port, or the scheme's default: 443 for `rtmps` and 1935 for `rtmp`.
  var port: UInt16 {
    ingestionURL.port.flatMap(UInt16.init(exactly:)) ?? (usesTLS ? 443 : 1935)
  }

  public var description: String { "RTMPDestination(<redacted>)" }
  public var debugDescription: String { description }
}

/// A media time in milliseconds, the unit of RTMP timestamps.
public struct RTMPTime: Sendable, Equatable {
  public var milliseconds: Int64

  public init(milliseconds: Int64) {
    self.milliseconds = milliseconds
  }
}

/// An H.264 video track: its parameter sets, and what `onMetaData` announces about it.
public struct RTMPVideoFormat: Sendable, Equatable {
  public var sequenceParameterSet: Data
  public var pictureParameterSet: Data
  public var nalUnitHeaderLength: Int
  public var width: Int
  public var height: Int
  public var frameRate: Double
  public var bitRate: Int

  public init(
    sequenceParameterSet: Data,
    pictureParameterSet: Data,
    nalUnitHeaderLength: Int = 4,
    width: Int = 0,
    height: Int = 0,
    frameRate: Double = 0,
    bitRate: Int = 0
  ) {
    self.sequenceParameterSet = sequenceParameterSet
    self.pictureParameterSet = pictureParameterSet
    self.nalUnitHeaderLength = nalUnitHeaderLength
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.bitRate = bitRate
  }
}

/// One H.264 access unit in AVCC form.
public struct RTMPVideoSample: Sendable, Equatable {
  public var avccData: Data
  public var presentationTime: RTMPTime
  public var decodeTime: RTMPTime
  public var isKeyFrame: Bool

  public init(
    avccData: Data,
    presentationTime: RTMPTime,
    decodeTime: RTMPTime,
    isKeyFrame: Bool
  ) {
    self.avccData = avccData
    self.presentationTime = presentationTime
    self.decodeTime = decodeTime
    self.isKeyFrame = isKeyFrame
  }
}

/// An AAC audio track: its AudioSpecificConfig, and what `onMetaData` announces about it.
public struct RTMPAudioFormat: Sendable, Equatable {
  public var audioSpecificConfig: Data
  public var sampleRate: Double
  public var channelCount: Int
  public var bitRate: Int

  public init(
    audioSpecificConfig: Data,
    sampleRate: Double = 0,
    channelCount: Int = 0,
    bitRate: Int = 0
  ) {
    self.audioSpecificConfig = audioSpecificConfig
    self.sampleRate = sampleRate
    self.channelCount = channelCount
    self.bitRate = bitRate
  }
}

/// One raw AAC frame.
public struct RTMPAudioSample: Sendable, Equatable {
  public var rawAACData: Data
  public var presentationTime: RTMPTime

  public init(rawAACData: Data, presentationTime: RTMPTime) {
    self.rawAACData = rawAACData
    self.presentationTime = presentationTime
  }
}

public enum RTMPPublisherState: Sendable, Equatable {
  case idle
  case connecting
  case publishing
  case reconnecting(attempt: Int)
  case stopped
}

/// Progress a publisher reports, without destination data.
public enum RTMPPublisherEvent: Sendable, Equatable {
  case formatDetected(String)
  case connecting
  case transportConnected
  case handshakeCompleted
  case commandCompleted(String)
  case metadataSent
  case videoSequenceHeaderSent
  case firstVideoKeyFrameSent
  case audioSequenceHeaderSent
  case firstAudioSampleSent
  case reconnecting(attempt: Int)
  /// A key frame resumed the stream after a reconnect; the samples produced while the
  /// connection was down, and until that key frame, were discarded.
  case resumed(droppedSampleCount: Int)
  case stopped
}

/// Something a publisher's owner may want to log, which events do not carry.
public enum RTMPPublisherDiagnostic: Sendable {
  /// The connection dropped within `earlyDisconnectWindow` of publishing, so the publisher
  /// stopped instead of reconnecting.
  case disconnectedRightAfterPublishing
  /// A transport error that the publisher reports as ``RTMPPublisherError/connectionFailed``.
  case transportFailure(any Error)
}

public enum RTMPPublisherError: Error, Equatable, Sendable {
  case invalidDestination
  case invalidVideoFormat
  case invalidTimestamp
  /// The phase is always a fixed command or packet name, never destination data.
  case protocolFailure(String)
  /// The server closed the connection within `earlyDisconnectWindow` of publishing.
  case closedAfterPublishing
  case connectionFailed
  case queueLimitExceeded
  case notPublishing
}

/// Reflection shows no stored values, matching the redacted description.
extension RTMPDestination: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
