// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXMP4
import LDTXRTMPS
import LDTXTwitchEnhancedBroadcasting

protocol TwitchMultitrackPublishing: Sendable {
  func connect(
    to destination: RTMPSDestination,
    videoFormat: RTMPSVideoFormat,
    audioFormat: RTMPSAudioFormat,
    additionalVideoFormats: [(trackID: UInt8, format: RTMPSVideoFormat)],
    additionalAudioFormats: [(trackID: UInt8, format: RTMPSAudioFormat)]
  ) async throws
  func appendVideo(_ sample: RTMPSVideoSample, trackID: UInt8) async throws
  func appendAudio(_ sample: RTMPSAudioSample, trackID: UInt8) async throws
  func finish() async
}

extension RTMPSPublisher: TwitchMultitrackPublishing {}

/// One video track of a Twitch Enhanced Broadcasting stream, as announced in `onMetaData`.
public struct TwitchMultitrackVideoTrack: Sendable, Equatable {
  public var trackID: UInt8
  public var frameRate: Int
  public var bitRate: Int

  public init(trackID: UInt8, frameRate: Int, bitRate: Int) {
    self.trackID = trackID
    self.frameRate = frameRate
    self.bitRate = bitRate
  }
}

/// The separate AAC track of a Twitch Enhanced Broadcasting stream that carries the VOD mix.
public struct TwitchMultitrackVODAudioTrack: Sendable, Equatable {
  /// The Enhanced RTMP audio track ID; never 0, which is the live audio.
  public var trackID: UInt8
  public var bitRate: Int

  public init(trackID: UInt8, bitRate: Int) {
    precondition(trackID != 0)
    self.trackID = trackID
    self.bitRate = bitRate
  }
}

public enum TwitchMultitrackRTMPSServiceError: Error, LocalizedError, Equatable {
  case stopped
  /// Twitch closed the connection right after publishing, which it does when the tracks do
  /// not match the configuration it issued.
  case closedAfterPublishing

  public var errorDescription: String? {
    switch self {
    case .stopped:
      "The Enhanced Broadcasting output has already stopped."
    case .closedAfterPublishing:
      "Twitch closed the connection right after publishing. Start output again to get a new configuration."
    }
  }
}

/// Converts and delivers Twitch Enhanced Broadcasting media: several H.264 tracks, the live AAC
/// track and an optional VOD AAC track over one Enhanced RTMP connection.
///
/// Tracks come from separate encoders, so media is interleaved by decode time before it is
/// sent. Every key frame gets Twitch's Broadcast Performance Metrics SEI. Media is discarded
/// until the connection publishes.
public final class TwitchMultitrackRTMPSService: Sendable {
  public typealias FailureHandler = @Sendable (any Error) -> Void

  private let core: Core
  private let chain: ProgramOutputMediaChain<Core>

  public convenience init(
    plan: TwitchEnhancedBroadcastingPlan,
    eventHandler: @escaping @Sendable (RTMPSPublisherEvent) -> Void = { _ in },
    failureHandler: @escaping FailureHandler
  ) throws {
    let destination = try RTMPSDestination(
      ingestionURL: plan.ingestURL, streamName: plan.streamName)
    try self.init(
      plan: plan, destination: destination,
      publisher: Self.publisher(
        destination: destination, trackIDs: plan.videoTracks.map(\.trackID),
        eventHandler: eventHandler), failureHandler: failureHandler)
  }

  convenience init(
    plan: TwitchEnhancedBroadcastingPlan, destination: RTMPSDestination,
    publisher: any TwitchMultitrackPublishing, failureHandler: @escaping FailureHandler
  ) throws {
    guard plan.videoTracks.first?.trackID == 0,
      plan.videoTracks.allSatisfy({ UInt8(exactly: $0.trackID) != nil }),
      Set(plan.videoTracks.map(\.trackID)).count == plan.videoTracks.count
    else { throw TwitchEnhancedBroadcastingPlanError.noVideoTracks }
    let vod = try plan.vodAudioTrack.map { track in
      guard let id = UInt8(exactly: track.trackID), id != 0 else {
        throw TwitchEnhancedBroadcastingPlanError.unsupportedAudio
      }
      return TwitchMultitrackVODAudioTrack(trackID: id, bitRate: track.bitRate)
    }
    self.init(
      destination: destination,
      videoTracks: plan.videoTracks.map {
        TwitchMultitrackVideoTrack(
          trackID: UInt8($0.trackID), frameRate: $0.frameRate, bitRate: $0.bitRate)
      },
      audioBitRate: plan.audioBitRate, vodAudioTrack: vod, publisher: publisher,
      failureHandler: failureHandler)
  }

  private static func publisher(
    destination: RTMPSDestination, trackIDs: [Int],
    eventHandler: @escaping @Sendable (RTMPSPublisherEvent) -> Void
  ) -> RTMPSPublisher {
    #if LDTX_TWITCH_KEY_QUERY_AUDIT
      RTMPSPublisher(
        auditingTwitch: destination, trackIDs: Set(trackIDs.compactMap(UInt8.init(exactly:))),
        eventHandler: eventHandler)
    #else
      RTMPSPublisher(options: .standard, eventHandler: eventHandler)
    #endif
  }

  public convenience init(
    destination: RTMPSDestination,
    videoTracks: [TwitchMultitrackVideoTrack],
    audioBitRate: Int,
    vodAudioTrack: TwitchMultitrackVODAudioTrack? = nil,
    eventHandler: @escaping @Sendable (RTMPSPublisherEvent) -> Void = { _ in },
    failureHandler: @escaping FailureHandler
  ) {
    let publisher = Self.publisher(
      destination: destination, trackIDs: videoTracks.map { Int($0.trackID) },
      eventHandler: eventHandler)
    self.init(
      destination: destination, videoTracks: videoTracks, audioBitRate: audioBitRate,
      vodAudioTrack: vodAudioTrack, publisher: publisher, failureHandler: failureHandler)
  }

  init(
    destination: RTMPSDestination,
    videoTracks: [TwitchMultitrackVideoTrack],
    audioBitRate: Int,
    vodAudioTrack: TwitchMultitrackVODAudioTrack? = nil,
    publisher: any TwitchMultitrackPublishing,
    now: @escaping @Sendable () -> Date = { Date() },
    clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    failureHandler: @escaping FailureHandler
  ) {
    precondition(videoTracks.first?.trackID == 0)
    let core = Core(
      destination: destination, videoTracks: videoTracks, audioBitRate: audioBitRate,
      vodAudioTrack: vodAudioTrack, publisher: publisher, now: now,
      failureHandler: failureHandler)
    self.core = core
    chain = ProgramOutputMediaChain(
      target: core, now: clock, failure: { await $0.reportFailure($1) })
  }

  public func appendVideo(_ sampleBuffer: CMSampleBuffer, trackID: UInt8) {
    let sample = SampleBufferHandoff(value: sampleBuffer)
    let arrival = Date()
    enqueueMedia { await $0.appendVideo(sample.value, trackID: trackID, arrival: arrival) }
  }

  public func appendAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let sample = SampleBufferHandoff(value: sampleBuffer)
    enqueueMedia { await $0.appendAudio(sample.value, track: .live) }
  }

  /// Appends the VOD mix; ignored without a VOD audio track.
  public func appendVODAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let sample = SampleBufferHandoff(value: sampleBuffer)
    enqueueMedia { await $0.appendAudio(sample.value, track: .vod) }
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

  private func enqueueMedia(_ operation: @escaping @Sendable (Core) async -> Void) {
    chain.enqueue(operation)
  }

  actor Core {
    enum AudioTrack { case live, vod }

    /// One AAC encoder and the track it feeds.
    private struct AudioEncoding {
      let trackID: UInt8
      let aac: RTMPSAACEncoding
      var format: RTMPSAudioFormat { aac.format }
    }

    var interleaver: TwitchMultitrackInterleaver
    private let destination: RTMPSDestination
    private let videoTracks: [TwitchMultitrackVideoTrack]
    private let audioBitRate: Int
    private let vodAudioTrack: TwitchMultitrackVODAudioTrack?
    private let publisher: any TwitchMultitrackPublishing
    private let now: @Sendable () -> Date
    private let failureHandler: FailureHandler
    private var videoFormats: [UInt8: RTMPSVideoFormat] = [:]
    private var liveAudio: AudioEncoding?
    private var vodAudio: AudioEncoding?
    private var metrics = TwitchBroadcastPerformanceMetricsTracker()
    private var inputCounts: [UInt8: UInt32] = [:]
    private var outputCounts: [UInt8: UInt32] = [:]
    private var startTask: Task<Void, Never>?
    private var publishing = RTMPSPublishingState()

    init(
      destination: RTMPSDestination,
      videoTracks: [TwitchMultitrackVideoTrack],
      audioBitRate: Int,
      vodAudioTrack: TwitchMultitrackVODAudioTrack?,
      publisher: any TwitchMultitrackPublishing,
      now: @escaping @Sendable () -> Date,
      failureHandler: @escaping FailureHandler
    ) {
      self.destination = destination
      self.videoTracks = videoTracks
      self.audioBitRate = audioBitRate
      self.vodAudioTrack = vodAudioTrack
      self.publisher = publisher
      self.now = now
      self.failureHandler = failureHandler
      interleaver = TwitchMultitrackInterleaver(
        audioTrackIDs: [0] + (vodAudioTrack.map { [$0.trackID] } ?? []),
        videoTrackIDs: videoTracks.map(\.trackID))
    }

    var result: Result<Void, any Error> { publishing.result }

    private var canAcceptMedia: Bool { publishing.canAcceptMedia }

    func appendVideo(_ sampleBuffer: CMSampleBuffer, trackID: UInt8, arrival: Date) async {
      guard canAcceptMedia, videoTracks.contains(where: { $0.trackID == trackID }) else { return }
      do {
        if videoFormats[trackID] == nil {
          videoFormats[trackID] = try YouTubeOutputMediaSampleConverter.rtmpsVideoFormat(
            from: sampleBuffer)
        }
        let sample = try YouTubeOutputMediaSampleConverter.rtmpsVideoSample(from: sampleBuffer)
        inputCounts[trackID, default: 0] &+= 1
        try await enqueue(.video(sample, trackID: trackID, arrival: arrival))
      } catch {
        await reportFailure(error)
      }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, track: AudioTrack) async {
      guard canAcceptMedia else { return }
      do {
        guard let encoding = try audioEncoding(for: sampleBuffer, track: track) else { return }
        for packet in try encoding.aac.encode(sampleBuffer) {
          try await enqueue(.audio(packet, trackID: encoding.trackID))
        }
      } catch {
        await reportFailure(error)
      }
    }

    func finish() async {
      guard publishing.finish(stopped: TwitchMultitrackRTMPSServiceError.stopped) else { return }
      if publishing.failure == nil, publishing.isPublishing {
        do {
          for encoding in [liveAudio, vodAudio].compactMap({ $0 }) {
            for packet in try encoding.aac.finish() {
              interleaver.append(.audio(packet, trackID: encoding.trackID))
            }
          }
          for media in interleaver.drainAll() { try await deliver(media) }
        } catch {
          await reportFailure(error)
        }
      }
      // Finishing also abandons a connect still in progress, which then ends without a failure.
      await publisher.finish()
      await startTask?.value
    }

    /// The track's encoder, created at its first sample; `nil` for VOD audio without a VOD
    /// track.
    private func audioEncoding(for sampleBuffer: CMSampleBuffer, track: AudioTrack) throws
      -> AudioEncoding?
    {
      switch track {
      case .live:
        if let liveAudio { return liveAudio }
        let encoding = try makeAudioEncoding(
          for: sampleBuffer, trackID: 0, bitRate: audioBitRate)
        liveAudio = encoding
        return encoding
      case .vod:
        guard let vodAudioTrack else { return nil }
        if let vodAudio { return vodAudio }
        let encoding = try makeAudioEncoding(
          for: sampleBuffer, trackID: vodAudioTrack.trackID, bitRate: vodAudioTrack.bitRate)
        vodAudio = encoding
        return encoding
      }
    }

    private func makeAudioEncoding(
      for sampleBuffer: CMSampleBuffer, trackID: UInt8, bitRate: Int
    ) throws -> AudioEncoding {
      AudioEncoding(
        trackID: trackID, aac: try RTMPSAACEncoding(firstSample: sampleBuffer, bitRate: bitRate))
    }

    /// Media before the connection publishes is discarded: queuing it would put the stream
    /// behind real time by the time the connection took.
    private func enqueue(_ media: TwitchMultitrackInterleaver.Media) async throws {
      guard publishing.isPublishing else {
        startIfReady()
        return
      }
      interleaver.append(media)
      for ready in interleaver.drainReady() { try await deliver(ready) }
    }

    /// Connects once every track has its format, apart from the media.
    private func startIfReady() {
      guard !publishing.isPublishing, startTask == nil, let audioFormat = liveAudio?.format,
        let primary = videoTracks.first, var primaryFormat = videoFormats[primary.trackID]
      else { return }
      // Every announced track sends its sequence header first, so the VOD track waits for its
      // first sample like the video tracks.
      var additionalAudio: [(trackID: UInt8, format: RTMPSAudioFormat)] = []
      if vodAudioTrack != nil {
        guard let vodAudio else { return }
        additionalAudio.append((vodAudio.trackID, vodAudio.format))
      }
      var additional: [(trackID: UInt8, format: RTMPSVideoFormat)] = []
      for track in videoTracks.dropFirst() {
        guard var format = videoFormats[track.trackID] else { return }
        format.frameRate = Double(track.frameRate)
        format.bitRate = track.bitRate
        additional.append((track.trackID, format))
      }
      primaryFormat.frameRate = Double(primary.frameRate)
      primaryFormat.bitRate = primary.bitRate
      let destination = destination
      startTask = Task {
        do {
          try await publisher.connect(
            to: destination, videoFormat: primaryFormat, audioFormat: audioFormat,
            additionalVideoFormats: additional, additionalAudioFormats: additionalAudio)
          _ = publishing.publish()
        } catch {
          guard !publishing.isFinished else { return }
          await reportFailure(Self.mapped(error))
        }
      }
    }

    private func deliver(_ media: TwitchMultitrackInterleaver.Media) async throws {
      do {
        switch media {
        case .video(var sample, let trackID, let arrival):
          if sample.isKeyFrame {
            let primaryID = videoTracks[0].trackID
            let sei = metrics.seiNALUnits(
              trackID: Int(trackID),
              timestamps: [(.frameEncodeRequestComplete, arrival)],
              packetInterleaveRequest: now(),
              session: .init(
                rendered: inputCounts[primaryID] ?? 0,
                output: outputCounts.values.reduce(0, &+)),
              rendition: .init(
                input: inputCounts[trackID] ?? 0,
                skipped: (inputCounts[trackID] ?? 0) &- (outputCounts[trackID] ?? 0) &- 1,
                output: outputCounts[trackID] ?? 0))
            guard let length = videoFormats[trackID]?.nalUnitHeaderLength,
              let tagged = TwitchBroadcastPerformanceMetrics.inserting(
                sei, into: sample.avccData, nalUnitHeaderLength: length)
            else { throw RTMPSError.invalidVideoFormat }
            sample.avccData = tagged
          }
          try await publisher.appendVideo(sample, trackID: trackID)
          outputCounts[trackID, default: 0] &+= 1
        case .audio(let sample, let trackID):
          try await publisher.appendAudio(sample, trackID: trackID)
        }
      } catch {
        throw Self.mapped(error)
      }
    }

    private static func mapped(_ error: any Error) -> any Error {
      error as? RTMPSError == .closedAfterPublishing
        ? TwitchMultitrackRTMPSServiceError.closedAfterPublishing : error
    }

    func reportFailure(_ error: any Error) async {
      guard publishing.fail(error) else { return }
      interleaver.removeAll()
      await publisher.finish()
      failureHandler(error)
    }

    func waitUntilPublishing() async throws {
      guard try !publishing.checkPublishing(stopped: TwitchMultitrackRTMPSServiceError.stopped)
      else { return }
      try await withCheckedThrowingContinuation { publishing.addWaiter($0) }
    }
  }
}

/// Orders media from several encoders by decode time.
///
/// Each stream delivers in decode order, so the earliest waiting item is released once every
/// other stream has media waiting or has already released media at least as late: nothing
/// earlier can still arrive. It is also released once the waiting media spans more than
/// `maximumSpanMilliseconds`, so a stalled stream cannot hold the others back. Ties go to audio
/// tracks in ID order, then to video tracks in ID order, so track 0's key frame precedes the
/// other tracks' key frames at the same time.
struct TwitchMultitrackInterleaver {
  enum Media: Sendable {
    case video(RTMPSVideoSample, trackID: UInt8, arrival: Date)
    case audio(RTMPSAudioSample, trackID: UInt8)

    var milliseconds: Int64 {
      switch self {
      case .video(let sample, _, _): sample.decodeTime.milliseconds
      case .audio(let sample, _): sample.presentationTime.milliseconds
      }
    }

    /// Audio track N is -1 - N, video its track ID.
    var stream: Int {
      switch self {
      case .video(_, let trackID, _): Int(trackID)
      case .audio(_, let trackID): -1 - Int(trackID)
      }
    }
  }

  private let streams: [Int]
  /// Each stream's position in `streams`, which breaks ties.
  private let rank: [Int: Int]
  private let maximumSpanMilliseconds: Int64
  private var pending: [Int: [Media]] = [:]
  private var lastReleased: [Int: Int64] = [:]

  init(
    audioTrackIDs: [UInt8] = [0], videoTrackIDs: [UInt8], maximumSpanMilliseconds: Int64 = 500
  ) {
    streams = audioTrackIDs.map { -1 - Int($0) } + videoTrackIDs.map(Int.init)
    rank = Dictionary(uniqueKeysWithValues: streams.enumerated().map { ($1, $0) })
    self.maximumSpanMilliseconds = maximumSpanMilliseconds
  }

  var count: Int { pending.values.reduce(0) { $0 + $1.count } }

  mutating func append(_ media: Media) {
    pending[media.stream, default: []].append(media)
  }

  mutating func drainReady() -> [Media] {
    var ready: [Media] = []
    while let next = nextStream() {
      let oldest = pending[next]![0].milliseconds
      let nothingEarlierCanArrive = streams.allSatisfy {
        !(pending[$0]?.isEmpty ?? true) || (lastReleased[$0] ?? .min) >= oldest
      }
      let newest = pending.values.compactMap { $0.last?.milliseconds }.max() ?? 0
      guard nothingEarlierCanArrive || newest - oldest > maximumSpanMilliseconds else { break }
      ready.append(release(next))
    }
    return ready
  }

  mutating func drainAll() -> [Media] {
    var all: [Media] = []
    while let next = nextStream() { all.append(release(next)) }
    return all
  }

  private mutating func release(_ stream: Int) -> Media {
    let media = pending[stream]!.removeFirst()
    lastReleased[stream] = media.milliseconds
    return media
  }

  mutating func removeAll() { pending.removeAll() }

  /// The stream whose first waiting item is earliest, ties broken by stream order.
  private func nextStream() -> Int? {
    streams.filter { !(pending[$0]?.isEmpty ?? true) }
      .min {
        (pending[$0]![0].milliseconds, rank[$0]!) < (pending[$1]![0].milliseconds, rank[$1]!)
      }
  }
}
