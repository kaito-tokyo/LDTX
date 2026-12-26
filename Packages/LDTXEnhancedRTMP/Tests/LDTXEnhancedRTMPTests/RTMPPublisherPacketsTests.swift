// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXEnhancedRTMP
import LDTXEnhancedRTMPFormat
import Testing

extension RTMPPublisherTestSuite {
  @Suite
  struct RTMPPublisherPacketsTests {
    @Test("LUB-1016: Metadata describes the media without destination data")
    func metadataDescribesTheMediaWithoutDestinationData() {
      let packet = RTMPPublisherPackets.metadata(
        videoFormat: RTMPVideoFormat(
          sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A, 0xAC]),
          pictureParameterSet: Data([0x68, 0xEE]),
          width: 1_920,
          height: 1_080,
          frameRate: 60,
          bitRate: 12_000_000),
        audioFormat: RTMPAudioFormat(
          audioSpecificConfig: Data([0x11, 0x90]),
          sampleRate: 48_000,
          channelCount: 2,
          bitRate: 128_000))

      expectEqual(packet.typeID, 18)
      expectEqual(packet.timestamp, 0)
      expectTrue(packet.payload.range(of: Data("@setDataFrame".utf8)) != nil)
      expectTrue(packet.payload.range(of: Data("onMetaData".utf8)) != nil)
      expectTrue(packet.payload.range(of: Data("width".utf8)) != nil)
      expectTrue(packet.payload.range(of: Data("framerate".utf8)) != nil)
      let markerOffset = 1 + 2 + "@setDataFrame".utf8.count + 1 + 2 + "onMetaData".utf8.count
      expectEqual(packet.payload[markerOffset], 8)
      expectTrue(packet.payload.range(of: Data("secret".utf8)) == nil)
    }

    @Test("LUB-1016: Media packets carry the publisher's samples")
    func mediaPacketsCarryThePublishersSamples() throws {
      let video = try RTMPPublisherPackets.video(
        RTMPVideoSample(
          avccData: Data([9]), presentationTime: .init(milliseconds: 50),
          decodeTime: .init(milliseconds: 40), isKeyFrame: false), trackID: 2)
      let audio = try RTMPPublisherPackets.audio(
        RTMPAudioSample(
          rawAACData: Data([1, 2]), presentationTime: .init(milliseconds: 24)))
      expectEqual(video.timestamp, 40)
      expectEqual(video.payload, Data([0xA6, 0x01]) + Data("avc1".utf8) + Data([2, 0, 0, 10, 9]))
      expectEqual(audio.timestamp, 24)
      expectEqual(audio.payload, Data([0xAF, 1, 1, 2]))
    }

    struct ErrorCase: Sendable, CustomTestStringConvertible {
      var format: RTMPFormatError
      var publisher: RTMPPublisherError
      var testDescription: String { "\(format)" }

      static let all = [
        ErrorCase(format: .invalidChunkSize, publisher: .protocolFailure("chunk size")),
        ErrorCase(format: .invalidChunkHeader, publisher: .protocolFailure("chunk header")),
        ErrorCase(format: .invalidChunkLength, publisher: .protocolFailure("chunk length")),
        ErrorCase(format: .messageTooLong, publisher: .protocolFailure("message length")),
        ErrorCase(format: .invalidTimestamp, publisher: .invalidTimestamp),
        ErrorCase(format: .invalidAVCConfiguration, publisher: .invalidVideoFormat),
        ErrorCase(format: .emptyAudioSpecificConfig, publisher: .protocolFailure("AAC format")),
        ErrorCase(format: .emptyAACFrame, publisher: .protocolFailure("AAC sample")),
        ErrorCase(format: .truncatedPacket, publisher: .protocolFailure("FLV packet")),
        ErrorCase(format: .unsupportedPacket, publisher: .protocolFailure("FLV packet")),
      ]
    }

    @Test("LUB-1016: Format errors keep their publisher errors", arguments: ErrorCase.all)
    func formatErrorsKeepTheirPublisherErrors(_ testCase: ErrorCase) {
      expectEqual(RTMPPublisherError(testCase.format), testCase.publisher)
    }

    @Test("LUB-1016: Packet errors are publisher errors")
    func packetErrorsArePublisherErrors() {
      #expect(throws: RTMPPublisherError.invalidTimestamp) {
        try RTMPPublisherPackets.video(
          RTMPVideoSample(
            avccData: Data([1]), presentationTime: .init(milliseconds: -1),
            decodeTime: .init(milliseconds: -1), isKeyFrame: false))
      }
      #expect(throws: RTMPPublisherError.protocolFailure("AAC format")) {
        try RTMPPublisherPackets.aacSequenceHeader(
          RTMPAudioFormat(audioSpecificConfig: Data()))
      }
    }
  }
}
