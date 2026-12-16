// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMPFormat
@testable import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct YouTubeRTMPSPublisherIntegrationTestSuite {
    @Test("LUB-1016: Describes detected media format without destination")
    func describesDetectedMediaFormatWithoutDestination() {
      let event = YouTubeRTMPSPublisherEvent.formatDetected(
        "AVC 1920x1080 fps=60.0 naluLength=4 spsBytes=4 ppsBytes=2; "
          + "AAC sampleRate=48000.0 channels=2 asc=1190")

      expectEqual(
        event.logDescription,
        "format detected: AVC 1920x1080 fps=60.0 naluLength=4 spsBytes=4 ppsBytes=2; "
          + "AAC sampleRate=48000.0 channels=2 asc=1190")
    }

    @Test("LUB-1016: Performs handshake and publish without exposing destination")
    func performsHandshakeAndPublishWithoutExposingDestination() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport)
      try await publisher.connect(
        to: destination("landscape-secret"),
        videoFormat: videoFormat,
        audioFormat: audioFormat)
      await expectEqual(publisher.state, .publishing)
      let writes = await transport.writes
      expectEqual(writes.first?.first, 3)
      expectTrue(writes.contains { $0.range(of: Data("landscape-secret".utf8)) != nil })
      let publish = try require(writes.first { $0.range(of: Data("publish".utf8)) != nil })
      expectEqual(Array(publish[8..<12]), [7, 0, 0, 0])
      expectEqual(String(describing: publisher).contains("landscape-secret"), false)
      await publisher.finish()
    }

    @Test("LUB-1016: Sends codec headers before media") func sendsCodecHeadersBeforeMedia()
      async throws
    {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let baseline = await transport.writes.count
      try await publisher.appendVideo(
        YouTubeRTMPSVideoSample(
          avccData: Data([0, 0, 0, 1, 0x65]),
          presentationTime: .init(milliseconds: 0),
          decodeTime: .init(milliseconds: 0), isKeyFrame: true))
      try await publisher.appendAudio(
        YouTubeRTMPSAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 0)))
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      expectEqual(mediaWrites.count, 5)
      expectEqual(mediaWrites.map { $0[7] }, [18, 9, 8, 9, 8])
      await publisher.finish()
    }

    @Test("LUB-1016: Normalizes media timestamps at the first key frame")
    func normalizesMediaTimestampsAtTheFirstKeyFrame() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport)
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      let baseline = await transport.writes.count
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 40_000))
      try await publisher.appendAudio(
        YouTubeRTMPSAudioSample(
          rawAACData: Data([1]), presentationTime: .init(milliseconds: 40_024)))
      let mediaWrites = Array(await transport.writes.dropFirst(baseline))
      expectEqual(mediaWrites.map { $0[7] }, [18, 9, 8, 9, 8])
      expectEqual(Array(mediaWrites[3][1...3]), [0, 0, 0])
      expectEqual(Array(mediaWrites[4][1...3]), [0, 0, 24])
      await publisher.finish()
    }

    @Test("LUB-1016: Reconnects at next key frame without buffering media")
    func reconnectsAtNextKeyFrameWithoutBufferingMedia() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(
        transport: transport, reconnectDelays: [.zero])
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))
      await expectEqual(publisher.state, .reconnecting(attempt: 0))
      try await publisher.appendAudio(
        YouTubeRTMPSAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 1)))
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 2))
      await expectEqual(publisher.state, .reconnecting(attempt: 0))
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 3))
      await expectEqual(publisher.state, .publishing)
      await publisher.finish()
    }

    @Test("LUB-1016: Media encoding failure does not reconnect")
    func mediaEncodingFailureDoesNotReconnect() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport, reconnectDelays: [.zero])
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)

      await #expect(throws: YouTubeRTMPSError.self) {
        try await publisher.appendVideo(
          YouTubeRTMPSVideoSample(
            avccData: Data([0, 0, 0, 1, 0x65]),
            presentationTime: .init(milliseconds: -1), decodeTime: .init(milliseconds: -1),
            isKeyFrame: true))
      }
      await expectEqual(publisher.state, .publishing)
      await publisher.finish()
    }

    @Test("LUB-1016: Connection establishment has a deadline")
    func connectionEstablishmentHasADeadline() async throws {
      let publisher = YouTubeRTMPSPublisher(
        transport: StalledRTMPTransport(), establishmentTimeout: .milliseconds(10))
      await #expect(throws: YouTubeRTMPSError.self) {
        try await publisher.connect(
          to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      }
      await expectEqual(publisher.state, .stopped)
    }

    @Test("LUB-1016: Finish cancels a sleeping reconnect") func finishCancelsASleepingReconnect()
      async throws
    {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(
        transport: transport, reconnectDelays: [.milliseconds(100)])
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))

      let reconnect = Task {
        try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 2))
      }
      try await Task.sleep(for: .milliseconds(10))
      await publisher.finish()
      await #expect(throws: YouTubeRTMPSError.self) { try await reconnect.value }
      await expectEqual(publisher.state, .stopped)
      await expectEqual(transport.connectCount, 1)
    }

    @Test("LUB-1016: Command error fails connection immediately")
    func commandErrorFailsConnectionImmediately() async throws {
      let transport = MockRTMPTransport(connectCommandName: "_error")
      let publisher = YouTubeRTMPSPublisher(
        transport: transport, establishmentTimeout: .seconds(1))
      await #expect(throws: YouTubeRTMPSError.self) {
        try await publisher.connect(
          to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      }
      await expectEqual(publisher.state, .stopped)
    }

    private var videoFormat: YouTubeRTMPSVideoFormat {
      YouTubeRTMPSVideoFormat(
        sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A]),
        pictureParameterSet: Data([0x68, 0xEE]))
    }

    @Test("LUB-1016: Start additional tracks after track 0")
    func startAdditionalTracksAfterTrackZero() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport)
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

    @Test("LUB-1016: Unpublish before closing")
    func unpublishBeforeClosing() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(transport: transport, unpublishesOnFinish: true)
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

    @Test("LUB-1016: Stop instead of reconnecting right after publish")
    func stopInsteadOfReconnectingRightAfterPublish() async throws {
      let transport = MockRTMPTransport()
      let publisher = YouTubeRTMPSPublisher(
        transport: transport, reconnectDelays: [.zero], earlyDisconnectWindow: .seconds(60))
      try await publisher.connect(
        to: destination("secret"), videoFormat: videoFormat, audioFormat: audioFormat)
      try await publisher.appendVideo(videoSample(keyFrame: true, timestamp: 0))
      await transport.failNextWriteAndPrepareReconnect()
      await #expect(throws: YouTubeRTMPSError.protocolFailure("publish")) {
        try await publisher.appendVideo(videoSample(keyFrame: false, timestamp: 1))
      }
      await expectEqual(publisher.state, .stopped)
      await #expect(throws: YouTubeRTMPSError.protocolFailure("publish")) {
        try await publisher.appendAudio(
          YouTubeRTMPSAudioSample(rawAACData: Data([1]), presentationTime: .init(milliseconds: 2)))
      }
      #expect(await transport.connectCount == 1)
      await publisher.finish()
    }

    @Test("LUB-1016: Back off exponentially with jitter")
    func backOffExponentiallyWithJitter() {
      let longest = YouTubeRTMPSPublisherOptions.exponentialBackoffDelays(
        attempts: 8, jitter: { $0.upperBound })
      let shortest = YouTubeRTMPSPublisherOptions.exponentialBackoffDelays(
        attempts: 2, jitter: { $0.lowerBound })
      #expect(longest == [1, 2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
      #expect(shortest == [.milliseconds(800), .milliseconds(1_600)])
    }

    private var audioFormat: YouTubeRTMPSAudioFormat {
      YouTubeRTMPSAudioFormat(audioSpecificConfig: Data([0x11, 0x90]))
    }

    private func destination(_ key: String) -> YouTubeRTMPSDestination {
      try! YouTubeRTMPSDestination(
        ingestionURL: URL(string: "rtmps://a.rtmps.youtube.com/live2")!, streamName: key)
    }

    private func videoSample(keyFrame: Bool, timestamp: Int64) -> YouTubeRTMPSVideoSample {
      YouTubeRTMPSVideoSample(
        avccData: Data([0, 0, 0, 1, keyFrame ? 0x65 : 0x41]),
        presentationTime: .init(milliseconds: timestamp),
        decodeTime: .init(milliseconds: timestamp), isKeyFrame: keyFrame)
    }
  }
}

private actor StalledRTMPTransport: RTMPTransport {
  private var receiveContinuation: CheckedContinuation<Data, any Error>?

  func connect(host _: String, port _: UInt16) async throws {}
  func send(_: Data) async throws {}
  func receive(minimum _: Int, maximum _: Int) async throws -> Data {
    try await withCheckedThrowingContinuation { receiveContinuation = $0 }
  }
  func close() async {
    receiveContinuation?.resume(throwing: YouTubeRTMPSError.connectionFailed)
    receiveContinuation = nil
  }
}

private actor MockRTMPTransport: RTMPTransport {
  private(set) var writes: [Data] = []
  private(set) var connectCount = 0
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

  func connect(host _: String, port _: UInt16) async throws {
    connectCount += 1
    if !reconnectResponses.isEmpty {
      responses = reconnectResponses
      reconnectResponses = []
    }
  }
  func send(_ data: Data) async throws {
    if failsNextWrite {
      failsNextWrite = false
      throw YouTubeRTMPSError.connectionFailed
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
