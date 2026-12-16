// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
internal import LDTXEnhancedRTMPFormat
import OSLog

private let rtmpsLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "YouTubeRTMPS")

private actor EstablishmentRace {
  private enum Outcome: Equatable { case pending, established, timedOut }
  private var outcome = Outcome.pending

  func complete() -> Bool {
    guard outcome == .pending else { return false }
    outcome = .established
    return true
  }

  func expire() -> Bool {
    guard outcome == .pending else { return false }
    outcome = .timedOut
    return true
  }
}

/// How a publisher recovers from disconnects and ends a stream.
public struct YouTubeRTMPSPublisherOptions: Sendable {
  /// The wait before each reconnect attempt; empty stops at the first disconnect.
  public var reconnectDelays: [Duration]
  /// Whether finishing a publishing stream sends `FCUnpublish` and `deleteStream` first.
  public var unpublishesOnFinish: Bool
  /// A disconnect this soon after publishing started ends the stream with
  /// ``YouTubeRTMPSError/protocolFailure(_:)`` for `publish` instead of reconnecting: the
  /// server refused what was published, and reconnecting would send it again.
  public var earlyDisconnectWindow: Duration?

  public init(
    reconnectDelays: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2)],
    unpublishesOnFinish: Bool = false,
    earlyDisconnectWindow: Duration? = nil
  ) {
    self.reconnectDelays = reconnectDelays
    self.unpublishesOnFinish = unpublishesOnFinish
    self.earlyDisconnectWindow = earlyDisconnectWindow
  }

  /// Exponential backoff from one second, doubling to at most a minute, each delay shortened
  /// by up to a fifth at random so clients do not reconnect in step.
  public static func exponentialBackoffDelays(
    attempts: Int, initial: Duration = .seconds(1), maximum: Duration = .seconds(60),
    jitter: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }
  ) -> [Duration] {
    var delay = initial
    return (0..<max(attempts, 0)).map { _ in
      defer { delay = min(delay * 2, maximum) }
      return delay * jitter(0.8...1.0)
    }
  }
}

public actor YouTubeRTMPSPublisher {
  public typealias StateHandler = @Sendable (YouTubeRTMPSPublisherState) -> Void
  public typealias EventHandler = @Sendable (YouTubeRTMPSPublisherEvent) -> Void

  public private(set) var state: YouTubeRTMPSPublisherState = .idle
  private let transport: any RTMPTransport
  private let stateHandler: StateHandler
  private let eventHandler: EventHandler
  private var chunkEncoder = RTMPChunkEncoder(chunkSize: 4_096)
  private var chunkDecoder = RTMPChunkDecoder()
  private var destination: YouTubeRTMPSDestination?
  private var videoFormat: YouTubeRTMPSVideoFormat?
  /// Enhanced RTMP multitrack video tracks after track 0, by track ID.
  private var additionalVideoFormats: [(trackID: UInt8, format: YouTubeRTMPSVideoFormat)] = []
  /// Additional tracks that wait for a key frame after their sequence start.
  private var additionalTracksAwaitingKeyFrame: Set<UInt8> = []
  private var audioFormat: YouTubeRTMPSAudioFormat?
  private var sentVideoHeader = false
  private var sentAudioHeader = false
  private var sentMetadata = false
  private var sentFirstVideoKeyFrame = false
  private var sentFirstAudioSample = false
  private var timestampOriginMilliseconds: Int64?
  private var bytesReceived: UInt32 = 0
  private var lastAcknowledgedSequence: UInt32 = 0
  private var acknowledgementWindow: UInt32 = 2_500_000
  private var messageStreamID: UInt32 = 0
  private var controlTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, any Error>?
  private var reconnectTaskGeneration: UInt64?
  private var finishTask: Task<Void, Never>?
  private var mediaWriteGeneration: UInt64?
  private var establishmentDeadlineTask: Task<Void, Never>?
  private var establishmentDeadlineGeneration: UInt64?
  private var mediaDeadlineTask: Task<Void, Never>?
  private var mediaDeadlineConnection: UInt64?
  private var awaitingReconnectKeyFrame = false
  private var keyFrameCommitInProgress = false
  private var sessionGeneration: UInt64 = 0
  private var connectionGeneration: UInt64 = 0
  private let reconnectDelays: [Duration]
  private let unpublishesOnFinish: Bool
  private let earlyDisconnectWindow: Duration?
  private var publishStartedAt: ContinuousClock.Instant?
  /// Why the stream stopped on its own, reported to later appends.
  private var terminalFailure: YouTubeRTMPSError?
  private let establishmentTimeout: Duration
  private let mediaSendTimeout: Duration

  public init(
    options: YouTubeRTMPSPublisherOptions = .init(),
    stateHandler: @escaping StateHandler = { _ in },
    eventHandler: @escaping EventHandler = { _ in }
  ) {
    transport = NetworkRTMPTransport()
    self.stateHandler = stateHandler
    self.eventHandler = eventHandler
    reconnectDelays = options.reconnectDelays
    unpublishesOnFinish = options.unpublishesOnFinish
    earlyDisconnectWindow = options.earlyDisconnectWindow
    establishmentTimeout = .seconds(15)
    mediaSendTimeout = .seconds(10)
  }

  init(
    transport: any RTMPTransport,
    reconnectDelays: [Duration] = [],
    unpublishesOnFinish: Bool = false,
    earlyDisconnectWindow: Duration? = nil,
    establishmentTimeout: Duration = .seconds(15),
    mediaSendTimeout: Duration = .seconds(10),
    stateHandler: @escaping StateHandler = { _ in },
    eventHandler: @escaping EventHandler = { _ in }
  ) {
    self.transport = transport
    self.stateHandler = stateHandler
    self.eventHandler = eventHandler
    self.reconnectDelays = reconnectDelays
    self.unpublishesOnFinish = unpublishesOnFinish
    self.earlyDisconnectWindow = earlyDisconnectWindow
    self.establishmentTimeout = establishmentTimeout
    self.mediaSendTimeout = mediaSendTimeout
  }

  /// Connects and publishes. `additionalVideoFormats` adds Enhanced RTMP v2 multitrack H.264
  /// tracks after track 0, each with a distinct nonzero track ID.
  public func connect(
    to destination: YouTubeRTMPSDestination,
    videoFormat: YouTubeRTMPSVideoFormat,
    audioFormat: YouTubeRTMPSAudioFormat,
    additionalVideoFormats: [(trackID: UInt8, format: YouTubeRTMPSVideoFormat)] = []
  ) async throws {
    guard finishTask == nil, state == .idle || state == .stopped else {
      throw YouTubeRTMPSError.protocolFailure("start")
    }
    try Self.validate(videoFormat: videoFormat, audioFormat: audioFormat)
    let trackIDs = additionalVideoFormats.map(\.trackID)
    guard !trackIDs.contains(0), Set(trackIDs).count == trackIDs.count else {
      throw YouTubeRTMPSError.invalidVideoFormat
    }
    for additional in additionalVideoFormats {
      try Self.validate(videoFormat: additional.format, audioFormat: audioFormat)
    }
    eventHandler(.formatDetected(Self.formatDescription(video: videoFormat, audio: audioFormat)))
    terminalFailure = nil
    self.destination = destination
    sessionGeneration &+= 1
    connectionGeneration &+= 1
    let generation = sessionGeneration
    self.videoFormat = videoFormat
    self.additionalVideoFormats = additionalVideoFormats
    additionalTracksAwaitingKeyFrame = Set(trackIDs)
    self.audioFormat = audioFormat
    sentVideoHeader = false
    sentAudioHeader = false
    sentMetadata = false
    sentFirstVideoKeyFrame = false
    sentFirstAudioSample = false
    timestampOriginMilliseconds = nil
    awaitingReconnectKeyFrame = true
    keyFrameCommitInProgress = false
    setState(.connecting)
    eventHandler(.connecting)
    do {
      try await establishWithDeadline(destination, generation: generation)
      guard sessionGeneration == generation, state == .connecting else {
        throw YouTubeRTMPSError.notPublishing
      }
      setState(.publishing)
      publishStartedAt = .now
      startControlReader()
    } catch {
      if sessionGeneration == generation {
        await transport.close()
        if sessionGeneration == generation {
          clearSession()
          setState(.stopped)
        }
      }
      throw sanitized(error)
    }
  }

  /// Sends a video sample of `trackID`. Track 0 drives the stream: it sets the timestamp
  /// origin and resumes a reconnect at its key frame. Each additional track starts at its own
  /// first key frame after track 0, and its samples are dropped while track 0 waits.
  public func appendVideo(_ sample: YouTubeRTMPSVideoSample, trackID: UInt8 = 0) async throws {
    guard sample.presentationTime.milliseconds >= 0, sample.decodeTime.milliseconds >= 0 else {
      throw YouTubeRTMPSError.invalidTimestamp
    }
    if let terminalFailure { throw terminalFailure }
    if trackID != 0 {
      try await appendAdditionalVideo(sample, trackID: trackID)
      return
    }
    let appendGeneration = sessionGeneration
    let appendConnection = connectionGeneration
    var resumesReconnect = false
    if case .reconnecting = state {
      guard sample.isKeyFrame else { return }
      guard !keyFrameCommitInProgress else { return }
      keyFrameCommitInProgress = true
      resumesReconnect = true
      try await reconnectOnce()
      guard sessionGeneration == appendGeneration,
        connectionGeneration == appendConnection
      else {
        throw YouTubeRTMPSError.notPublishing
      }
    } else if awaitingReconnectKeyFrame {
      guard sample.isKeyFrame, !keyFrameCommitInProgress else { return }
      keyFrameCommitInProgress = true
      resumesReconnect = true
    }
    defer {
      if resumesReconnect, awaitingReconnectKeyFrame { keyFrameCommitInProgress = false }
    }
    guard state == .publishing, let videoFormat else { throw YouTubeRTMPSError.notPublishing }
    let generation = sessionGeneration
    let connection = appendConnection
    if timestampOriginMilliseconds == nil {
      guard sample.isKeyFrame else { return }
      timestampOriginMilliseconds = sample.decodeTime.milliseconds
    }
    guard let timestampOriginMilliseconds else { return }
    let normalizedSample = try normalized(sample, origin: timestampOriginMilliseconds)
    if !sentMetadata, let audioFormat {
      do {
        try await send(
          YouTubeRTMPSPackets.metadata(videoFormat: videoFormat, audioFormat: audioFormat))
      } catch {
        let failure = sanitized(error)
        if failure != .connectionFailed { throw failure }
        try await beginReconnect(generation: generation, connection: connection)
        return
      }
      guard sessionGeneration == generation, connectionGeneration == connection,
        state == .publishing
      else { return }
      sentMetadata = true
      eventHandler(.metadataSent)
    }
    if !sentVideoHeader {
      let headers =
        [try YouTubeRTMPSPackets.avcSequenceHeader(videoFormat)]
        + (try additionalVideoFormats.map {
          try YouTubeRTMPSPackets.multitrackAVCSequenceStart($0.format, trackID: $0.trackID)
        })
      do {
        for header in headers { try await send(header) }
      } catch {
        let failure = sanitized(error)
        if failure != .connectionFailed { throw failure }
        try await beginReconnect(generation: generation, connection: connection)
        return
      }
      guard sessionGeneration == generation, connectionGeneration == connection,
        state == .publishing
      else { return }
      sentVideoHeader = true
      eventHandler(.videoSequenceHeaderSent)
    }
    if !sentAudioHeader, let audioFormat {
      let header = try YouTubeRTMPSPackets.aacSequenceHeader(audioFormat)
      do {
        try await send(header)
      } catch {
        let failure = sanitized(error)
        if failure != .connectionFailed { throw failure }
        try await beginReconnect(generation: generation, connection: connection)
        return
      }
      guard sessionGeneration == generation, connectionGeneration == connection,
        state == .publishing
      else { return }
      sentAudioHeader = true
      eventHandler(.audioSequenceHeaderSent)
    }
    let packet = try YouTubeRTMPSPackets.video(normalizedSample)
    do {
      try await send(packet)
    } catch {
      let failure = sanitized(error)
      if failure != .connectionFailed { throw failure }
      try await beginReconnect(generation: generation, connection: connection)
      return
    }
    if resumesReconnect, sessionGeneration == generation,
      connectionGeneration == connection, state == .publishing
    {
      awaitingReconnectKeyFrame = false
      keyFrameCommitInProgress = false
    }
    if sample.isKeyFrame, !sentFirstVideoKeyFrame {
      sentFirstVideoKeyFrame = true
      eventHandler(.firstVideoKeyFrameSent)
    }
  }

  public func appendAudio(_ sample: YouTubeRTMPSAudioSample) async throws {
    if let terminalFailure { throw terminalFailure }
    if case .reconnecting = state { return }
    if awaitingReconnectKeyFrame { return }
    guard state == .publishing, let audioFormat else { throw YouTubeRTMPSError.notPublishing }
    guard let timestampOriginMilliseconds,
      sample.presentationTime.milliseconds >= timestampOriginMilliseconds
    else { return }
    let normalizedSample = YouTubeRTMPSAudioSample(
      rawAACData: sample.rawAACData,
      presentationTime: .init(
        milliseconds: sample.presentationTime.milliseconds - timestampOriginMilliseconds))
    let generation = sessionGeneration
    let connection = connectionGeneration
    if !sentAudioHeader {
      let header = try YouTubeRTMPSPackets.aacSequenceHeader(audioFormat)
      do {
        try await send(header)
      } catch {
        let failure = sanitized(error)
        if failure != .connectionFailed { throw failure }
        try await beginReconnect(generation: generation, connection: connection)
        return
      }
      guard sessionGeneration == generation, connectionGeneration == connection,
        state == .publishing
      else { return }
      sentAudioHeader = true
      eventHandler(.audioSequenceHeaderSent)
    }
    let packet = try YouTubeRTMPSPackets.audio(normalizedSample)
    do {
      try await send(packet)
      if !sentFirstAudioSample {
        sentFirstAudioSample = true
        eventHandler(.firstAudioSampleSent)
      }
    } catch {
      let failure = sanitized(error)
      if failure != .connectionFailed { throw failure }
      try await beginReconnect(generation: generation, connection: connection)
    }
  }

  public func finish() async {
    if let finishTask {
      await finishTask.value
      return
    }
    sessionGeneration &+= 1
    let generation = sessionGeneration
    let task = Task { await self.finishSession(generation: generation) }
    finishTask = task
    await task.value
  }

  private func finishSession(generation: UInt64) async {
    controlTask?.cancel()
    controlTask = nil
    if unpublishesOnFinish, state == .publishing, messageStreamID != 0 {
      await unpublish()
    }
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectTaskGeneration = nil
    let deadlineTask = establishmentDeadlineTask
    establishmentDeadlineTask = nil
    establishmentDeadlineGeneration = nil
    deadlineTask?.cancel()
    await deadlineTask?.value
    let activeMediaDeadline = mediaDeadlineTask
    self.mediaDeadlineTask = nil
    mediaDeadlineConnection = nil
    activeMediaDeadline?.cancel()
    await activeMediaDeadline?.value
    await transport.close()
    finishTask = nil
    guard sessionGeneration == generation else { return }
    clearSession()
    setState(.stopped)
  }

  private func establish(
    _ destination: YouTubeRTMPSDestination, generation: UInt64
  ) async throws {
    guard let host = destination.ingestionURL.host else {
      throw YouTubeRTMPSError.invalidDestination
    }
    try await transport.connect(host: host, port: UInt16(destination.ingestionURL.port ?? 443))
    eventHandler(.transportConnected)
    try validateEstablishment(generation)
    try await handshake(generation: generation)
    eventHandler(.handshakeCompleted)
    try validateEstablishment(generation)
    chunkDecoder = RTMPChunkDecoder()
    try await setOutboundChunkSize()
    try validateEstablishment(generation)
    let app = destination.ingestionURL.path.split(separator: "/").first.map(String.init) ?? "live2"
    try await command(
      "connect", transaction: 1, streamID: 0,
      arguments: [
        .object([
          ("app", .string(app)),
          ("type", .string("nonprivate")),
          ("tcUrl", .string(destination.ingestionURL.absoluteString)),
          ("flashVer", .string("FMLE/3.0 (compatible; LDTX)")),
          ("fpad", .boolean(false)),
          ("capabilities", .number(15)),
          ("audioCodecs", .number(0x0400)),
          ("videoCodecs", .number(0x0080)),
          ("videoFunction", .number(1)),
        ])
      ])
    _ = try await waitForResult(transaction: 1, phase: "connect", generation: generation)
    eventHandler(.commandCompleted("connect"))
    try validateEstablishment(generation)
    try await command(
      "releaseStream", transaction: 2, streamID: 0,
      arguments: [.null, .string(destination.streamName)])
    try validateEstablishment(generation)
    try await command(
      "FCPublish", transaction: 3, streamID: 0,
      arguments: [.null, .string(destination.streamName)])
    try validateEstablishment(generation)
    try await command("createStream", transaction: 4, streamID: 0, arguments: [.null])
    try validateEstablishment(generation)
    let createdStreamID = try await waitForResult(
      transaction: 4, phase: "createStream", generation: generation)
    eventHandler(.commandCompleted("createStream"))
    try validateEstablishment(generation)
    messageStreamID = createdStreamID
    try await command(
      "publish", transaction: 0, streamID: messageStreamID,
      arguments: [.null, .string(destination.streamName), .string("live")])
    try validateEstablishment(generation)
    try await waitForStatus(
      "NetStream.Publish.Start", phase: "publish", generation: generation)
    eventHandler(.commandCompleted("publish"))
    try validateEstablishment(generation)
  }

  private func beginReconnect(generation: UInt64, connection: UInt64) async throws {
    guard sessionGeneration == generation else {
      throw YouTubeRTMPSError.notPublishing
    }
    if connectionGeneration != connection {
      return
    }
    if case .reconnecting = state { return }
    guard state == .publishing else { throw YouTubeRTMPSError.notPublishing }
    controlTask?.cancel()
    controlTask = nil
    let activeMediaDeadline = mediaDeadlineTask
    mediaDeadlineTask = nil
    mediaDeadlineConnection = nil
    activeMediaDeadline?.cancel()
    await activeMediaDeadline?.value
    await transport.close()
    guard sessionGeneration == generation else {
      throw YouTubeRTMPSError.notPublishing
    }
    if connectionGeneration != connection {
      return
    }
    if case .reconnecting = state { return }
    guard state == .publishing else { throw YouTubeRTMPSError.notPublishing }
    if let earlyDisconnectWindow, let publishStartedAt,
      publishStartedAt.duration(to: .now) < earlyDisconnectWindow
    {
      rtmpsLogger.error("RTMPS disconnected right after publishing; not reconnecting")
      terminalFailure = .protocolFailure("publish")
      clearSession()
      setState(.stopped)
      throw YouTubeRTMPSError.protocolFailure("publish")
    }
    sentVideoHeader = false
    sentAudioHeader = false
    sentMetadata = false
    additionalTracksAwaitingKeyFrame = Set(additionalVideoFormats.map(\.trackID))
    connectionGeneration &+= 1
    awaitingReconnectKeyFrame = true
    setState(.reconnecting(attempt: 0))
    if reconnectDelays.isEmpty {
      clearSession()
      setState(.stopped)
      throw YouTubeRTMPSError.connectionFailed
    }
  }

  private func reconnectOnce() async throws {
    guard let destination else { throw YouTubeRTMPSError.connectionFailed }
    let generation = sessionGeneration
    if let reconnectTask, reconnectTaskGeneration == generation {
      do {
        try await reconnectTask.value
      } catch {
        throw sanitized(error)
      }
      return
    }
    let task = Task { try await self.performReconnect(destination, generation: generation) }
    reconnectTask = task
    reconnectTaskGeneration = generation
    defer {
      if reconnectTaskGeneration == generation {
        reconnectTask = nil
        reconnectTaskGeneration = nil
      }
    }
    do {
      try await task.value
    } catch {
      throw sanitized(error)
    }
  }

  private func performReconnect(
    _ destination: YouTubeRTMPSDestination, generation: UInt64
  ) async throws {
    for (index, delay) in reconnectDelays.enumerated() {
      guard sessionGeneration == generation, case .reconnecting = state else {
        throw YouTubeRTMPSError.notPublishing
      }
      setState(.reconnecting(attempt: index + 1))
      eventHandler(.reconnecting(attempt: index + 1))
      try await Task.sleep(for: delay)
      try Task.checkCancellation()
      guard sessionGeneration == generation, case .reconnecting = state else {
        throw YouTubeRTMPSError.notPublishing
      }
      do {
        bytesReceived = 0
        lastAcknowledgedSequence = 0
        try await establishWithDeadline(destination, generation: generation)
        guard sessionGeneration == generation, case .reconnecting = state else {
          throw YouTubeRTMPSError.notPublishing
        }
        setState(.publishing)
        publishStartedAt = .now
        startControlReader()
        return
      } catch {
        guard sessionGeneration == generation else { throw YouTubeRTMPSError.notPublishing }
        await transport.close()
        guard sessionGeneration == generation else { throw YouTubeRTMPSError.notPublishing }
      }
    }
    guard sessionGeneration == generation, case .reconnecting = state else {
      throw YouTubeRTMPSError.notPublishing
    }
    clearSession()
    setState(.stopped)
    throw YouTubeRTMPSError.connectionFailed
  }

  private func handshake(generation: UInt64) async throws {
    var c0c1 = Data([3])
    let epoch = Date().timeIntervalSince1970
    c0c1.appendUInt32(UInt32(clamping: Int64(epoch.rounded(.towardZero))))
    c0c1.appendUInt32(0)
    var random = SystemRandomNumberGenerator()
    for _ in 0..<1_528 { c0c1.append(UInt8.random(in: .min ... .max, using: &random)) }
    try await transport.send(c0c1)
    try validateEstablishment(generation)
    let response = try await receiveExactly(3_073, generation: generation)
    try validateEstablishment(generation)
    guard response.first == 3 else { throw YouTubeRTMPSError.protocolFailure("handshake") }
    try await transport.send(response.subdata(in: 1..<1_537))
  }

  /// Tells the server the stream ends, as encoders do before closing, within a short deadline.
  private func unpublish() async {
    guard let destination else { return }
    let race = EstablishmentRace()
    let transport = transport
    let deadline = Task {
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      if await race.expire() { await transport.close() }
    }
    do {
      try await command(
        "FCUnpublish", transaction: 5, streamID: 0,
        arguments: [.null, .string(destination.streamName)])
      try await command(
        "deleteStream", transaction: 6, streamID: 0,
        arguments: [.null, .number(Double(messageStreamID))])
      if await race.complete() { eventHandler(.commandCompleted("FCUnpublish")) }
    } catch {
      _ = await race.complete()
    }
    deadline.cancel()
    await deadline.value
  }

  private func appendAdditionalVideo(
    _ sample: YouTubeRTMPSVideoSample, trackID: UInt8
  ) async throws {
    guard additionalVideoFormats.contains(where: { $0.trackID == trackID }) else {
      throw YouTubeRTMPSError.invalidVideoFormat
    }
    // Track 0 sends every sequence start; until then, and while it waits after a reconnect,
    // additional tracks have nothing to attach to.
    guard state == .publishing, !awaitingReconnectKeyFrame, sentVideoHeader,
      let timestampOriginMilliseconds,
      sample.decodeTime.milliseconds >= timestampOriginMilliseconds
    else { return }
    if additionalTracksAwaitingKeyFrame.contains(trackID) {
      guard sample.isKeyFrame else { return }
    }
    let generation = sessionGeneration
    let connection = connectionGeneration
    let packet = try YouTubeRTMPSPackets.video(
      try normalized(sample, origin: timestampOriginMilliseconds), trackID: trackID)
    do {
      try await send(packet)
    } catch {
      let failure = sanitized(error)
      if failure != .connectionFailed { throw failure }
      try await beginReconnect(generation: generation, connection: connection)
      return
    }
    if sessionGeneration == generation, connectionGeneration == connection {
      additionalTracksAwaitingKeyFrame.remove(trackID)
    }
  }

  private func setOutboundChunkSize() async throws {
    var payload = Data()
    payload.appendUInt32(UInt32(chunkEncoder.chunkSize))
    let message = try withPublisherErrors { () throws(RTMPFormatError) in
      try RTMPChunkEncoder().encode(
        chunkStreamID: 2, messageTypeID: 1, messageStreamID: 0,
        timestamp: 0, payload: payload)
    }
    try await transport.send(message)
  }

  private func command(
    _ name: String, transaction: Double, streamID: UInt32, arguments: [AMF0Value]
  ) async throws {
    let payload = AMF0Encoder.encode([.string(name), .number(transaction)] + arguments)
    let chunkEncoder = chunkEncoder
    let message = try withPublisherErrors { () throws(RTMPFormatError) in
      try chunkEncoder.encode(
        chunkStreamID: streamID == 0 ? 3 : 8, messageTypeID: 20,
        messageStreamID: streamID, timestamp: 0, payload: payload)
    }
    try await transport.send(message)
  }

  private func send(_ packet: FLVPacket) async throws {
    let connection = connectionGeneration
    guard mediaWriteGeneration != connection else { throw YouTubeRTMPSError.queueLimitExceeded }
    mediaWriteGeneration = connection
    defer {
      if mediaWriteGeneration == connection { mediaWriteGeneration = nil }
    }
    let chunkEncoder = chunkEncoder
    let messageStreamID = messageStreamID
    let message = try withPublisherErrors { () throws(RTMPFormatError) in
      try chunkEncoder.encode(
        chunkStreamID: packet.typeID == 9 ? 6 : 4,
        messageTypeID: packet.typeID,
        messageStreamID: messageStreamID,
        timestamp: packet.timestamp,
        payload: packet.payload)
    }
    let race = EstablishmentRace()
    let transport = transport
    let deadlineTask = Task {
      try? await Task.sleep(for: mediaSendTimeout)
      guard !Task.isCancelled else { return }
      if await race.expire() { await transport.close() }
    }
    mediaDeadlineTask = deadlineTask
    mediaDeadlineConnection = connectionGeneration
    do {
      try await transport.send(message)
      guard await race.complete() else { throw YouTubeRTMPSError.connectionFailed }
      await drainMediaDeadline(deadlineTask, connection: connection)
    } catch {
      await drainMediaDeadline(deadlineTask, connection: connection)
      throw sanitized(error)
    }
  }

  private func drainMediaDeadline(_ task: Task<Void, Never>, connection: UInt64) async {
    task.cancel()
    await task.value
    if mediaDeadlineConnection == connection {
      mediaDeadlineTask = nil
      mediaDeadlineConnection = nil
    }
  }

  private func establishWithDeadline(
    _ destination: YouTubeRTMPSDestination, generation: UInt64
  ) async throws {
    let transport = self.transport
    let timeout = establishmentTimeout
    let race = EstablishmentRace()
    let timeoutTask = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      if await race.expire() { await transport.close() }
    }
    establishmentDeadlineTask = timeoutTask
    establishmentDeadlineGeneration = generation
    do {
      try await establish(destination, generation: generation)
      guard await race.complete() else { throw YouTubeRTMPSError.connectionFailed }
      await drainEstablishmentDeadline(timeoutTask, generation: generation)
    } catch {
      await drainEstablishmentDeadline(timeoutTask, generation: generation)
      throw error
    }
  }

  private func drainEstablishmentDeadline(
    _ task: Task<Void, Never>, generation: UInt64
  ) async {
    task.cancel()
    await task.value
    if establishmentDeadlineGeneration == generation {
      establishmentDeadlineTask = nil
      establishmentDeadlineGeneration = nil
    }
  }

  private func validateEstablishment(_ generation: UInt64) throws {
    guard sessionGeneration == generation else { throw YouTubeRTMPSError.notPublishing }
    switch state {
    case .connecting, .reconnecting: return
    default: throw YouTubeRTMPSError.notPublishing
    }
  }

  private func waitForResult(
    transaction: Double, phase: String, generation: UInt64
  ) async throws -> UInt32 {
    while bytesReceived < 1_048_576 {
      try validateEstablishment(generation)
      for message in try await receiveMessages(generation: generation) where message.typeID == 20 {
        try validateEstablishment(generation)
        guard let command = Self.commandTransaction(in: message.payload),
          command.transaction == transaction
        else { continue }
        if command.name == "_error" { throw YouTubeRTMPSError.protocolFailure(phase) }
        guard command.name == "_result" else { continue }
        if transaction != 4 { return 0 }
        if let result = Self.resultNumber(in: message.payload, transaction: transaction) {
          return result
        }
      }
    }
    throw YouTubeRTMPSError.protocolFailure(phase)
  }

  private func waitForStatus(
    _ marker: String, phase: String, generation: UInt64
  ) async throws {
    while bytesReceived < 1_048_576 {
      try validateEstablishment(generation)
      for message in try await receiveMessages(generation: generation) where message.typeID == 20 {
        try validateEstablishment(generation)
        let strings = Self.amfStrings(in: message.payload)
        if strings.contains(marker) { return }
        if strings.contains(where: { $0.hasPrefix("NetStream.Publish") }) {
          throw YouTubeRTMPSError.protocolFailure(phase)
        }
      }
    }
    throw YouTubeRTMPSError.protocolFailure(phase)
  }

  private func receiveMessages(generation: UInt64? = nil) async throws -> [RTMPMessage] {
    let data = try await transport.receive(minimum: 1, maximum: 65_536)
    try Task.checkCancellation()
    if let generation, sessionGeneration != generation {
      throw YouTubeRTMPSError.notPublishing
    }
    bytesReceived &+= UInt32(clamping: data.count)
    let messages: [RTMPMessage]
    do {
      messages = try chunkDecoder.append(data)
    } catch {
      throw sanitized(error)
    }
    for message in messages {
      try Task.checkCancellation()
      if let generation, sessionGeneration != generation {
        throw YouTubeRTMPSError.notPublishing
      }
      try await handleControlMessage(message)
      try Task.checkCancellation()
      if let generation, sessionGeneration != generation {
        throw YouTubeRTMPSError.notPublishing
      }
    }
    try Task.checkCancellation()
    try await sendAcknowledgementIfNeeded(generation: generation)
    return messages
  }

  private func startControlReader() {
    controlTask?.cancel()
    let generation = sessionGeneration
    let connection = connectionGeneration
    controlTask = Task { [weak self] in
      await self?.readControlMessages(generation: generation, connection: connection)
    }
  }

  private func readControlMessages(generation: UInt64, connection: UInt64) async {
    do {
      while !Task.isCancelled, sessionGeneration == generation, state == .publishing {
        for message in try await receiveMessages(generation: generation)
        where message.typeID == 20 {
          if message.payload.range(of: Data("NetStream.Publish".utf8)) != nil,
            message.payload.range(of: Data("NetStream.Publish.Start".utf8)) == nil
          {
            throw YouTubeRTMPSError.protocolFailure("publish")
          }
        }
      }
    } catch {
      guard !Task.isCancelled, state == .publishing else { return }
      try? await beginReconnect(generation: generation, connection: connection)
    }
  }

  private func handleControlMessage(_ message: RTMPMessage) async throws {
    if message.typeID == 5, let window = message.payload.readUInt32(at: 0) {
      acknowledgementWindow = max(window, 1)
    }
    if message.typeID == 4, message.payload.count >= 6,
      message.payload[0] == 0, message.payload[1] == 6,
      let pingTimestamp = message.payload.readUInt32(at: 2)
    {
      var pong = Data([0, 7])
      pong.appendUInt32(pingTimestamp)
      try await transport.send(
        try chunkEncoder.encode(
          chunkStreamID: 2, messageTypeID: 4, messageStreamID: 0,
          timestamp: 0, payload: pong))
    }
  }

  private func sendAcknowledgementIfNeeded(generation: UInt64?) async throws {
    if bytesReceived &- lastAcknowledgedSequence >= acknowledgementWindow {
      var acknowledgement = Data()
      acknowledgement.appendUInt32(bytesReceived)
      try await transport.send(
        try chunkEncoder.encode(
          chunkStreamID: 2, messageTypeID: 3, messageStreamID: 0,
          timestamp: 0, payload: acknowledgement))
      try Task.checkCancellation()
      if let generation, sessionGeneration != generation {
        throw YouTubeRTMPSError.notPublishing
      }
      lastAcknowledgedSequence = bytesReceived
    }
  }

  private static func resultNumber(in data: Data, transaction: Double) -> UInt32? {
    guard let values = AMF0Decoder.decode(data), values.count >= 4,
      case .string("_result") = values[0],
      case .number(let returnedTransaction) = values[1],
      returnedTransaction == transaction,
      case .number(let value) = values[3]
    else { return nil }
    guard value.isFinite, value >= 1, value <= Double(UInt32.max), value.rounded() == value else {
      return nil
    }
    return UInt32(value)
  }

  private static func commandTransaction(in data: Data) -> (name: String, transaction: Double)? {
    guard let values = AMF0Decoder.decode(data), values.count >= 2,
      case .string(let name) = values[0], case .number(let transaction) = values[1]
    else { return nil }
    return (name, transaction)
  }

  private static func amfStrings(in data: Data) -> [String] {
    guard let values = AMF0Decoder.decode(data) else { return [] }
    return values.flatMap(amfStrings(in:))
  }

  private static func amfStrings(in value: AMF0Value) -> [String] {
    switch value {
    case .string(let value): [value]
    case .object(let entries), .ecmaArray(let entries):
      entries.flatMap { amfStrings(in: $0.1) }
    case .number, .boolean, .null: []
    }
  }

  private static func validate(
    videoFormat: YouTubeRTMPSVideoFormat,
    audioFormat: YouTubeRTMPSAudioFormat
  ) throws {
    guard !videoFormat.sequenceParameterSet.isEmpty,
      !videoFormat.pictureParameterSet.isEmpty,
      videoFormat.nalUnitHeaderLength == 4,
      videoFormat.width >= 0,
      videoFormat.height >= 0,
      videoFormat.frameRate.isFinite,
      videoFormat.frameRate >= 0,
      videoFormat.frameRate <= 60
    else { throw YouTubeRTMPSError.invalidVideoFormat }
    guard !audioFormat.audioSpecificConfig.isEmpty,
      audioFormat.sampleRate >= 0,
      audioFormat.sampleRate == 0 || audioFormat.sampleRate == 44_100
        || audioFormat.sampleRate == 48_000,
      (0...2).contains(audioFormat.channelCount)
    else { throw YouTubeRTMPSError.protocolFailure("AAC format") }
  }

  private static func formatDescription(
    video: YouTubeRTMPSVideoFormat,
    audio: YouTubeRTMPSAudioFormat
  ) -> String {
    let audioSpecificConfig = audio.audioSpecificConfig.map { String(format: "%02x", $0) }.joined()
    return "AVC \(video.width)x\(video.height) fps=\(video.frameRate) "
      + "naluLength=\(video.nalUnitHeaderLength) spsBytes=\(video.sequenceParameterSet.count) "
      + "ppsBytes=\(video.pictureParameterSet.count); AAC sampleRate=\(audio.sampleRate) "
      + "channels=\(audio.channelCount) asc=\(audioSpecificConfig)"
  }

  private func clearSession() {
    controlTask?.cancel()
    controlTask = nil
    destination = nil
    videoFormat = nil
    additionalVideoFormats = []
    additionalTracksAwaitingKeyFrame = []
    publishStartedAt = nil
    audioFormat = nil
    messageStreamID = 0
    sentVideoHeader = false
    sentAudioHeader = false
    sentMetadata = false
    timestampOriginMilliseconds = nil
    awaitingReconnectKeyFrame = false
    keyFrameCommitInProgress = false
    bytesReceived = 0
    lastAcknowledgedSequence = 0
    chunkDecoder = RTMPChunkDecoder()
  }

  private func receiveExactly(_ count: Int, generation: UInt64) async throws -> Data {
    var data = Data()
    while data.count < count {
      data.append(try await transport.receive(minimum: 1, maximum: count - data.count))
      try validateEstablishment(generation)
    }
    return data
  }

  private func normalized(
    _ sample: YouTubeRTMPSVideoSample,
    origin: Int64
  ) throws -> YouTubeRTMPSVideoSample {
    let (presentation, presentationOverflow) =
      sample.presentationTime.milliseconds.subtractingReportingOverflow(origin)
    let (decode, decodeOverflow) = sample.decodeTime.milliseconds.subtractingReportingOverflow(
      origin)
    guard !presentationOverflow, !decodeOverflow, presentation >= 0, decode >= 0 else {
      throw YouTubeRTMPSError.invalidTimestamp
    }
    return YouTubeRTMPSVideoSample(
      avccData: sample.avccData,
      presentationTime: .init(milliseconds: presentation),
      decodeTime: .init(milliseconds: decode),
      isKeyFrame: sample.isKeyFrame)
  }

  private func setState(_ value: YouTubeRTMPSPublisherState) {
    state = value
    stateHandler(value)
    if value == .stopped { eventHandler(.stopped) }
  }

  /// Maps transport errors to `connectionFailed`. The original error's public
  /// diagnostic is logged first because the mapping discards its cause.
  private func sanitized(_ error: any Error) -> YouTubeRTMPSError {
    if let error = error as? YouTubeRTMPSError { return error }
    if let error = error as? RTMPFormatError { return YouTubeRTMPSError(error) }
    rtmpsLogger.error(
      "RTMPS transport failure error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
    )
    return .connectionFailed
  }
}

extension Data {
  fileprivate func readUInt32(at offset: Int) -> UInt32? {
    guard offset >= 0, count >= offset + 4 else { return nil }
    return self[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
  }
}
