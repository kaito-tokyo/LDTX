// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct FLVPacketEncoderUnitTestSuite {
    struct MultitrackCase: Sendable, CustomTestStringConvertible {
      var packet: String
      var trackID: UInt8
      var encode: @Sendable () throws -> FLVPacket
      var header: [UInt8]
      var testDescription: String { "\(packet) of track \(trackID)" }

      static let format = YouTubeRTMPSVideoFormat(
        sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A]), pictureParameterSet: Data([0x68]))
      static let avc1 = Array("avc1".utf8)

      static let all = [
        MultitrackCase(
          packet: "sequence start", trackID: 2,
          encode: { try FLVPacketEncoder.multitrackAVCSequenceStart(format, trackID: 2) },
          header: [0x96, 0x00] + avc1 + [2, 1, 0x64, 0, 0x2A]),
        MultitrackCase(
          packet: "key frame without CTO", trackID: 2,
          encode: {
            try FLVPacketEncoder.video(
              .init(
                avccData: Data([9]), presentationTime: .init(milliseconds: 40),
                decodeTime: .init(milliseconds: 40), isKeyFrame: true), trackID: 2)
          },
          header: [0x96, 0x03] + avc1 + [2, 9]),
        MultitrackCase(
          packet: "inter frame with CTO", trackID: 2,
          encode: {
            try FLVPacketEncoder.video(
              .init(
                avccData: Data([9]), presentationTime: .init(milliseconds: 50),
                decodeTime: .init(milliseconds: 40), isKeyFrame: false), trackID: 2)
          },
          header: [0xA6, 0x01] + avc1 + [2, 0, 0, 10, 9]),
        MultitrackCase(
          packet: "key frame", trackID: 0,
          encode: {
            try FLVPacketEncoder.video(
              .init(
                avccData: Data([9]), presentationTime: .init(milliseconds: 40),
                decodeTime: .init(milliseconds: 40), isKeyFrame: true), trackID: 0)
          },
          header: [0x17, 0x01, 0, 0, 0, 9]),
      ]
    }

    @Test(
      "LUB-1016: Package additional H.264 tracks as Enhanced RTMP multitrack",
      arguments: MultitrackCase.all)
    func packageAdditionalTracksAsMultitrack(_ testCase: MultitrackCase) throws {
      let packet = try testCase.encode()
      #expect(packet.typeID == 9)
      #expect(Array(packet.payload.prefix(testCase.header.count)) == testCase.header)
    }

    @Test("LUB-1016: Metadata describes the media without destination data")
    func metadataDescribesTheMediaWithoutDestinationData() {
      let packet = FLVPacketEncoder.metadata(
        videoFormat: YouTubeRTMPSVideoFormat(
          sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A]),
          pictureParameterSet: Data([0x68, 0xEE]),
          width: 1_920,
          height: 1_080,
          frameRate: 60,
          bitRate: 12_000_000),
        audioFormat: YouTubeRTMPSAudioFormat(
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

    @Test("LUB-1016: Avc sequence header contains parameter sets")
    func avcSequenceHeaderContainsParameterSets() throws {
      let packet = try FLVPacketEncoder.avcSequenceHeader(
        YouTubeRTMPSVideoFormat(
          sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A]),
          pictureParameterSet: Data([0x68, 0xEE, 0x3C, 0x80])))
      expectEqual(packet.typeID, 9)
      expectEqual(packet.timestamp, 0)
      expectEqual(packet.payload.prefix(5), Data([0x17, 0, 0, 0, 0]))
      expectEqual(packet.payload.suffix(4), Data([0x68, 0xEE, 0x3C, 0x80]))
    }

    @Test("LUB-1016: Avc sequence header accepts sliced parameter sets")
    func avcSequenceHeaderAcceptsSlicedParameterSets() throws {
      let storage = Data([0xFF, 0x67, 0x64, 0, 0x2A])
      let sps = storage[1...]
      let format = YouTubeRTMPSVideoFormat(
        sequenceParameterSet: sps, pictureParameterSet: Data([0x68, 0xEE]))
      let packet = try FLVPacketEncoder.avcSequenceHeader(format)
      expectTrue(packet.payload.contains(0x67))
    }

    @Test("LUB-1016: Video uses DTS and signed composition time")
    func videoUsesDTSAndSignedCompositionTime() throws {
      let packet = try FLVPacketEncoder.video(
        YouTubeRTMPSVideoSample(
          avccData: Data([0, 0, 0, 1, 0x65]),
          presentationTime: YouTubeRTMPSTime(milliseconds: 1_033),
          decodeTime: YouTubeRTMPSTime(milliseconds: 1_000),
          isKeyFrame: true))
      expectEqual(packet.timestamp, 1_000)
      expectEqual(packet.payload.prefix(5), Data([0x17, 1, 0, 0, 33]))
    }

    @Test("LUB-1016: AAC packets use sequence and raw packet types")
    func aacPacketsUseSequenceAndRawPacketTypes() throws {
      let header = try FLVPacketEncoder.aacSequenceHeader(
        YouTubeRTMPSAudioFormat(audioSpecificConfig: Data([0x11, 0x90])))
      let sample = try FLVPacketEncoder.audio(
        YouTubeRTMPSAudioSample(
          rawAACData: Data([1, 2, 3]),
          presentationTime: YouTubeRTMPSTime(milliseconds: 24)))
      expectEqual(header.payload, Data([0xAF, 0, 0x11, 0x90]))
      expectEqual(sample.payload, Data([0xAF, 1, 1, 2, 3]))
      expectEqual(sample.timestamp, 24)
    }

    @Test("LUB-1016: Rejects empty AAC configuration") func rejectsEmptyAACConfiguration() {
      #expect(throws: YouTubeRTMPSError.self) {
        try FLVPacketEncoder.aacSequenceHeader(
          YouTubeRTMPSAudioFormat(audioSpecificConfig: Data()))
      }
    }

    @Test("LUB-1016: Rejects empty AAC sample") func rejectsEmptyAACSample() {
      #expect(throws: YouTubeRTMPSError.self) {
        try FLVPacketEncoder.audio(
          YouTubeRTMPSAudioSample(
            rawAACData: Data(), presentationTime: .init(milliseconds: 0)))
      }
    }

    @Test("LUB-1016: Rejects out of range timestamps") func rejectsOutOfRangeTimestamps() {
      #expect(throws: YouTubeRTMPSError.invalidTimestamp) {
        try FLVPacketEncoder.video(
          YouTubeRTMPSVideoSample(
            avccData: Data([1]),
            presentationTime: YouTubeRTMPSTime(milliseconds: -1),
            decodeTime: YouTubeRTMPSTime(milliseconds: -1),
            isKeyFrame: false))
      }
    }

    @Test("LUB-1016: Timestamps wrap at u int32 boundary") func timestampsWrapAtUInt32Boundary()
      throws
    {
      let packet = try FLVPacketEncoder.audio(
        YouTubeRTMPSAudioSample(
          rawAACData: Data([1]),
          presentationTime: .init(milliseconds: Int64(UInt32.max) + 1)))
      expectEqual(packet.timestamp, 0)
    }

    @Test("LUB-1016: Rejects overflowing composition time") func rejectsOverflowingCompositionTime()
    {
      #expect(throws: YouTubeRTMPSError.invalidTimestamp) {
        try FLVPacketEncoder.video(
          YouTubeRTMPSVideoSample(
            avccData: Data([0, 0, 0, 1, 0x65]),
            presentationTime: .init(milliseconds: .min), decodeTime: .init(milliseconds: 1),
            isKeyFrame: true))
      }
    }
  }
}
