// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

/// An ingest server and stream key: an `rtmps` URL on port 443, or an `rtmp` URL on any port for
/// a server that takes unencrypted RTMP, such as one on an internal network.
public struct RTMPSDestination: Sendable, Equatable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  public let ingestionURL: URL
  public let streamName: String

  public init(ingestionURL: URL, streamName: String) throws {
    let port = ingestionURL.port
    let acceptsPort =
      switch ingestionURL.scheme?.lowercased() {
      case "rtmps": port == nil || port == 443
      case "rtmp": port == nil || (1...65_535).contains(port!)
      default: false
      }
    guard acceptsPort,
      ingestionURL.host?.isEmpty == false,
      ingestionURL.path.split(separator: "/").count == 1,
      !streamName.isEmpty
    else { throw RTMPSError.invalidDestination }
    self.ingestionURL = ingestionURL
    self.streamName = streamName
  }

  /// Whether the stream and its key travel inside TLS.
  public var usesTLS: Bool { ingestionURL.scheme?.lowercased() == "rtmps" }

  public var description: String { "RTMPSDestination(<redacted>)" }
  public var debugDescription: String { description }
}

public struct RTMPSTime: Sendable, Equatable {
  public var milliseconds: Int64

  public init(milliseconds: Int64) {
    self.milliseconds = milliseconds
  }
}

public struct RTMPSVideoFormat: Sendable, Equatable {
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

public struct RTMPSVideoSample: Sendable, Equatable {
  public var avccData: Data
  public var presentationTime: RTMPSTime
  public var decodeTime: RTMPSTime
  public var isKeyFrame: Bool

  public init(
    avccData: Data,
    presentationTime: RTMPSTime,
    decodeTime: RTMPSTime,
    isKeyFrame: Bool
  ) {
    self.avccData = avccData
    self.presentationTime = presentationTime
    self.decodeTime = decodeTime
    self.isKeyFrame = isKeyFrame
  }
}

public struct RTMPSAudioFormat: Sendable, Equatable {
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

public enum RTMPSPublisherEvent: Sendable, Equatable {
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
  /// A key frame resumed the stream after a reconnect; the samples produced meanwhile were
  /// discarded.
  case resumed(droppedSampleCount: Int)
  case stopped

  public var logDescription: String {
    switch self {
    case .formatDetected(let description): "format detected: \(description)"
    case .connecting: "connecting"
    case .transportConnected: "transport connected"
    case .handshakeCompleted: "handshake completed"
    case .commandCompleted(let command): "\(command) completed"
    case .metadataSent: "metadata sent"
    case .videoSequenceHeaderSent: "video sequence header sent"
    case .firstVideoKeyFrameSent: "first video key frame sent"
    case .audioSequenceHeaderSent: "audio sequence header sent"
    case .firstAudioSampleSent: "first audio sample sent"
    case .reconnecting(let attempt): "reconnecting attempt \(attempt)"
    case .resumed(let count): "resumed after dropping \(count) samples"
    case .stopped: "stopped"
    }
  }
}

public struct RTMPSAudioSample: Sendable, Equatable {
  public var rawAACData: Data
  public var presentationTime: RTMPSTime

  public init(rawAACData: Data, presentationTime: RTMPSTime) {
    self.rawAACData = rawAACData
    self.presentationTime = presentationTime
  }
}

public enum RTMPSPublisherState: Sendable, Equatable {
  case idle
  case connecting
  case publishing
  case reconnecting(attempt: Int)
  case stopped
}

public enum RTMPSError: Error, LocalizedError, Equatable,
  PublicErrorDiagnosticDetailProviding
{
  case invalidDestination
  case invalidVideoFormat
  case invalidTimestamp
  case protocolFailure(String)
  case closedAfterPublishing
  case connectionFailed
  case queueLimitExceeded
  case notPublishing

  public var errorDescription: String? {
    switch self {
    case .invalidDestination: "The RTMPS destination is invalid."
    case .invalidVideoFormat: "The H.264 format cannot be sent over RTMPS."
    case .invalidTimestamp: "A media timestamp cannot be represented by RTMP."
    case .protocolFailure(let phase): "The RTMPS protocol failed during \(phase)."
    case .closedAfterPublishing: "The RTMPS ingest closed the connection right after publishing."
    case .connectionFailed: "The secure connection to the RTMPS ingest failed."
    case .queueLimitExceeded: "The RTMPS media queue exceeded its limit."
    case .notPublishing: "The RTMPS publisher is not connected."
    }
  }

  /// The protocol phase passed by the publisher, which is always a fixed command name.
  public var publicDiagnosticDetail: String? {
    if case .protocolFailure(let phase) = self { phase } else { nil }
  }
}

/// Reflection shows no stored values, matching the redacted description.
extension RTMPSDestination: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
