// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMP
import LDTXEnhancedRTMPFormat
import Synchronization
import Testing

enum RTMPPublisherTestSuite {}

extension RTMPPublisherTestSuite {
  @Suite
  struct RTMPPublisherTests {
    @Test("SES-1: Performs handshake and publish without exposing destination")
    func performsHandshakeAndPublishWithoutExposingDestination() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      try await publisher.connect(
        to: destination("landscape-secret"),
        videoFormat: videoFormat,
        audioFormat: audioFormat)
      await expectEqual(publisher.state, .publishing)
      let writes = await transport.writes
      expectEqual(writes.first?.first, 3)
      expectTrue(writes.contains { $0.range(of: Data("landscape-secret".utf8)) != nil })
      let publish = try #require(writes.first { $0.range(of: Data("publish".utf8)) != nil })
      expectEqual(Array(publish[8..<12]), [7, 0, 0, 0])
      expectEqual(String(describing: publisher).contains("landscape-secret"), false)
      await publisher.finish()
    }

    @Test(
      "LDTX-8: The URL scheme selects TLS and the default port",
      arguments: [
        ("rtmps://ingest.example/live2", "tls ingest.example:443"),
        ("rtmp://ingest.example/live2", "tcp ingest.example:1935"),
        ("RTMP://127.0.0.1:19350/live2", "tcp 127.0.0.1:19350"),
      ])
    func schemeSelectsTLSAndDefaultPort(url: String, expected: String) async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      try await publisher.connect(
        to: RTMPDestination(ingestionURL: #require(URL(string: url)), streamName: "secret"),
        videoFormat: videoFormat, audioFormat: audioFormat)
      #expect(await transport.endpoint == expected)
      await publisher.finish()
    }

    @Test("SES-8: Sends codec headers before media") func sendsCodecHeadersBeforeMedia()
      async throws
    {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let baseline = await transport.writes.count
      try await publisher.appendVideo(
        RTMPVideoSample(
          avccData: Data([0, 0, 0, 1, 0x65]),
          presentationTime: .init(milliseconds: 0),
          decodeTime: .init(milliseconds: 0), isKeyFrame: true))
      try await publisher.appendAudio(
        RTMPAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 0)))
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      expectEqual(mediaWrites.count, 5)
      expectEqual(mediaWrites.map { $0[7] }, [18, 9, 8, 9, 8])
      await publisher.finish()
    }

    @Test("SES-9: Normalizes media timestamps at the first key frame")
    func normalizesMediaTimestampsAtTheFirstKeyFrame() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let baseline = await transport.writes.count
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 40_000))
      try await publisher.appendAudio(
        RTMPAudioSample(
          rawAACData: Data([1]), presentationTime: .init(milliseconds: 40_024)))
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      expectEqual(mediaWrites.map { $0[7] }, [18, 9, 8, 9, 8])
      expectEqual(Array(mediaWrites[3][1...3]), [0, 0, 0])
      expectEqual(Array(mediaWrites[4][1...3]), [0, 0, 24])
      await publisher.finish()
    }

    @Test("LDTX-1: Reconnects in the background and discards media until a key frame")
    func reconnectsInTheBackgroundAndDiscardsMediaUntilAKeyFrame() async throws {
      let transport = MockRTMPTransport()
      let events = PublisherEventLog()
      let publisher = RTMPPublisher(
        transport: transport, options: .init(reconnectDelays: [.milliseconds(50)]),
        eventHandler: { events.append($0) })
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))
      #expect(await publisher.state != .publishing)
      // A key frame during the outage returns at once instead of waiting for the reconnect.
      let clock = ContinuousClock()
      let start = clock.now
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 2))
      try await publisher.appendAudio(
        RTMPAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 2)))
      #expect(start.duration(to: clock.now) < .milliseconds(50))

      for _ in 0..<200 where await publisher.state != .publishing {
        try await Task.sleep(for: .milliseconds(5))
      }
      await expectEqual(publisher.state, .publishing)
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 3))
      #expect(!events.values.contains { if case .resumed = $0 { true } else { false } })
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 4))
      #expect(events.values.contains(.resumed(droppedSampleCount: 3)))
      await publisher.finish()
    }

    @Test("LDTX-2: Media encoding failure does not reconnect")
    func mediaEncodingFailureDoesNotReconnect() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport, options: .init(reconnectDelays: [.zero]))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)

      await #expect(throws: RTMPPublisherError.self) {
        try await publisher.appendVideo(
          RTMPVideoSample(
            avccData: Data([0, 0, 0, 1, 0x65]),
            presentationTime: .init(milliseconds: -1), decodeTime: .init(milliseconds: -1),
            isKeyFrame: true))
      }
      await expectEqual(publisher.state, .publishing)
      await publisher.finish()
    }

    @Test("LDTX-3: Connection establishment has a deadline")
    func connectionEstablishmentHasADeadline() async throws {
      let publisher = RTMPPublisher(
        transport: StalledRTMPTransport(), options: .init(establishmentTimeout: .milliseconds(10)))
      await #expect(throws: RTMPPublisherError.self) {
        try await publisher.connect(
          to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      }
      await expectEqual(publisher.state, .stopped)
    }

    @Test("LDTX-4: Finish cancels a sleeping reconnect") func finishCancelsASleepingReconnect()
      async throws
    {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(
        transport: transport, options: .init(reconnectDelays: [.milliseconds(100)]))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))

      try await Task.sleep(for: .milliseconds(10))
      await publisher.finish()
      await expectEqual(publisher.state, .stopped)
      await expectEqual(transport.connectCount, 1)
    }

    @Test("SES-6: Command error fails connection immediately")
    func commandErrorFailsConnectionImmediately() async throws {
      let transport = MockRTMPTransport(connectCommandName: "_error")
      let publisher = RTMPPublisher(
        transport: transport, options: .init(establishmentTimeout: .seconds(1)))
      await #expect(throws: RTMPPublisherError.self) {
        try await publisher.connect(
          to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      }
      await expectEqual(publisher.state, .stopped)
    }

    private var videoFormat: RTMPVideoFormat {
      RTMPVideoFormat(
        sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A, 0xAC]),
        pictureParameterSet: Data([0x68, 0xEE]))
    }

    @Test("SES-11: Connect declares avc1 and Multitrack only for additional tracks")
    func connectDeclaresAVC1AndMultitrackOnlyForAdditionalTracks() async throws {
      let legacy = MockRTMPTransport()
      let legacyPublisher = RTMPPublisher(transport: legacy)
      try await legacyPublisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let legacyConnect = try #require(try await commandObject("connect", in: legacy.writes))
      #expect(
        !legacyConnect.contains { ["fourCcList", "videoFourCcInfoMap", "capsEx"].contains($0.0) })
      await legacyPublisher.finish()

      let multitrack = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: multitrack)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat,
        additionalVideoFormats: [(trackID: 1, format: videoFormat)])
      let connect = try #require(try await commandObject("connect", in: multitrack.writes))
      #expect(connect.first { $0.0 == "fourCcList" }?.1 == .strictArray([.string("avc1")]))
      #expect(connect.first { $0.0 == "videoFourCcInfoMap" }?.1 == .object([("avc1", .number(2))]))
      #expect(connect.first { $0.0 == "capsEx" }?.1 == .number(2))
      await publisher.finish()
    }

    @Test("SES-10: Metadata describes additional tracks in videoTrackIdInfoMap")
    func metadataDescribesAdditionalTracks() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      var small = videoFormat
      small.width = 640
      small.height = 360
      small.bitRate = 1_000_000
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat,
        additionalVideoFormats: [(trackID: 1, format: small)])
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      let messages = try decodeMessages(await transport.writes)
      let metadata = try #require(messages.first { $0.typeID == 18 })
      guard
        case .metadata(let properties) = try FLVPacketDecoder.decode(
          FLVPacket(typeID: 18, timestamp: 0, payload: metadata.payload))
      else {
        Issue.record("not metadata")
        return
      }
      #expect(properties.first { $0.0 == "videocodecid" }?.1 == .number(7))
      #expect(
        properties.first { $0.0 == "videoTrackIdInfoMap" }?.1
          == .object([
            (
              "1",
              .object([
                ("videocodecid", .number(FourCC.avc1.metadataNumber)),
                ("width", .number(640)), ("height", .number(360)),
                ("videodatarate", .number(1_000)),
              ])
            )
          ]))
      await publisher.finish()
    }

    @Test("SES-10, SES-11: Additional audio tracks follow track 0's sequence start")
    func additionalAudioTracksFollowTrackZero() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      let vod = RTMPAudioFormat(
        audioSpecificConfig: Data([0x11, 0x90]), sampleRate: 48_000, channelCount: 2,
        bitRate: 160_000)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat,
        additionalAudioFormats: [(trackID: 1, format: vod)])
      let connect = try #require(try await commandObject("connect", in: transport.writes))
      #expect(connect.first { $0.0 == "fourCcList" }?.1 == .strictArray([.string("mp4a")]))
      #expect(connect.first { $0.0 == "audioFourCcInfoMap" }?.1 == .object([("mp4a", .number(2))]))
      #expect(!connect.contains { $0.0 == "videoFourCcInfoMap" })
      #expect(connect.first { $0.0 == "capsEx" }?.1 == .number(2))

      let baseline = await transport.writes.count
      try await publisher.appendAudio(audioSample(timestamp: 0), trackID: 1)
      #expect(await transport.writes.count == baseline)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      try await publisher.appendAudio(audioSample(timestamp: 21), trackID: 1)
      try await publisher.appendAudio(audioSample(timestamp: 21))
      await #expect(throws: RTMPPublisherError.protocolFailure("AAC track")) {
        try await publisher.appendAudio(audioSample(timestamp: 42), trackID: 2)
      }
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      // Metadata, AVC header, both AAC sequence starts, the key frame, then each track's frame.
      #expect(mediaWrites.map { $0[7] } == [18, 9, 8, 8, 9, 8, 8])
      #expect(mediaWrites.map { $0[12] } == [2, 0x17, 0xAF, 0x95, 0x17, 0x95, 0xAF])
      #expect(Array(mediaWrites[3][13...18]) == [0x00] + Array("mp4a".utf8) + [1])
      #expect(Array(mediaWrites[5][13...18]) == [0x01] + Array("mp4a".utf8) + [1])

      let messages = try decodeMessages(await transport.writes)
      let metadata = try #require(messages.first { $0.typeID == 18 })
      guard
        case .metadata(let properties) = try FLVPacketDecoder.decode(
          FLVPacket(typeID: 18, timestamp: 0, payload: metadata.payload))
      else {
        Issue.record("not metadata")
        return
      }
      #expect(
        properties.first { $0.0 == "audioTrackIdInfoMap" }?.1
          == .object([
            (
              "1",
              .object([
                ("audiocodecid", .number(FourCC.mp4a.metadataNumber)),
                ("samplerate", .number(48_000)), ("channels", .number(2)),
                ("audiodatarate", .number(160)),
              ])
            )
          ]))
      await publisher.finish()
    }

    private func audioSample(timestamp: Int64) -> RTMPAudioSample {
      RTMPAudioSample(
        rawAACData: Data([0x21, 0x10]), presentationTime: .init(milliseconds: timestamp))
    }

    /// The messages a publisher wrote after the handshake (C0+C1, then C2).
    private func decodeMessages(_ writes: [Data]) throws -> [RTMPMessage] {
      var decoder = RTMPChunkDecoder()
      return try writes.dropFirst(2).flatMap { try decoder.append($0) }
    }

    private func commandObject(
      _ name: String, in writes: [Data]
    ) throws -> [(String, AMF0Value)]? {
      for message in try decodeMessages(writes) where message.typeID == 20 {
        guard let values = AMF0Decoder.decode(message.payload), values.first == .string(name),
          values.count > 2, case .object(let properties) = values[2]
        else { continue }
        return properties
      }
      return nil
    }

    @Test("SES-10: Start additional tracks after track 0")
    func startAdditionalTracksAfterTrackZero() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat,
        additionalVideoFormats: [(trackID: 1, format: videoFormat)])
      let baseline = await transport.writes.count
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0), trackID: 1)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 16), trackID: 1)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 33), trackID: 1)
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 50), trackID: 1)
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      #expect(mediaWrites.map { $0[7] } == [18, 9, 9, 8, 9, 9, 9])
      #expect(mediaWrites.map { $0[12] } == [2, 0x17, 0x96, 0xAF, 0x17, 0x96, 0xA6])
      #expect(mediaWrites[2][13] == 0x00)
      #expect(Array(mediaWrites[5][1...3]) == [0, 0, 33])
      await publisher.finish()
    }

    @Test("SES-7: Unpublish before closing")
    func unpublishBeforeClosing() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(transport: transport, options: .init(unpublishesOnFinish: true))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let baseline = await transport.writes.count
      await publisher.finish()
      let commands = Array(await transport.writes.dropFirst(baseline))
      #expect(commands.count == 2)
      #expect(commands.first?.range(of: Data("FCUnpublish".utf8)) != nil)
      #expect(commands.first?.range(of: Data("secret".utf8)) != nil)
      #expect(commands.last?.range(of: Data("deleteStream".utf8)) != nil)
      await expectEqual(publisher.state, .stopped)
    }

    @Test("LDTX-5: Stop instead of reconnecting right after publish")
    func stopInsteadOfReconnectingRightAfterPublish() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(
        transport: transport,
        options: .init(reconnectDelays: [.zero], earlyDisconnectWindow: .seconds(60)))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      await #expect(throws: RTMPPublisherError.closedAfterPublishing) {
        try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))
      }
      await expectEqual(publisher.state, .stopped)
      await #expect(throws: RTMPPublisherError.closedAfterPublishing) {
        try await publisher.appendAudio(
          RTMPAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 2)))
      }
      #expect(await transport.connectCount == 1)
      await publisher.finish()
    }

    @Test("LDTX-7: Stop with the server's status when publishing is rejected")
    func stopWithServerStatusWhenPublishingIsRejected() async throws {
      let transport = MockRTMPTransport()
      let publisher = RTMPPublisher(
        transport: transport, options: .init(reconnectDelays: [.zero]))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.enqueueStatus("NetStream.Publish.BadName")
      for _ in 0..<200 where await publisher.state != .stopped {
        try await Task.sleep(for: .milliseconds(5))
      }
      await expectEqual(publisher.state, .stopped)
      await #expect(throws: RTMPPublisherError.protocolFailure("NetStream.Publish.BadName")) {
        try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 1))
      }
      #expect(await transport.connectCount == 1)
      await publisher.finish()
    }

    @Test("LDTX-6: Back off exponentially with jitter")
    func backOffExponentiallyWithJitter() {
      let longest = RTMPPublisherOptions.exponentialBackoffDelays(
        attempts: 8, jitter: { $0.upperBound })
      let shortest = RTMPPublisherOptions.exponentialBackoffDelays(
        attempts: 2, jitter: { $0.lowerBound })
      #expect(longest == [1, 2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
      #expect(shortest == [.milliseconds(800), .milliseconds(1_600)])
    }

    private var audioFormat: RTMPAudioFormat {
      RTMPAudioFormat(audioSpecificConfig: Data([0x11, 0x90]))
    }

    private func destination(_ key: String) -> RTMPDestination {
      RTMPDestination(
        ingestionURL: URL(string: "rtmps://a.rtmps.youtube.com/live2")!, streamName: key)
    }

    private func videoSample(keyFrame: Bool, timestamp: Int64) -> RTMPVideoSample {
      RTMPVideoSample(
        avccData: Data([0, 0, 0, 1, keyFrame ? 0x65 : 0x41]),
        presentationTime: .init(milliseconds: timestamp),
        decodeTime: .init(milliseconds: timestamp), isKeyFrame: keyFrame)
    }
  }
}

private actor StalledRTMPTransport: RTMPTransport {
  private var receiveContinuation: CheckedContinuation<Data, any Error>?

  func connect(host _: String, port _: UInt16, usesTLS _: Bool) async throws {}
  func send(_: Data) async throws {}
  func receive(minimum _: Int, maximum _: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { receiveContinuation = $0 }
  }
  func close() async {
    receiveContinuation?.resume(throwing: RTMPPublisherError.connectionFailed)
    receiveContinuation = nil
  }
}

private actor MockRTMPTransport: RTMPTransport {
  private(set) var writes: [Data] = []
  private(set) var connectCount = 0
  private(set) var endpoint: String?
  private var responses: [Data]
  private var reconnectResponses: [Data] = []
  private var failsNextWrite = false

  init(connectCommandName: String = "_result") {
    var handshake = Data([3])
    handshake.append(Data(repeating: 0, count: 3_072))
    responses = [
      handshake,
      Self.commandResponse(
        AMF0Encoder.encode([.string(connectCommandName), .number(1), .null])),
      Self.commandResponse(AMF0Encoder.encode([.string("_result"), .number(2), .null])),
      Self.createStreamResponse(),
      Self.commandResponse(
        AMF0Encoder.encode([.string("onStatus"), .number(0), .string("NetStream.Publish.Start")])),
    ]
  }

  func connect(host: String, port: UInt16, usesTLS: Bool) async throws {
    connectCount += 1
    endpoint = "\(usesTLS ? "tls" : "tcp") \(host):\(port)"
    if !reconnectResponses.isEmpty {
      responses = reconnectResponses
      reconnectResponses = []
    }
  }
  func send(_ data: Data) async throws {
    if failsNextWrite {
      failsNextWrite = false
      throw RTMPPublisherError.connectionFailed
    }
    writes.append(data)
  }
  func receive(minimum _: Int, maximum _: Int) async throws -> Data {
    guard !responses.isEmpty else {
      try await Task.sleep(for: .milliseconds(10))
      return Data([0])
    }
    return responses.removeFirst()
  }
  func close() async {}

  func enqueueStatus(_ code: String) {
    responses.append(
      Self.commandResponse(
        AMF0Encoder.encode([.string("onStatus"), .number(0), .string(code)])))
  }

  func failNextWriteAndPrepareReconnect() {
    failsNextWrite = true
    var handshake = Data([3])
    handshake.append(Data(repeating: 0, count: 3_072))
    reconnectResponses = [
      handshake,
      Self.commandResponse(AMF0Encoder.encode([.string("_result"), .number(1), .null])),
      Self.commandResponse(AMF0Encoder.encode([.string("_result"), .number(2), .null])),
      Self.createStreamResponse(),
      Self.commandResponse(
        AMF0Encoder.encode([.string("onStatus"), .number(0), .string("NetStream.Publish.Start")])),
    ]
  }

  private static func createStreamResponse() -> Data {
    commandResponse(AMF0Encoder.encode([.string("_result"), .number(4), .null, .number(7)]))
  }

  private static func commandResponse(_ payload: Data) -> Data {
    try! RTMPChunkEncoder().encode(
      chunkStreamID: 3, messageTypeID: 20, messageStreamID: 0, timestamp: 0,
      payload: payload)
  }
}

private final class PublisherEventLog: Sendable {
  private let storage = Mutex<[RTMPPublisherEvent]>([])
  var values: [RTMPPublisherEvent] { storage.withLock { $0 } }
  func append(_ event: RTMPPublisherEvent) { storage.withLock { $0.append(event) } }
}
