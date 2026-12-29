// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
internal import LDTXEnhancedRTMP
internal import LDTXEnhancedRTMPNetwork
import OSLog

private let rtmpsLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "RTMPS")

/// How a publisher recovers from disconnects and ends a stream.
public struct RTMPSPublisherOptions: Sendable {
  /// The wait before each reconnect attempt; empty stops at the first disconnect.
  public var reconnectDelays: [Duration]
  /// Whether finishing a publishing stream sends `FCUnpublish` and `deleteStream` first.
  public var unpublishesOnFinish: Bool
  /// A disconnect this soon after publishing started ends the stream with
  /// ``RTMPSError/closedAfterPublishing`` instead of reconnecting: the server refused what was
  /// published, and reconnecting would send it again.
  public var earlyDisconnectWindow: Duration?
  /// The limit on connecting, handshaking and publishing; the connection is closed after it.
  public var establishmentTimeout: Duration
  /// The limit on sending one media message; the connection is closed after it.
  public var mediaSendTimeout: Duration

  public init(
    reconnectDelays: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2)],
    unpublishesOnFinish: Bool = false,
    earlyDisconnectWindow: Duration? = nil,
    establishmentTimeout: Duration = .seconds(15),
    mediaSendTimeout: Duration = .seconds(10)
  ) {
    self.reconnectDelays = reconnectDelays
    self.unpublishesOnFinish = unpublishesOnFinish
    self.earlyDisconnectWindow = earlyDisconnectWindow
    self.establishmentTimeout = establishmentTimeout
    self.mediaSendTimeout = mediaSendTimeout
  }

  /// The reconnect attempts after a disconnect outside the early disconnect window.
  public static let standardReconnectAttempts = 25
  /// A disconnect this soon after publishing is the server refusing the stream.
  public static let standardEarlyDisconnectWindow = Duration.seconds(10)

  /// The rule every LDTX stream follows, whichever platform it goes to: up to
  /// ``standardReconnectAttempts`` reconnects with ``exponentialBackoffDelays(attempts:initial:maximum:jitter:)``,
  /// `FCUnpublish` and `deleteStream` on finish, and a stop instead of a reconnect for a
  /// disconnect within ``standardEarlyDisconnectWindow`` of publishing.
  public static var standard: Self {
    Self(
      reconnectDelays: exponentialBackoffDelays(attempts: standardReconnectAttempts),
      unpublishesOnFinish: true,
      earlyDisconnectWindow: standardEarlyDisconnectWindow)
  }

  var publisherOptions: RTMPPublisherOptions {
    RTMPPublisherOptions(
      reconnectDelays: reconnectDelays, unpublishesOnFinish: unpublishesOnFinish,
      earlyDisconnectWindow: earlyDisconnectWindow, establishmentTimeout: establishmentTimeout,
      mediaSendTimeout: mediaSendTimeout)
  }

  /// Exponential backoff from one second, doubling to at most a minute, each delay shortened
  /// by up to a fifth at random so clients do not reconnect in step.
  public static func exponentialBackoffDelays(
    attempts: Int, initial: Duration = .seconds(1), maximum: Duration = .seconds(60),
    jitter: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
  ) -> [Duration] {
    RTMPPublisherOptions.exponentialBackoffDelays(
      attempts: attempts, initial: initial, maximum: maximum, jitter: jitter)
  }
}

/// The RTMPS publisher of YouTube and Twitch output: `RTMPPublisher` from the
/// LDTXEnhancedRTMP package over Network.framework TLS, with LDTX's value types and logging.
public actor RTMPSPublisher {
  public typealias StateHandler = @Sendable (RTMPSPublisherState) -> Void
  public typealias EventHandler = @Sendable (RTMPSPublisherEvent) -> Void

  private let publisher: RTMPPublisher

  public init(
    options: RTMPSPublisherOptions = .init(),
    stateHandler: @escaping StateHandler = { _ in },
    eventHandler: @escaping EventHandler = { _ in }
  ) {
    self.init(
      transport: NetworkRTMPTransport(),
      options: options.publisherOptions,
      stateHandler: stateHandler, eventHandler: eventHandler)
  }

  init(
    transport: any RTMPTransport,
    options: RTMPPublisherOptions,
    stateHandler: @escaping StateHandler = { _ in },
    eventHandler: @escaping EventHandler = { _ in }
  ) {
    publisher = RTMPPublisher(
      transport: transport, options: options,
      stateHandler: { stateHandler(RTMPSPublisherState($0)) },
      eventHandler: { eventHandler(RTMPSPublisherEvent($0)) },
      diagnosticHandler: Self.log)
  }

  public var state: RTMPSPublisherState {
    get async { RTMPSPublisherState(await publisher.state) }
  }

  /// Connects and publishes. `additionalVideoFormats` and `additionalAudioFormats` add
  /// Enhanced RTMP v2 multitrack H.264 and AAC tracks beside track 0, each with a distinct
  /// nonzero track ID within its media type.
  public func connect(
    to destination: RTMPSDestination,
    videoFormat: RTMPSVideoFormat,
    audioFormat: RTMPSAudioFormat,
    additionalVideoFormats: [(trackID: UInt8, format: RTMPSVideoFormat)] = [],
    additionalAudioFormats: [(trackID: UInt8, format: RTMPSAudioFormat)] = []
  ) async throws {
    try await publisherErrors {
      try await publisher.connect(
        to: RTMPDestination(
          ingestionURL: destination.ingestionURL, streamName: destination.streamName),
        videoFormat: RTMPVideoFormat(videoFormat),
        audioFormat: RTMPAudioFormat(audioFormat),
        additionalVideoFormats: additionalVideoFormats.map {
          (trackID: $0.trackID, format: RTMPVideoFormat($0.format))
        },
        additionalAudioFormats: additionalAudioFormats.map {
          (trackID: $0.trackID, format: RTMPAudioFormat($0.format))
        })
    }
  }

  /// Sends a video sample of `trackID`. Track 0 drives the stream: it sets the timestamp
  /// origin and resumes a reconnect at its key frame. Each additional track starts at its own
  /// first key frame after track 0, and its samples are dropped while track 0 waits.
  public func appendVideo(_ sample: RTMPSVideoSample, trackID: UInt8 = 0) async throws {
    try await publisherErrors {
      try await publisher.appendVideo(
        RTMPVideoSample(
          avccData: sample.avccData,
          presentationTime: RTMPTime(milliseconds: sample.presentationTime.milliseconds),
          decodeTime: RTMPTime(milliseconds: sample.decodeTime.milliseconds),
          isKeyFrame: sample.isKeyFrame),
        trackID: trackID)
    }
  }

  /// Sends an AAC frame of `trackID`; frames of an additional track are dropped until track
  /// 0's sequence start, which carries every audio track's, has been sent.
  public func appendAudio(_ sample: RTMPSAudioSample, trackID: UInt8 = 0) async throws {
    try await publisherErrors {
      try await publisher.appendAudio(
        RTMPAudioSample(
          rawAACData: sample.rawAACData,
          presentationTime: RTMPTime(milliseconds: sample.presentationTime.milliseconds)),
        trackID: trackID)
    }
  }

  public func finish() async {
    await publisher.finish()
  }

  /// Reports the package's errors as ``RTMPSError``; anything else passes through.
  private func publisherErrors(_ body: () async throws -> Void) async throws {
    do {
      try await body()
    } catch let error as RTMPPublisherError {
      throw RTMPSError(error)
    }
  }

  @Sendable private static func log(_ diagnostic: RTMPPublisherDiagnostic) {
    switch diagnostic {
    case .disconnectedRightAfterPublishing:
      rtmpsLogger.error("RTMPS disconnected right after publishing; not reconnecting")
    case .transportFailure(let error):
      rtmpsLogger.error(
        "RTMPS transport failure error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
      )
    }
  }
}

extension RTMPSError {
  init(_ error: RTMPPublisherError) {
    switch error {
    case .invalidDestination: self = .invalidDestination
    case .invalidVideoFormat: self = .invalidVideoFormat
    case .invalidTimestamp: self = .invalidTimestamp
    case .protocolFailure(let phase): self = .protocolFailure(phase)
    case .closedAfterPublishing: self = .closedAfterPublishing
    case .connectionFailed: self = .connectionFailed
    case .queueLimitExceeded: self = .queueLimitExceeded
    case .notPublishing: self = .notPublishing
    }
  }
}

extension RTMPSPublisherState {
  init(_ state: RTMPPublisherState) {
    switch state {
    case .idle: self = .idle
    case .connecting: self = .connecting
    case .publishing: self = .publishing
    case .reconnecting(let attempt): self = .reconnecting(attempt: attempt)
    case .stopped: self = .stopped
    }
  }
}

extension RTMPSPublisherEvent {
  init(_ event: RTMPPublisherEvent) {
    switch event {
    case .formatDetected(let description): self = .formatDetected(description)
    case .connecting: self = .connecting
    case .transportConnected: self = .transportConnected
    case .handshakeCompleted: self = .handshakeCompleted
    case .commandCompleted(let command): self = .commandCompleted(command)
    case .metadataSent: self = .metadataSent
    case .videoSequenceHeaderSent: self = .videoSequenceHeaderSent
    case .firstVideoKeyFrameSent: self = .firstVideoKeyFrameSent
    case .audioSequenceHeaderSent: self = .audioSequenceHeaderSent
    case .firstAudioSampleSent: self = .firstAudioSampleSent
    case .reconnecting(let attempt): self = .reconnecting(attempt: attempt)
    case .resumed(let count): self = .resumed(droppedSampleCount: count)
    case .stopped: self = .stopped
    }
  }
}

extension RTMPVideoFormat {
  init(_ format: RTMPSVideoFormat) {
    self.init(
      sequenceParameterSet: format.sequenceParameterSet,
      pictureParameterSet: format.pictureParameterSet,
      nalUnitHeaderLength: format.nalUnitHeaderLength,
      width: format.width, height: format.height, frameRate: format.frameRate,
      bitRate: format.bitRate)
  }
}

extension RTMPAudioFormat {
  init(_ format: RTMPSAudioFormat) {
    self.init(
      audioSpecificConfig: format.audioSpecificConfig, sampleRate: format.sampleRate,
      channelCount: format.channelCount, bitRate: format.bitRate)
  }
}
