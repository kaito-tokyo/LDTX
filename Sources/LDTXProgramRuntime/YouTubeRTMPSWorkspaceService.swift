// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXMP4
import LDTXYouTubeRTMPS

protocol YouTubeRTMPSPublishing: Sendable {
  func start(
    destinations: YouTubeRTMPSDestinations,
    videoFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoFormat],
    audioFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSAudioFormat]
  ) async throws
  func appendVideo(_ sample: YouTubeRTMPSVideoSample, canvas: YouTubeRTMPSCanvas) async throws
  func appendAudio(_ sample: YouTubeRTMPSAudioSample, canvas: YouTubeRTMPSCanvas) async throws
  func stop() async
}

extension YouTubeDualRTMPSPublisher: YouTubeRTMPSPublishing {}

public enum YouTubeRTMPSWorkspaceServiceError: Error, LocalizedError, Equatable {
  case stopped

  public var errorDescription: String? {
    switch self {
    case .stopped:
      "The RTMPS output service has already stopped."
    }
  }
}

/// The configured H.264 encoding of a Canvas, announced in the RTMP `onMetaData` message.
///
/// Encoded samples carry neither their encoder's bit rate nor, without durations, its frame
/// rate, so the Workspace supplies the values it configured the encoder with.
public struct YouTubeRTMPSVideoEncodingMetadata: Sendable, Equatable {
  public var frameRate: Double
  public var bitRate: Int

  public init(frameRate: Double, bitRate: Int) {
    self.frameRate = frameRate
    self.bitRate = bitRate
  }
}

/// Converts and serially delivers the configured Workspace Canvas outputs to
/// YouTube RTMPS. The service starts only after receiving H.264 and PCM
/// formats for every configured Canvas, and discards media until it publishes.
public final class YouTubeRTMPSWorkspaceService: Sendable {
  public typealias FailureHandler = @Sendable (any Error) -> Void

  // @unchecked Sendable: The `CMSampleBuffer` is only read, and is handed once to the `Core` actor
  // through the media chain.
  private struct SendableSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
  }

  private let core: Core
  private let chain: ProgramOutputMediaChain<Core>

  public convenience init(
    destinations: YouTubeDualRTMPSDestinations,
    eventHandler:
      @escaping @Sendable (
        YouTubeRTMPSCanvas, YouTubeRTMPSPublisherEvent
      ) -> Void = { _, _ in },
    failureHandler: @escaping FailureHandler
  ) {
    self.init(
      destinations: YouTubeRTMPSDestinations(destinations),
      publisher: YouTubeDualRTMPSPublisher(eventHandler: eventHandler),
      failureHandler: failureHandler)
  }

  init(
    destinations: YouTubeRTMPSDestinations,
    publisher: any YouTubeRTMPSPublishing,
    videoEncodingMetadata: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata] = [:],
    now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    failureHandler: @escaping FailureHandler
  ) {
    let core = Core(
      destinations: destinations,
      publisher: publisher,
      videoEncodingMetadata: videoEncodingMetadata,
      failureHandler: failureHandler)
    self.core = core
    chain = ProgramOutputMediaChain(
      target: core, now: now, failure: { await $0.reportFailure($1) })
  }

  convenience init(
    destinations: YouTubeDualRTMPSDestinations,
    publisher: any YouTubeRTMPSPublishing,
    failureHandler: @escaping FailureHandler
  ) {
    self.init(
      destinations: YouTubeRTMPSDestinations(destinations), publisher: publisher,
      failureHandler: failureHandler)
  }

  public convenience init(
    destinations: YouTubeRTMPSDestinations,
    videoEncodingMetadata: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata] = [:],
    eventHandler:
      @escaping @Sendable (
        YouTubeRTMPSCanvas, YouTubeRTMPSPublisherEvent
      ) -> Void = { _, _ in },
    failureHandler: @escaping FailureHandler
  ) {
    self.init(
      destinations: destinations,
      publisher: YouTubeDualRTMPSPublisher(eventHandler: eventHandler),
      videoEncodingMetadata: videoEncodingMetadata,
      failureHandler: failureHandler)
  }

  public func appendLandscapeVideo(_ sampleBuffer: CMSampleBuffer) {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    enqueueMedia { await $0.appendVideo(sample.value, canvas: .landscape) }
  }

  public func appendPortraitVideo(_ sampleBuffer: CMSampleBuffer) {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    enqueueMedia { await $0.appendVideo(sample.value, canvas: .portrait) }
  }

  public func appendLandscapeAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    enqueueMedia { await $0.appendAudio(sample.value, canvas: .landscape) }
  }

  public func appendPortraitAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    enqueueMedia { await $0.appendAudio(sample.value, canvas: .portrait) }
  }

  public func failMediaDelivery(_ error: any Error) {
    chain.fail(error)
  }

  public func finish() async -> Result<Void, any Error> {
    await chain.finish { await $0.finish() }
    return await core.result
  }

  public func waitUntilPublishing() async throws {
    try await core.waitUntilPublishing()
  }

  private func enqueueMedia(
    _ operation: @escaping @Sendable (Core) async -> Void
  ) {
    chain.enqueue(operation)
  }

  private actor Core {
    private enum Media: Sendable {
      case video(YouTubeRTMPSVideoSample, YouTubeRTMPSCanvas)
      case audio(YouTubeRTMPSAudioSample, YouTubeRTMPSCanvas)
    }

    private struct CanvasState {
      var videoFormat: YouTubeRTMPSVideoFormat?
      var audio: RTMPSAACEncoding?
    }

    private let destinations: YouTubeRTMPSDestinations
    private let publisher: any YouTubeRTMPSPublishing
    private let videoEncodingMetadata: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata]
    private let failureHandler: FailureHandler
    private var landscape = CanvasState()
    private var portrait = CanvasState()
    private var startTask: Task<Void, Never>?
    private var publishing = RTMPSPublishingState()

    init(
      destinations: YouTubeRTMPSDestinations,
      publisher: any YouTubeRTMPSPublishing,
      videoEncodingMetadata: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata],
      failureHandler: @escaping FailureHandler
    ) {
      self.destinations = destinations
      self.publisher = publisher
      self.videoEncodingMetadata = videoEncodingMetadata
      self.failureHandler = failureHandler
    }

    var result: Result<Void, any Error> { publishing.result }

    func appendVideo(_ sampleBuffer: CMSampleBuffer, canvas: YouTubeRTMPSCanvas) async {
      guard canAcceptMedia else { return }
      do {
        if videoFormat(for: canvas) == nil {
          setVideoFormat(
            try YouTubeOutputMediaSampleConverter.rtmpsVideoFormat(from: sampleBuffer),
            for: canvas)
        }
        try await deliverIfPublishing(
          .video(
            try YouTubeOutputMediaSampleConverter.rtmpsVideoSample(from: sampleBuffer), canvas))
        startIfReady()
      } catch {
        await reportFailure(error)
      }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, canvas: YouTubeRTMPSCanvas) async {
      guard canAcceptMedia else { return }
      do {
        for packet in try audioEncoding(for: canvas, sampleBuffer: sampleBuffer).encode(
          sampleBuffer)
        {
          try await deliverIfPublishing(.audio(packet, canvas))
        }
        startIfReady()
      } catch {
        await reportFailure(error)
      }
    }

    func finish() async {
      guard publishing.finish(stopped: YouTubeRTMPSWorkspaceServiceError.stopped) else { return }
      if publishing.failure == nil, publishing.isPublishing {
        do {
          for canvas in destinations.canvases {
            for packet in try state(for: canvas).audio?.finish() ?? [] {
              try await deliver(.audio(packet, canvas))
            }
          }
        } catch {
          await reportFailure(error)
        }
      }
      // Stopping also abandons a start still in progress, which then ends without a failure.
      await publisher.stop()
      await startTask?.value
    }

    private var canAcceptMedia: Bool { publishing.canAcceptMedia }

    /// The AAC bit rate of every RTMPS audio track, announced in `onMetaData`.
    static let audioBitRate = 128_000

    private func audioEncoding(
      for canvas: YouTubeRTMPSCanvas,
      sampleBuffer: CMSampleBuffer
    ) throws -> RTMPSAACEncoding {
      if let audio = state(for: canvas).audio { return audio }
      let audio = try RTMPSAACEncoding(firstSample: sampleBuffer, bitRate: Self.audioBitRate)
      switch canvas {
      case .landscape: landscape.audio = audio
      case .portrait: portrait.audio = audio
      }
      return audio
    }

    /// Starts publishing once every Canvas has its formats. The start runs apart from the
    /// media, which is discarded until it completes: queuing it would put the stream behind real
    /// time by the time the connection took.
    private func startIfReady() {
      guard !publishing.isPublishing, startTask == nil else { return }
      var videoFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoFormat] = [:]
      var audioFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSAudioFormat] = [:]
      for canvas in destinations.canvases {
        guard var videoFormat = videoFormat(for: canvas),
          let audioFormat = state(for: canvas).audio?.format
        else { return }
        // The configured encoding is authoritative; a rate derived from samples is a fallback.
        if let metadata = videoEncodingMetadata[canvas] {
          videoFormat.frameRate = metadata.frameRate
          videoFormat.bitRate = metadata.bitRate
        }
        videoFormats[canvas] = videoFormat
        audioFormats[canvas] = audioFormat
      }
      let destinations = destinations
      startTask = Task {
        do {
          try await publisher.start(
            destinations: destinations,
            videoFormats: videoFormats,
            audioFormats: audioFormats)
          _ = publishing.publish()
        } catch {
          guard !publishing.isFinished else { return }
          await reportFailure(error)
        }
      }
    }

    private func deliverIfPublishing(_ media: Media) async throws {
      guard publishing.isPublishing else { return }
      try await deliver(media)
    }

    private func deliver(_ media: Media) async throws {
      switch media {
      case .video(let sample, let canvas):
        try await publisher.appendVideo(sample, canvas: canvas)
      case .audio(let sample, let canvas):
        try await publisher.appendAudio(sample, canvas: canvas)
      }
    }

    func reportFailure(_ error: any Error) async {
      guard publishing.fail(error) else { return }
      await publisher.stop()
      failureHandler(error)
    }

    func waitUntilPublishing() async throws {
      guard try !publishing.checkPublishing(stopped: YouTubeRTMPSWorkspaceServiceError.stopped)
      else { return }
      try await withCheckedThrowingContinuation { publishing.addWaiter($0) }
    }

    private func state(for canvas: YouTubeRTMPSCanvas) -> CanvasState {
      switch canvas {
      case .landscape: landscape
      case .portrait: portrait
      }
    }

    private func videoFormat(for canvas: YouTubeRTMPSCanvas) -> YouTubeRTMPSVideoFormat? {
      state(for: canvas).videoFormat
    }

    private func setVideoFormat(
      _ format: YouTubeRTMPSVideoFormat,
      for canvas: YouTubeRTMPSCanvas
    ) {
      switch canvas {
      case .landscape: landscape.videoFormat = format
      case .portrait: portrait.videoFormat = format
      }
    }

  }
}
