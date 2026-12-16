// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

struct FLVPacket: Equatable, Sendable {
  var typeID: UInt8
  var timestamp: UInt32
  var payload: Data
}

enum FLVPacketEncoder {
  static func metadata(
    videoFormat: YouTubeRTMPSVideoFormat,
    audioFormat: YouTubeRTMPSAudioFormat
  ) -> FLVPacket {
    var properties: [(String, AMF0Value)] = [
      ("duration", .number(0)),
      ("videocodecid", .number(7)),
      ("audiocodecid", .number(10)),
      ("audiosamplesize", .number(16)),
      ("encoder", .string("LDTX")),
    ]
    if videoFormat.width > 0 { properties.append(("width", .number(Double(videoFormat.width)))) }
    if videoFormat.height > 0 {
      properties.append(("height", .number(Double(videoFormat.height))))
    }
    if videoFormat.frameRate > 0 {
      properties.append(("framerate", .number(videoFormat.frameRate)))
    }
    if videoFormat.bitRate > 0 {
      properties.append(("videodatarate", .number(Double(videoFormat.bitRate) / 1_000)))
    }
    if audioFormat.sampleRate > 0 {
      properties.append(("audiosamplerate", .number(audioFormat.sampleRate)))
    }
    if audioFormat.channelCount > 0 {
      properties.append(("stereo", .boolean(audioFormat.channelCount == 2)))
    }
    if audioFormat.bitRate > 0 {
      properties.append(("audiodatarate", .number(Double(audioFormat.bitRate) / 1_000)))
    }
    return FLVPacket(
      typeID: 18,
      timestamp: 0,
      payload: AMF0Encoder.encode([
        .string("@setDataFrame"), .string("onMetaData"), .ecmaArray(properties),
      ]))
  }

  static func avcSequenceHeader(_ format: YouTubeRTMPSVideoFormat) throws -> FLVPacket {
    FLVPacket(
      typeID: 9, timestamp: 0,
      payload: Data([0x17, 0, 0, 0, 0]) + (try avcDecoderConfigurationRecord(format)))
  }

  /// The Enhanced RTMP v2 sequence start of an additional H.264 track: a Multitrack OneTrack
  /// packet with FourCC `avc1` and the track ID, carrying the decoder configuration record.
  static func multitrackAVCSequenceStart(
    _ format: YouTubeRTMPSVideoFormat, trackID: UInt8
  ) throws -> FLVPacket {
    FLVPacket(
      typeID: 9, timestamp: 0,
      payload: multitrackHeader(isKeyFrame: true, packetType: 0, trackID: trackID)
        + (try avcDecoderConfigurationRecord(format)))
  }

  /// A video sample of the given track. Track 0 is classic AVC, which every RTMP server reads;
  /// other tracks are Enhanced RTMP v2 Multitrack OneTrack packets with FourCC `avc1`.
  static func video(_ sample: YouTubeRTMPSVideoSample, trackID: UInt8 = 0) throws -> FLVPacket {
    let timestamp = try rtmpTimestamp(sample.decodeTime.milliseconds)
    let (composition, overflow) = sample.presentationTime.milliseconds.subtractingReportingOverflow(
      sample.decodeTime.milliseconds)
    guard !overflow, composition >= -8_388_608, composition <= 8_388_607,
      !sample.avccData.isEmpty
    else {
      throw YouTubeRTMPSError.invalidTimestamp
    }
    let value = UInt32(bitPattern: Int32(composition)) & 0x00FF_FFFF
    var payload: Data
    if trackID == 0 {
      payload = Data([sample.isKeyFrame ? 0x17 : 0x27, 1])
      payload.appendUInt24(value)
    } else if composition == 0 {
      // CodedFramesX: a zero composition time offset is implied.
      payload = multitrackHeader(isKeyFrame: sample.isKeyFrame, packetType: 3, trackID: trackID)
    } else {
      payload = multitrackHeader(isKeyFrame: sample.isKeyFrame, packetType: 1, trackID: trackID)
      payload.appendUInt24(value)
    }
    payload.append(sample.avccData)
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
    _ format: YouTubeRTMPSVideoFormat
  ) throws -> Data {
    let sps = Data(format.sequenceParameterSet)
    let pps = Data(format.pictureParameterSet)
    guard sps.count >= 4, !pps.isEmpty, format.nalUnitHeaderLength == 4,
      sps.count <= Int(UInt16.max), pps.count <= Int(UInt16.max)
    else { throw YouTubeRTMPSError.invalidVideoFormat }
    var record = Data([1, sps[1], sps[2], sps[3], 0xFF, 0xE1])
    record.appendUInt16(UInt16(sps.count))
    record.append(sps)
    record.append(1)
    record.appendUInt16(UInt16(pps.count))
    record.append(pps)
    return record
  }

  static func aacSequenceHeader(_ format: YouTubeRTMPSAudioFormat) throws -> FLVPacket {
    guard !format.audioSpecificConfig.isEmpty else {
      throw YouTubeRTMPSError.protocolFailure("AAC format")
    }
    return FLVPacket(
      typeID: 8,
      timestamp: 0,
      payload: Data([0xAF, 0]) + format.audioSpecificConfig
    )
  }

  static func audio(_ sample: YouTubeRTMPSAudioSample) throws -> FLVPacket {
    guard !sample.rawAACData.isEmpty else {
      throw YouTubeRTMPSError.protocolFailure("AAC sample")
    }
    return FLVPacket(
      typeID: 8,
      timestamp: try rtmpTimestamp(sample.presentationTime.milliseconds),
      payload: Data([0xAF, 1]) + sample.rawAACData)
  }

  private static func rtmpTimestamp(_ value: Int64) throws -> UInt32 {
    guard value >= 0 else { throw YouTubeRTMPSError.invalidTimestamp }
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
