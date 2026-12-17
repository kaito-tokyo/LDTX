// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What an FLV packet carries, as far as this module writes packets: legacy AVC and AAC, Enhanced
/// RTMP v2 multitrack `avc1` video and `mp4a` audio, and `onMetaData` script data.
///
/// A `trackID` of `nil` marks a legacy packet, which carries the default track (track 0) without
/// signaling it.
public enum FLVPacketContent: Equatable, Sendable {
  case avcSequenceStart(trackID: UInt8?, configuration: AVCDecoderConfiguration)
  case avcFrame(
    trackID: UInt8?, isKeyFrame: Bool, compositionTimeOffset: Int32, avccData: Data)
  /// AVC end of sequence. This module does not write it, but FFmpeg ends its FLV files with it.
  case avcSequenceEnd(trackID: UInt8?)
  case aacSequenceStart(trackID: UInt8?, audioSpecificConfig: Data)
  case aacFrame(trackID: UInt8?, rawAAC: Data)
  case metadata([(String, AMF0Value)])

  public static func == (lhs: FLVPacketContent, rhs: FLVPacketContent) -> Bool {
    switch (lhs, rhs) {
    case (.avcSequenceStart(let lt, let lc), .avcSequenceStart(let rt, let rc)):
      lt == rt && lc == rc
    case (.avcFrame(let lt, let lk, let lo, let ld), .avcFrame(let rt, let rk, let ro, let rd)):
      lt == rt && lk == rk && lo == ro && ld == rd
    case (.avcSequenceEnd(let lhs), .avcSequenceEnd(let rhs)): lhs == rhs
    case (.aacSequenceStart(let lt, let lc), .aacSequenceStart(let rt, let rc)):
      lt == rt && lc == rc
    case (.aacFrame(let lt, let ld), .aacFrame(let rt, let rd)): lt == rt && ld == rd
    case (.metadata(let lhs), .metadata(let rhs)): AMF0Value.ecmaArray(lhs) == .ecmaArray(rhs)
    default: false
    }
  }
}

/// Reads the FLV packets this module writes, so that tests can check every field the
/// specification defines rather than byte prefixes. Anything else is rejected with
/// `RTMPFormatError.unsupportedPacket`.
public enum FLVPacketDecoder {
  public static func decode(_ packet: FLVPacket) throws(RTMPFormatError) -> FLVPacketContent {
    var reader = ByteReader(packet.payload)
    switch packet.typeID {
    case 8: return try audio(&reader)
    case 9: return try video(&reader)
    case 18: return try metadata(packet.payload)
    default: throw .unsupportedPacket
    }
  }

  private static func audio(_ reader: inout ByteReader) throws(RTMPFormatError) -> FLVPacketContent
  {
    let header = try reader.uint8()
    if header >> 4 == 9 {
      // ExAudioTagHeader: only Multitrack (5) with OneTrack (0) and `mp4a` is written here.
      guard header & 0x0F == 5 else { throw .unsupportedPacket }
      let multitrack = try reader.uint8()
      let packetType = multitrack & 0x0F
      guard multitrack >> 4 == 0, packetType != 5 else { throw .unsupportedPacket }
      guard try reader.bytes(4) == Data("mp4a".utf8) else { throw .unsupportedPacket }
      let trackID = try reader.uint8()
      switch packetType {
      case 0: return .aacSequenceStart(trackID: trackID, audioSpecificConfig: reader.rest())
      case 1: return .aacFrame(trackID: trackID, rawAAC: reader.rest())
      default: throw .unsupportedPacket
      }
    }
    // SoundFormat 10 (AAC); for AAC the legacy FLV specification fixes SoundRate to 3 (44 kHz),
    // SoundSize to 1 (16-bit) and SoundType to 1 (stereo) whatever the actual stream is.
    guard header == 0xAF else { throw .unsupportedPacket }
    switch try reader.uint8() {
    case 0: return .aacSequenceStart(trackID: nil, audioSpecificConfig: reader.rest())
    case 1: return .aacFrame(trackID: nil, rawAAC: reader.rest())
    default: throw .unsupportedPacket
    }
  }

  private static func video(_ reader: inout ByteReader) throws(RTMPFormatError) -> FLVPacketContent
  {
    let first = try reader.uint8()
    let isExHeader = first & 0x80 != 0
    let frameType = (first >> 4) & 0x07
    guard frameType == 1 || frameType == 2 else { throw .unsupportedPacket }
    let isKeyFrame = frameType == 1
    let low = first & 0x0F
    guard isExHeader else {
      // Legacy VideoTagHeader: CodecID 7 (AVC), AVCPacketType, SI24 CompositionTime.
      guard low == 7 else { throw .unsupportedPacket }
      let packetType = try reader.uint8()
      let composition = try reader.int24()
      switch packetType {
      case 0:
        return .avcSequenceStart(
          trackID: nil, configuration: try avcConfiguration(reader.rest()))
      case 1:
        return .avcFrame(
          trackID: nil, isKeyFrame: isKeyFrame, compositionTimeOffset: composition,
          avccData: reader.rest())
      case 2:
        return .avcSequenceEnd(trackID: nil)
      default:
        throw .unsupportedPacket
      }
    }
    // ExVideoTagHeader: only Multitrack (6) with OneTrack (0) and `avc1` is written here.
    guard low == 6 else { throw .unsupportedPacket }
    let multitrack = try reader.uint8()
    let multitrackType = multitrack >> 4
    let packetType = multitrack & 0x0F
    guard multitrackType == 0, packetType != 6 else { throw .unsupportedPacket }
    guard try reader.bytes(4) == Data("avc1".utf8) else { throw .unsupportedPacket }
    let trackID = try reader.uint8()
    switch packetType {
    case 0:
      return .avcSequenceStart(
        trackID: trackID, configuration: try avcConfiguration(reader.rest()))
    case 1:
      let composition = try reader.int24()
      return .avcFrame(
        trackID: trackID, isKeyFrame: isKeyFrame, compositionTimeOffset: composition,
        avccData: reader.rest())
    case 3:
      return .avcFrame(
        trackID: trackID, isKeyFrame: isKeyFrame, compositionTimeOffset: 0,
        avccData: reader.rest())
    case 2:
      return .avcSequenceEnd(trackID: trackID)
    default:
      throw .unsupportedPacket
    }
  }

  /// ISO/IEC 14496-15 AVCDecoderConfigurationRecord with one SPS and one PPS.
  private static func avcConfiguration(
    _ data: Data
  ) throws(RTMPFormatError) -> AVCDecoderConfiguration {
    var reader = ByteReader(data)
    guard try reader.uint8() == 1 else { throw .unsupportedPacket }
    _ = try reader.bytes(3)  // profile, compatibility, level: copies of SPS bytes 1...3
    let nalUnitHeaderLength = Int(try reader.uint8() & 0x03) + 1
    guard try reader.uint8() & 0x1F == 1 else { throw .unsupportedPacket }
    let sps = try reader.bytes(Int(try reader.uint16()))
    guard try reader.uint8() == 1 else { throw .unsupportedPacket }
    let pps = try reader.bytes(Int(try reader.uint16()))
    return AVCDecoderConfiguration(
      sequenceParameterSet: sps, pictureParameterSet: pps,
      nalUnitHeaderLength: nalUnitHeaderLength)
  }

  /// `[@setDataFrame,] onMetaData, ECMA array`, as sent over RTMP or stored in an FLV file.
  private static func metadata(_ data: Data) throws(RTMPFormatError) -> FLVPacketContent {
    guard var values = AMF0Decoder.decode(data) else { throw .truncatedPacket }
    if values.first == .string("@setDataFrame") { values.removeFirst() }
    guard values.count == 2, values[0] == .string("onMetaData"),
      case .ecmaArray(let properties) = values[1]
    else { throw .unsupportedPacket }
    return .metadata(properties)
  }
}

private struct ByteReader {
  private let data: Data
  private var offset: Int

  init(_ data: Data) {
    self.data = data
    offset = data.startIndex
  }

  mutating func uint8() throws(RTMPFormatError) -> UInt8 {
    guard offset < data.endIndex else { throw .truncatedPacket }
    defer { offset += 1 }
    return data[offset]
  }

  mutating func uint16() throws(RTMPFormatError) -> UInt16 {
    UInt16(try uint8()) << 8 | UInt16(try uint8())
  }

  /// SI24, big-endian two's complement.
  mutating func int24() throws(RTMPFormatError) -> Int32 {
    let value = Int32(try uint8()) << 16 | Int32(try uint8()) << 8 | Int32(try uint8())
    return value & 0x0080_0000 != 0 ? value - 0x0100_0000 : value
  }

  mutating func bytes(_ count: Int) throws(RTMPFormatError) -> Data {
    guard count >= 0, data.endIndex - offset >= count else { throw .truncatedPacket }
    defer { offset += count }
    return Data(data[offset..<(offset + count)])
  }

  mutating func rest() -> Data {
    defer { offset = data.endIndex }
    return Data(data[offset...])
  }
}
