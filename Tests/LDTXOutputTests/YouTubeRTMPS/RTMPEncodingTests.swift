// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct RTMPEncodingUnitTestSuite {
    @Test("LUB-1016: Amf command encoding is deterministic")
    func amfCommandEncodingIsDeterministic() {
      let data = AMF0Encoder.encode([.string("publish"), .number(0), .null])
      expectEqual(data.prefix(10), Data([2, 0, 7]) + Data("publish".utf8))
      expectEqual(data.last, 5)
    }

    @Test("LUB-1016: Chunk encoder splits payload and uses continuation header")
    func chunkEncoderSplitsPayloadAndUsesContinuationHeader() throws {
      let data = try RTMPChunkEncoder(chunkSize: 4).encode(
        chunkStreamID: 6, messageTypeID: 9, messageStreamID: 1,
        timestamp: 10, payload: Data(0..<10))
      expectEqual(data[0], 6)
      expectEqual(data[16], 0xC6)
      expectEqual(data[21], 0xC6)
    }

    @Test("LUB-1016: Chunk encoder writes extended timestamp on every chunk")
    func chunkEncoderWritesExtendedTimestampOnEveryChunk() throws {
      let data = try RTMPChunkEncoder(chunkSize: 2).encode(
        chunkStreamID: 4, messageTypeID: 8, messageStreamID: 1,
        timestamp: 0x0102_0304, payload: Data([1, 2, 3]))
      expectEqual(data[1...3], Data([0xFF, 0xFF, 0xFF]))
      expectEqual(data[12...15], Data([1, 2, 3, 4]))
      expectEqual(data[18], 0xC4)
      expectEqual(data[19...22], Data([1, 2, 3, 4]))
    }

    @Test("LUB-1016: Inbound decoder reassembles fragmented and compressed chunks")
    func inboundDecoderReassemblesFragmentedAndCompressedChunks() throws {
      let firstPayload = Data(repeating: 0x41, count: 130)
      let first = try RTMPChunkEncoder(chunkSize: 128).encode(
        chunkStreamID: 3, messageTypeID: 20, messageStreamID: 1,
        timestamp: 10, payload: firstPayload)
      let pingPayload = Data([0, 6, 1, 2, 3, 4])
      let ping = try RTMPChunkEncoder().encode(
        chunkStreamID: 2, messageTypeID: 4, messageStreamID: 0,
        timestamp: 11, payload: pingPayload)
      var decoder = RTMPChunkDecoder()
      var messages: [RTMPInboundMessage] = []
      let combined = first + ping
      for byte in combined {
        messages += try decoder.append(Data([byte]))
      }
      expectEqual(messages.count, 2)
      expectEqual(messages[0].payload, firstPayload)
      expectEqual(messages[1].typeID, 4)
      expectEqual(messages[1].payload, pingPayload)
    }

    @Test("LUB-1016: Inbound decoder rejects compressed headers without state")
    func inboundDecoderRejectsCompressedHeadersWithoutState() {
      var formatOne = Data([0x43])
      formatOne.appendUInt24(0)
      formatOne.appendUInt24(1)
      formatOne.append(20)
      formatOne.append(0)
      var formatOneDecoder = RTMPChunkDecoder()
      #expect(throws: YouTubeRTMPSError.self) {
        try formatOneDecoder.append(formatOne)
      }

      var formatTwoDecoder = RTMPChunkDecoder()
      #expect(throws: YouTubeRTMPSError.self) {
        try formatTwoDecoder.append(Data([0x83, 0, 0, 0]))
      }
    }

    @Test("LUB-1016: Chunk encoder rejects oversized messages")
    func chunkEncoderRejectsOversizedMessages() {
      #expect(throws: YouTubeRTMPSError.self) {
        try RTMPChunkEncoder().encode(
          chunkStreamID: 3, messageTypeID: 20, messageStreamID: 0,
          timestamp: 0, payload: Data(count: 0x0100_0000))
      }
    }

    @Test("LUB-1016: Destination requires secure shape") func destinationRequiresSecureShape()
      throws
    {
      _ = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmp://example.com/live")),
          streamName: "secret")
      }
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com")),
          streamName: "secret")
      }
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2/extra")),
          streamName: "secret")
      }
    }

    @Test("LUB-1016: Destination descriptions redact stream names")
    func destinationDescriptionsRedactStreamNames() throws {
      let destination = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      expectEqual(String(describing: destination).contains("secret"), false)
      expectEqual(String(reflecting: destination).contains("secret"), false)
    }

    @Test("LUB-1016: Dual destinations require different stream names")
    func dualDestinationsRequireDifferentStreamNames() throws {
      let primary = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      let backup = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://b.rtmps.youtube.com/live2")),
        streamName: "secret")
      #expect(throws: YouTubeRTMPSError.self) {
        try YouTubeDualRTMPSDestinations(landscape: primary, portrait: backup)
      }
    }
  }
}
