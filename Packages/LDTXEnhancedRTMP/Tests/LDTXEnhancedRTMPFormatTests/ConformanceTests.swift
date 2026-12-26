// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMPFormat
import Testing

/// Round trips and byte vectors for the rows of `docs/conformance.md`. Expected bytes come from
/// the specification tables, not from the encoder.
@Suite struct ConformanceTests {
  static let configuration = AVCDecoderConfiguration(
    sequenceParameterSet: Data([0x67, 0x64, 0x00, 0x1F, 0xAC]),
    pictureParameterSet: Data([0x68, 0xEE, 0x3C, 0x80]), nalUnitHeaderLength: 4)

  static func frame(decode: Int64, presentation: Int64, isKeyFrame: Bool) -> AVCFrame {
    AVCFrame(
      avccData: Data([0, 0, 0, 2, 0x65, 0x88]), decodeTimeMilliseconds: decode,
      presentationTimeMilliseconds: presentation, isKeyFrame: isKeyFrame)
  }

  @Test("FMT-1: Media and script data use message types 8, 9 and 18")
  func mediaAndScriptDataUseTheirMessageTypes() throws {
    #expect(
      try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: Data([0x11, 0x90])).typeID == 8)
    #expect(try FLVPacketEncoder.avcSequenceHeader(Self.configuration).typeID == 9)
    #expect(FLVPacketEncoder.metadata([]).typeID == 18)
  }

  @Test("FMT-6: AMF0 values round-trip with their markers")
  func amf0ValuesRoundTrip() {
    let values: [AMF0Value] = [
      .number(1.5), .boolean(true), .string("onStatus"), .null,
      .object([("code", .string("NetStream.Publish.Start")), ("level", .number(0))]),
      .ecmaArray([("width", .number(1_920)), ("stereo", .boolean(true))]),
    ]
    let data = AMF0Encoder.encode(values)
    #expect(AMF0Decoder.decode(data) == values)
    // ECMA array: marker 8, UI32 count, entries, then the object end marker 0x00 0x00 0x09.
    #expect(
      AMF0Encoder.encode(.ecmaArray([("a", .null)]))
        == Data([8, 0, 0, 0, 1, 0, 1, 0x61, 5, 0, 0, 9]))
  }

  @Test("FMT-7: Legacy AAC packets carry SoundFormat 10 and their AACPacketType")
  func legacyAACPacketsRoundTrip() throws {
    let header = try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: Data([0x11, 0x90]))
    let frame = try FLVPacketEncoder.audio(
      rawAAC: Data([1, 2, 3]), presentationTimeMilliseconds: 21)
    // 0xAF: SoundFormat 10 (AAC), SoundRate 3, SoundSize 1, SoundType 1.
    #expect(header.payload.prefix(2) == Data([0xAF, 0]))
    #expect(frame.payload.prefix(2) == Data([0xAF, 1]))
    #expect(
      try FLVPacketDecoder.decode(header)
        == .aacSequenceStart(trackID: nil, audioSpecificConfig: Data([0x11, 0x90])))
    #expect(try FLVPacketDecoder.decode(frame) == .aacFrame(trackID: nil, rawAAC: Data([1, 2, 3])))
  }

  struct VideoCase: Sendable, CustomTestStringConvertible {
    var name: String
    var trackID: UInt8
    var frame: AVCFrame
    var header: [UInt8]
    var testDescription: String { name }

    static let avc1 = Array("avc1".utf8)

    static let all = [
      // FMT-8: legacy FrameType | CodecID 7, AVCPacketType 1, SI24 CompositionTime.
      VideoCase(
        name: "legacy key frame, positive CTO", trackID: 0,
        frame: ConformanceTests.frame(decode: 100, presentation: 133, isKeyFrame: true),
        header: [0x17, 0x01, 0x00, 0x00, 0x21]),
      VideoCase(
        name: "legacy inter frame, negative CTO", trackID: 0,
        frame: ConformanceTests.frame(decode: 100, presentation: 67, isKeyFrame: false),
        header: [0x27, 0x01, 0xFF, 0xFF, 0xDF]),
      // FMT-10, FMT-11, FMT-14: IsExVideoHeader | FrameType | Multitrack (6), OneTrack (0) |
      // packet type, FourCC, UI8 track ID, then SI24 CTO only for CodedFrames.
      VideoCase(
        name: "multitrack inter frame, CodedFrames", trackID: 3,
        frame: ConformanceTests.frame(decode: 100, presentation: 67, isKeyFrame: false),
        header: [0xA6, 0x01] + avc1 + [3, 0xFF, 0xFF, 0xDF]),
      VideoCase(
        name: "multitrack key frame, CodedFramesX", trackID: 1,
        frame: ConformanceTests.frame(decode: 100, presentation: 100, isKeyFrame: true),
        header: [0x96, 0x03] + avc1 + [1]),
    ]
  }

  @Test(
    "FMT-8, FMT-10, FMT-11, FMT-14: Video frames round-trip with their headers",
    arguments: VideoCase.all)
  func videoFramesRoundTrip(_ testCase: VideoCase) throws {
    let packet = try FLVPacketEncoder.video(testCase.frame, trackID: testCase.trackID)
    #expect(packet.timestamp == 100)
    #expect(Array(packet.payload.prefix(testCase.header.count)) == testCase.header)
    #expect(packet.payload.dropFirst(testCase.header.count) == testCase.frame.avccData)
    let offset = testCase.frame.presentationTimeMilliseconds - testCase.frame.decodeTimeMilliseconds
    #expect(
      try FLVPacketDecoder.decode(packet)
        == .avcFrame(
          trackID: testCase.trackID == 0 ? nil : testCase.trackID,
          isKeyFrame: testCase.frame.isKeyFrame, compositionTimeOffset: Int32(offset),
          avccData: testCase.frame.avccData))
  }

  @Test("FMT-9, FMT-13: Sequence starts carry the AVC decoder configuration record")
  func sequenceStartsCarryTheConfigurationRecord() throws {
    let legacy = try FLVPacketEncoder.avcSequenceHeader(Self.configuration)
    let multitrack = try FLVPacketEncoder.multitrackAVCSequenceStart(Self.configuration, trackID: 2)
    // ISO/IEC 14496-15: version 1, profile, compatibility, level, 0xFF (4-byte lengths),
    // 0xE1 (one SPS), UI16 length, SPS, one PPS, UI16 length, PPS, then for High profile 4:2:0,
    // 8-bit luma, 8-bit chroma and no SPS extension, with the reserved bits set.
    let record: [UInt8] =
      [1, 0x64, 0x00, 0x1F, 0xFF, 0xE1, 0, 5, 0x67, 0x64, 0x00, 0x1F, 0xAC]
      + [1, 0, 4, 0x68, 0xEE, 0x3C, 0x80] + [0xFD, 0xF8, 0xF8, 0]
    #expect(Array(legacy.payload) == [0x17, 0, 0, 0, 0] + record)
    #expect(Array(multitrack.payload) == [0x96, 0x00] + Array("avc1".utf8) + [2] + record)
    #expect(
      try FLVPacketDecoder.decode(legacy)
        == .avcSequenceStart(trackID: nil, configuration: Self.configuration))
    #expect(
      try FLVPacketDecoder.decode(multitrack)
        == .avcSequenceStart(trackID: 2, configuration: Self.configuration))
  }

  struct SampleFormatCase: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var sps: [UInt8]
    var fields: [UInt8]

    static let all = [
      // As VideoToolbox writes it for a 1080x1920 High profile stream.
      SampleFormatCase(
        testDescription: "VideoToolbox High",
        sps: [0x67, 0x64, 0x00, 0x2A, 0xAC, 0x56, 0x80, 0x44, 0x03, 0xC7, 0x97, 0x40],
        fields: [0xFD, 0xF8, 0xF8, 0]),
      // ue(0), ue(2), ue(2), ue(2): 1 011 011 011.
      SampleFormatCase(
        testDescription: "High 4:2:2, 10-bit", sps: [0x67, 122, 0x00, 0x2A, 0xB6, 0xC0],
        fields: [0xFE, 0xFA, 0xFA, 0]),
      SampleFormatCase(
        testDescription: "Main has no such fields", sps: [0x67, 0x4D, 0x00, 0x2A, 0xAC],
        fields: []),
    ]
  }

  @Test(
    "FMT-9: Records of High profiles end with the sample format", arguments: SampleFormatCase.all)
  func highProfileRecordsCarryTheSampleFormat(_ testCase: SampleFormatCase) throws {
    let pps: [UInt8] = [0x68, 0xEE, 0x3C, 0xB0]
    let configuration = AVCDecoderConfiguration(
      sequenceParameterSet: Data(testCase.sps), pictureParameterSet: Data(pps),
      nalUnitHeaderLength: 4)
    let packet = try FLVPacketEncoder.avcSequenceHeader(configuration)
    // 5 tag bytes, 6 record bytes, UI16 length and SPS, then the PPS count.
    let afterSPS = packet.payload.dropFirst(5 + 6 + 2 + testCase.sps.count)
    #expect(Array(afterSPS) == [1, 0, 4] + pps + testCase.fields)
    #expect(
      try FLVPacketDecoder.decode(packet)
        == .avcSequenceStart(trackID: nil, configuration: configuration))
  }

  @Test(
    "FMT-9: A High profile SPS without a readable sample format is rejected",
    arguments: [
      [0x67, 0x64, 0x00, 0x2A], [0x67, 0x64, 0x00, 0x2A, 0x00], [0x67, 0x64, 0x00, 0x2A, 0x84],
      // chroma_format_idc 4: 1 00101.
      [0x67, 0x64, 0x00, 0x2A, 0x97],
    ] as [[UInt8]])
  func unreadableHighProfileSPSIsRejected(_ sps: [UInt8]) {
    #expect(throws: RTMPFormatError.invalidAVCConfiguration) {
      try FLVPacketEncoder.avcSequenceHeader(
        AVCDecoderConfiguration(
          sequenceParameterSet: Data(sps), pictureParameterSet: Data([0x68]),
          nalUnitHeaderLength: 4))
    }
  }

  @Test("FMT-9: The decoder accepts a High profile record without the sample format")
  func decoderAcceptsRecordsWithoutTheSampleFormat() throws {
    let packet = try FLVPacketEncoder.avcSequenceHeader(Self.configuration)
    let older = FLVPacket(typeID: 9, timestamp: 0, payload: packet.payload.dropLast(4))
    #expect(
      try FLVPacketDecoder.decode(older)
        == .avcSequenceStart(trackID: nil, configuration: Self.configuration))
  }

  @Test("FMT-12, FMT-15: Track 0 is legacy and every other track names itself")
  func trackZeroIsLegacyAndOtherTracksNameThemselves() throws {
    for trackID: UInt8 in 0...4 {
      let packet = try FLVPacketEncoder.video(
        Self.frame(decode: 0, presentation: 0, isKeyFrame: true), trackID: trackID)
      let isExHeader = packet.payload[0] & 0x80 != 0
      #expect(isExHeader == (trackID != 0))
      if trackID != 0 { #expect(packet.payload[6] == trackID) }
    }
  }

  @Test("FMT-11, FMT-16: Unknown or nested signaling fails in a controlled way")
  func unknownSignalingFails() {
    let cases: [(String, FLVPacket)] = [
      (
        "multitrack inside multitrack",
        FLVPacket(
          typeID: 9, timestamp: 0, payload: Data([0x96, 0x06]) + Data("avc1".utf8) + Data([1]))
      ),
      (
        "ManyTracks",
        FLVPacket(
          typeID: 9, timestamp: 0,
          payload: Data([0x96, 0x10]) + Data("avc1".utf8) + Data([1, 0, 0, 0]))
      ),
      ("ModEx", FLVPacket(typeID: 9, timestamp: 0, payload: Data([0x97, 0x00, 0x00, 0x00, 0x01]))),
      (
        "hvc1",
        FLVPacket(
          typeID: 9, timestamp: 0,
          payload: Data([0x96, 0x01]) + Data("hvc1".utf8) + Data([1, 0, 0, 0]))
      ),
      ("legacy VP6", FLVPacket(typeID: 9, timestamp: 0, payload: Data([0x14, 0x00]))),
      (
        "enhanced audio",
        FLVPacket(typeID: 8, timestamp: 0, payload: Data([0x90]) + Data("mp4a".utf8))
      ),
      (
        "audio multitrack inside multitrack",
        FLVPacket(
          typeID: 8, timestamp: 0, payload: Data([0x95, 0x05]) + Data("mp4a".utf8) + Data([1]))
      ),
      (
        "audio ManyTracks",
        FLVPacket(
          typeID: 8, timestamp: 0,
          payload: Data([0x95, 0x11]) + Data("mp4a".utf8) + Data([1, 0, 0, 0]))
      ),
      (
        "Opus",
        FLVPacket(
          typeID: 8, timestamp: 0, payload: Data([0x95, 0x01]) + Data("Opus".utf8) + Data([1]))
      ),
      ("unknown message type", FLVPacket(typeID: 15, timestamp: 0, payload: Data())),
    ]
    for (name, packet) in cases {
      #expect(throws: RTMPFormatError.unsupportedPacket, "\(name)") {
        try FLVPacketDecoder.decode(packet)
      }
    }
    #expect(throws: RTMPFormatError.truncatedPacket) {
      try FLVPacketDecoder.decode(
        FLVPacket(typeID: 9, timestamp: 0, payload: Data([0x96, 0x01, 0x61])))
    }
  }

  @Test("FMT-17: Metadata is onMetaData with one ECMA array argument")
  func metadataRoundTrips() throws {
    let properties: [(String, AMF0Value)] = [
      ("width", .number(1_920)), ("videocodecid", .number(7)), ("encoder", .string("LDTX")),
    ]
    let packet = FLVPacketEncoder.metadata(properties)
    #expect(try FLVPacketDecoder.decode(packet) == .metadata(properties))
    #expect(
      AMF0Decoder.decode(packet.payload)
        == [.string("@setDataFrame"), .string("onMetaData"), .ecmaArray(properties)])
  }

  @Test("FMT-6: AMF0 strict arrays carry a UI32 count and their values")
  func amf0StrictArraysRoundTrip() {
    let value = AMF0Value.strictArray([.string("avc1"), .number(2)])
    let data = AMF0Encoder.encode(value)
    #expect(Array(data.prefix(5)) == [10, 0, 0, 0, 2])
    #expect(AMF0Decoder.decode(data) == [value])
    // A count larger than the remaining bytes fails instead of allocating.
    #expect(AMF0Decoder.decode(Data([10, 0xFF, 0xFF, 0xFF, 0xFF, 5])) == nil)
  }

  @Test("FMT-18: A FourCC codec ID is the big-endian number of its four bytes")
  func fourCCMetadataNumbers() {
    #expect(FourCC("Opus")?.metadataNumber == 1_332_770_163)
    #expect(FourCC.avc1.metadataNumber == 0x6176_6331)
    #expect(FourCC("avc") == nil)
    #expect(FourCC("avc1x") == nil)
  }

  @Test("FMT-19: Track info maps describe each non-default track by trackId")
  func trackIdInfoMapsAreKeyedByTrackID() {
    let map = FLVTrackMetadata.trackIdInfoMap([
      (trackID: 1, properties: [("width", .number(1_280))]),
      (trackID: 2, properties: [("width", .number(640))]),
    ])
    #expect(
      map
        == .object([
          ("1", .object([("width", .number(1_280))])),
          ("2", .object([("width", .number(640))])),
        ]))
  }

  @Test("FMT-20, FMT-21: Connect declares FourCC codecs and extended capabilities")
  func connectDeclaresFourCCsAndCapsEx() {
    let capabilities = EnhancedRTMPCapabilities(
      videoFourCCs: [(.avc1, .canEncode)], audioFourCCs: [(.mp4a, [.canEncode, .canDecode])],
      capsEx: .multitrack)
    let properties = capabilities.connectProperties
    #expect(
      properties.map(\.0) == ["fourCcList", "videoFourCcInfoMap", "audioFourCcInfoMap", "capsEx"])
    #expect(properties[0].1 == .strictArray([.string("avc1"), .string("mp4a")]))
    #expect(properties[1].1 == .object([("avc1", .number(2))]))
    #expect(properties[2].1 == .object([("mp4a", .number(3))]))
    #expect(properties[3].1 == .number(2))
    #expect(EnhancedRTMPCapabilities().connectProperties.isEmpty)
  }

  @Test("FMT-22: Additional AAC tracks are Multitrack OneTrack packets with mp4a and their trackId")
  func multitrackAACPackets() throws {
    let asc = Data([0x11, 0x90])
    let start = try FLVPacketEncoder.multitrackAACSequenceStart(
      audioSpecificConfig: asc, trackID: 1)
    // SoundFormat 9 (ExHeader) | AudioPacketType 5 (Multitrack); OneTrack (0) | SequenceStart (0).
    #expect(start.typeID == 8)
    #expect(start.payload == Data([0x95, 0x00]) + Data("mp4a".utf8) + Data([1]) + asc)
    #expect(
      try FLVPacketDecoder.decode(start) == .aacSequenceStart(trackID: 1, audioSpecificConfig: asc))
    let frame = try FLVPacketEncoder.audio(
      rawAAC: Data([1, 2, 3]), presentationTimeMilliseconds: 21, trackID: 2)
    // OneTrack (0) | CodedFrames (1).
    #expect(frame.timestamp == 21)
    #expect(frame.payload == Data([0x95, 0x01]) + Data("mp4a".utf8) + Data([2, 1, 2, 3]))
    #expect(try FLVPacketDecoder.decode(frame) == .aacFrame(trackID: 2, rawAAC: Data([1, 2, 3])))
    #expect(throws: RTMPFormatError.emptyAudioSpecificConfig) {
      try FLVPacketEncoder.multitrackAACSequenceStart(audioSpecificConfig: Data(), trackID: 1)
    }
    #expect(throws: RTMPFormatError.emptyAACFrame) {
      try FLVPacketEncoder.audio(rawAAC: Data(), presentationTimeMilliseconds: 0, trackID: 1)
    }
  }
}
