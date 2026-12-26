// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The body of an RTMP audio (8), video (9) or script data (18) message, which is also the body
/// of the FLV tag of the same type.
public struct FLVPacket: Equatable, Sendable {
  public var typeID: UInt8
  public var timestamp: UInt32
  public var payload: Data

  public init(typeID: UInt8, timestamp: UInt32, payload: Data) {
    self.typeID = typeID
    self.timestamp = timestamp
    self.payload = payload
  }
}

/// The H.264 parameter sets of a video track, as an AVC decoder configuration record needs them.
public struct AVCDecoderConfiguration: Equatable, Sendable {
  public var sequenceParameterSet: Data
  public var pictureParameterSet: Data
  public var nalUnitHeaderLength: Int

  public init(sequenceParameterSet: Data, pictureParameterSet: Data, nalUnitHeaderLength: Int) {
    self.sequenceParameterSet = sequenceParameterSet
    self.pictureParameterSet = pictureParameterSet
    self.nalUnitHeaderLength = nalUnitHeaderLength
  }
}

/// One H.264 access unit in AVCC form, with its decode and presentation times in milliseconds.
public struct AVCFrame: Equatable, Sendable {
  public var avccData: Data
  public var decodeTimeMilliseconds: Int64
  public var presentationTimeMilliseconds: Int64
  public var isKeyFrame: Bool

  public init(
    avccData: Data, decodeTimeMilliseconds: Int64, presentationTimeMilliseconds: Int64,
    isKeyFrame: Bool
  ) {
    self.avccData = avccData
    self.decodeTimeMilliseconds = decodeTimeMilliseconds
    self.presentationTimeMilliseconds = presentationTimeMilliseconds
    self.isKeyFrame = isKeyFrame
  }
}

public enum FLVPacketEncoder {
  /// `@setDataFrame("onMetaData", properties)` as script data at timestamp 0.
  public static func metadata(_ properties: [(String, AMF0Value)]) -> FLVPacket {
    FLVPacket(
      typeID: 18,
      timestamp: 0,
      payload: AMF0Encoder.encode([
        .string("@setDataFrame"), .string("onMetaData"), .ecmaArray(properties),
      ]))
  }

  public static func avcSequenceHeader(
    _ configuration: AVCDecoderConfiguration
  ) throws(RTMPFormatError) -> FLVPacket {
    FLVPacket(
      typeID: 9, timestamp: 0,
      payload: Data([0x17, 0, 0, 0, 0]) + (try avcDecoderConfigurationRecord(configuration)))
  }

  /// The Enhanced RTMP v2 sequence start of an additional H.264 track: a Multitrack OneTrack
  /// packet with FourCC `avc1` and the track ID, carrying the decoder configuration record.
  public static func multitrackAVCSequenceStart(
    _ configuration: AVCDecoderConfiguration, trackID: UInt8
  ) throws(RTMPFormatError) -> FLVPacket {
    FLVPacket(
      typeID: 9, timestamp: 0,
      payload: multitrackHeader(isKeyFrame: true, packetType: 0, trackID: trackID)
        + (try avcDecoderConfigurationRecord(configuration)))
  }

  /// A video sample of the given track. Track 0 is classic AVC, which every RTMP server reads;
  /// other tracks are Enhanced RTMP v2 Multitrack OneTrack packets with FourCC `avc1`.
  public static func video(
    _ frame: AVCFrame, trackID: UInt8 = 0
  ) throws(RTMPFormatError) -> FLVPacket {
    let timestamp = try rtmpTimestamp(frame.decodeTimeMilliseconds)
    let (composition, overflow) = frame.presentationTimeMilliseconds
      .subtractingReportingOverflow(frame.decodeTimeMilliseconds)
    guard !overflow, composition >= -8_388_608, composition <= 8_388_607,
      !frame.avccData.isEmpty
    else {
      throw .invalidTimestamp
    }
    let value = UInt32(bitPattern: Int32(composition)) & 0x00FF_FFFF
    var payload: Data
    if trackID == 0 {
      payload = Data([frame.isKeyFrame ? 0x17 : 0x27, 1])
      payload.appendUInt24(value)
    } else if composition == 0 {
      // CodedFramesX: a zero composition time offset is implied.
      payload = multitrackHeader(isKeyFrame: frame.isKeyFrame, packetType: 3, trackID: trackID)
    } else {
      payload = multitrackHeader(isKeyFrame: frame.isKeyFrame, packetType: 1, trackID: trackID)
      payload.appendUInt24(value)
    }
    payload.append(frame.avccData)
    return FLVPacket(typeID: 9, timestamp: timestamp, payload: payload)
  }

  /// `IsExHeader | FrameType | PacketType=Multitrack`, `OneTrack | packetType`, `avc1`, trackID.
  private static func multitrackHeader(
    isKeyFrame: Bool, packetType: UInt8, trackID: UInt8
  ) -> Data {
    let frameType: UInt8 = isKeyFrame ? 1 : 2
    return Data([0x80 | frameType << 4 | 6, packetType]) + Data("avc1".utf8) + Data([trackID])
  }

  private static func avcDecoderConfigurationRecord(
    _ configuration: AVCDecoderConfiguration
  ) throws(RTMPFormatError) -> Data {
    let sps = Data(configuration.sequenceParameterSet)
    let pps = Data(configuration.pictureParameterSet)
    guard sps.count >= 4, !pps.isEmpty, configuration.nalUnitHeaderLength == 4,
      sps.count <= Int(UInt16.max), pps.count <= Int(UInt16.max)
    else { throw .invalidAVCConfiguration }
    var record = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1])
    record.appendUInt16(UInt16(sps.count))
    record.append(sps)
    record.append(1)
    record.appendUInt16(UInt16(pps.count))
    record.append(pps)
    if AVCSampleFormat.profilesInConfigurationRecord.contains(sps[1]) {
      guard let format = AVCSampleFormat(sequenceParameterSet: sps) else {
        throw .invalidAVCConfiguration
      }
      // Reserved bits are 1. The last byte is the number of SPS extensions.
      record.append(contentsOf: [
        0xFC | format.chromaFormat, 0xF8 | format.bitDepthLumaMinus8,
        0xF8 | format.bitDepthChromaMinus8, 0,
      ])
    }
    return record
  }

  /// The legacy AAC sequence header (`0xAF 0x00`) carrying the AudioSpecificConfig.
  public static func aacSequenceHeader(
    audioSpecificConfig: Data
  ) throws(RTMPFormatError) -> FLVPacket {
    guard !audioSpecificConfig.isEmpty else { throw .emptyAudioSpecificConfig }
    return FLVPacket(
      typeID: 8,
      timestamp: 0,
      payload: Data([0xAF, 0]) + audioSpecificConfig
    )
  }

  /// The Enhanced RTMP v2 sequence start of an additional AAC track: a Multitrack OneTrack
  /// packet with FourCC `mp4a` and the track ID, carrying the AudioSpecificConfig.
  public static func multitrackAACSequenceStart(
    audioSpecificConfig: Data, trackID: UInt8
  ) throws(RTMPFormatError) -> FLVPacket {
    guard !audioSpecificConfig.isEmpty else { throw .emptyAudioSpecificConfig }
    return FLVPacket(
      typeID: 8, timestamp: 0,
      payload: multitrackAudioHeader(packetType: 0, trackID: trackID) + audioSpecificConfig)
  }

  /// A raw AAC frame of the given track. Track 0 is legacy AAC (`0xAF 0x01`); other tracks are
  /// Enhanced RTMP v2 Multitrack OneTrack CodedFrames with FourCC `mp4a`.
  public static func audio(
    rawAAC: Data, presentationTimeMilliseconds: Int64, trackID: UInt8 = 0
  ) throws(RTMPFormatError) -> FLVPacket {
    guard !rawAAC.isEmpty else { throw .emptyAACFrame }
    let header =
      trackID == 0
      ? Data([0xAF, 1]) : multitrackAudioHeader(packetType: 1, trackID: trackID)
    return FLVPacket(
      typeID: 8,
      timestamp: try rtmpTimestamp(presentationTimeMilliseconds),
      payload: header + rawAAC)
  }

  /// `SoundFormat=ExHeader | PacketType=Multitrack`, `OneTrack | packetType`, `mp4a`, trackID.
  private static func multitrackAudioHeader(packetType: UInt8, trackID: UInt8) -> Data {
    Data([0x90 | 5, packetType]) + Data("mp4a".utf8) + Data([trackID])
  }

  private static func rtmpTimestamp(_ value: Int64) throws(RTMPFormatError) -> UInt32 {
    guard value >= 0 else { throw .invalidTimestamp }
    return UInt32(truncatingIfNeeded: value)
  }
}

extension Data {
  mutating func appendUInt16(_ value: UInt16) {
    append(UInt8(truncatingIfNeeded: value >> 8))
    append(UInt8(truncatingIfNeeded: value))
  }

  mutating func appendUInt24(_ value: UInt32) {
    append(UInt8(truncatingIfNeeded: value >> 16))
    append(UInt8(truncatingIfNeeded: value >> 8))
    append(UInt8(truncatingIfNeeded: value))
  }

  mutating func appendUInt32(_ value: UInt32) {
    append(UInt8(truncatingIfNeeded: value >> 24))
    append(UInt8(truncatingIfNeeded: value >> 16))
    append(UInt8(truncatingIfNeeded: value >> 8))
    append(UInt8(truncatingIfNeeded: value))
  }

  mutating func appendLittleEndianUInt32(_ value: UInt32) {
    append(UInt8(truncatingIfNeeded: value))
    append(UInt8(truncatingIfNeeded: value >> 8))
    append(UInt8(truncatingIfNeeded: value >> 16))
    append(UInt8(truncatingIfNeeded: value >> 24))
  }
}
