// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMPFormat
import Testing

@Suite struct FLVPacketEncoderTests {
  static let configuration = AVCDecoderConfiguration(
    sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A, 0xAC]), pictureParameterSet: Data([0x68]),
    nalUnitHeaderLength: 4)

  static func frame(
    decode: Int64, presentation: Int64, isKeyFrame: Bool, data: Data = Data([9])
  ) -> AVCFrame {
    AVCFrame(
      avccData: data, decodeTimeMilliseconds: decode, presentationTimeMilliseconds: presentation,
      isKeyFrame: isKeyFrame)
  }

  struct MultitrackCase: Sendable, CustomTestStringConvertible {
    var packet: String
    var trackID: UInt8
    var encode: @Sendable () throws -> FLVPacket
    var header: [UInt8]
    var testDescription: String { "\(packet) of track \(trackID)" }

    static let avc1 = Array("avc1".utf8)

    static let all = [
      MultitrackCase(
        packet: "sequence start", trackID: 2,
        encode: { try FLVPacketEncoder.multitrackAVCSequenceStart(configuration, trackID: 2) },
        header: [0x96, 0x00] + avc1 + [2, 1, 0x64, 0, 0x2A]),
      MultitrackCase(
        packet: "key frame without CTO", trackID: 2,
        encode: {
          try FLVPacketEncoder.video(
            frame(decode: 40, presentation: 40, isKeyFrame: true), trackID: 2)
        },
        header: [0x96, 0x03] + avc1 + [2, 9]),
      MultitrackCase(
        packet: "inter frame with CTO", trackID: 2,
        encode: {
          try FLVPacketEncoder.video(
            frame(decode: 40, presentation: 50, isKeyFrame: false), trackID: 2)
        },
        header: [0xA6, 0x01] + avc1 + [2, 0, 0, 10, 9]),
      MultitrackCase(
        packet: "key frame", trackID: 0,
        encode: {
          try FLVPacketEncoder.video(
            frame(decode: 40, presentation: 40, isKeyFrame: true), trackID: 0)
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

  @Test("LUB-1016: Metadata is an onMetaData script data frame")
  func metadataIsAnOnMetaDataScriptDataFrame() {
    let packet = FLVPacketEncoder.metadata([("width", .number(1_920))])
    #expect(packet.typeID == 18)
    #expect(packet.timestamp == 0)
    let expected =
      AMF0Encoder.encode(.string("@setDataFrame")) + AMF0Encoder.encode(.string("onMetaData"))
      + Data([8, 0, 0, 0, 1, 0, 5]) + Data("width".utf8) + AMF0Encoder.encode(.number(1_920))
      + Data([0, 0, 9])
    #expect(packet.payload == expected)
  }

  @Test("LUB-1016: Avc sequence header contains parameter sets")
  func avcSequenceHeaderContainsParameterSets() throws {
    let packet = try FLVPacketEncoder.avcSequenceHeader(
      AVCDecoderConfiguration(
        sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A, 0xAC]),
        pictureParameterSet: Data([0x68, 0xEE, 0x3C, 0x80]), nalUnitHeaderLength: 4))
    #expect(packet.typeID == 9)
    #expect(packet.timestamp == 0)
    #expect(packet.payload.prefix(5) == Data([0x17, 0, 0, 0, 0]))
    #expect(packet.payload.suffix(8) == Data([0x68, 0xEE, 0x3C, 0x80, 0xFD, 0xF8, 0xF8, 0]))
  }

  @Test("LUB-1016: Avc sequence header accepts sliced parameter sets")
  func avcSequenceHeaderAcceptsSlicedParameterSets() throws {
    let storage = Data([0xFF, 0x67, 0x64, 0, 0x2A, 0xAC])
    let packet = try FLVPacketEncoder.avcSequenceHeader(
      AVCDecoderConfiguration(
        sequenceParameterSet: storage[1...], pictureParameterSet: Data([0x68, 0xEE]),
        nalUnitHeaderLength: 4))
    #expect(packet.payload.contains(0x67))
  }

  @Test("LUB-1016: Avc sequence header requires 4-byte NAL unit lengths")
  func avcSequenceHeaderRequiresFourByteNALUnitLengths() {
    #expect(throws: RTMPFormatError.invalidAVCConfiguration) {
      try FLVPacketEncoder.avcSequenceHeader(
        AVCDecoderConfiguration(
          sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A, 0xAC]),
          pictureParameterSet: Data([0x68]),
          nalUnitHeaderLength: 2))
    }
  }

  @Test("LUB-1016: Video uses DTS and signed composition time")
  func videoUsesDTSAndSignedCompositionTime() throws {
    let packet = try FLVPacketEncoder.video(
      Self.frame(
        decode: 1_000, presentation: 1_033, isKeyFrame: true, data: Data([0, 0, 0, 1, 0x65])))
    #expect(packet.timestamp == 1_000)
    #expect(packet.payload.prefix(5) == Data([0x17, 1, 0, 0, 33]))
  }

  @Test("LUB-1016: AAC packets use sequence and raw packet types")
  func aacPacketsUseSequenceAndRawPacketTypes() throws {
    let header = try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: Data([0x11, 0x90]))
    let sample = try FLVPacketEncoder.audio(
      rawAAC: Data([1, 2, 3]), presentationTimeMilliseconds: 24)
    #expect(header.payload == Data([0xAF, 0, 0x11, 0x90]))
    #expect(sample.payload == Data([0xAF, 1, 1, 2, 3]))
    #expect(sample.timestamp == 24)
  }

  @Test("LUB-1016: Rejects empty AAC configuration")
  func rejectsEmptyAACConfiguration() {
    #expect(throws: RTMPFormatError.emptyAudioSpecificConfig) {
      try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: Data())
    }
  }

  @Test("LUB-1016: Rejects empty AAC sample")
  func rejectsEmptyAACSample() {
    #expect(throws: RTMPFormatError.emptyAACFrame) {
      try FLVPacketEncoder.audio(rawAAC: Data(), presentationTimeMilliseconds: 0)
    }
  }

  @Test("LUB-1016: Rejects out of range timestamps")
  func rejectsOutOfRangeTimestamps() {
    #expect(throws: RTMPFormatError.invalidTimestamp) {
      try FLVPacketEncoder.video(Self.frame(decode: -1, presentation: -1, isKeyFrame: false))
    }
  }

  @Test("LUB-1016: Timestamps wrap at u int32 boundary")
  func timestampsWrapAtUInt32Boundary() throws {
    let packet = try FLVPacketEncoder.audio(
      rawAAC: Data([1]), presentationTimeMilliseconds: Int64(UInt32.max) + 1)
    #expect(packet.timestamp == 0)
  }

  @Test("LUB-1016: Rejects overflowing composition time")
  func rejectsOverflowingCompositionTime() {
    #expect(throws: RTMPFormatError.invalidTimestamp) {
      try FLVPacketEncoder.video(Self.frame(decode: 1, presentation: .min, isKeyFrame: true))
    }
  }
}
