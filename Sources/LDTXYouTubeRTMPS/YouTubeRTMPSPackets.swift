// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
internal import LDTXEnhancedRTMPFormat

extension YouTubeRTMPSError {
  /// The publisher's error for a format error, as it reported these before the format code
  /// moved into LDTXEnhancedRTMPFormat.
  init(_ error: RTMPFormatError) {
    switch error {
    case .invalidChunkSize: self = .protocolFailure("chunk size")
    case .invalidChunkHeader: self = .protocolFailure("chunk header")
    case .invalidChunkLength: self = .protocolFailure("chunk length")
    case .messageTooLong: self = .protocolFailure("message length")
    case .invalidTimestamp: self = .invalidTimestamp
    case .invalidAVCConfiguration: self = .invalidVideoFormat
    case .emptyAudioSpecificConfig: self = .protocolFailure("AAC format")
    case .emptyAACFrame: self = .protocolFailure("AAC sample")
    case .truncatedPacket, .unsupportedPacket: self = .protocolFailure("FLV packet")
    }
  }
}

/// Runs format code and reports its errors as publisher errors.
func withPublisherErrors<T>(
  _ body: () throws(RTMPFormatError) -> T
) throws(YouTubeRTMPSError) -> T {
  do {
    return try body()
  } catch {
    throw YouTubeRTMPSError(error)
  }
}

/// The FLV packets of a YouTube or Twitch stream, built from the publisher's media values.
enum YouTubeRTMPSPackets {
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
    return FLVPacketEncoder.metadata(properties)
  }

  static func avcSequenceHeader(
    _ format: YouTubeRTMPSVideoFormat
  ) throws(YouTubeRTMPSError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.avcSequenceHeader(AVCDecoderConfiguration(format))
    }
  }

  static func multitrackAVCSequenceStart(
    _ format: YouTubeRTMPSVideoFormat, trackID: UInt8
  ) throws(YouTubeRTMPSError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.multitrackAVCSequenceStart(
        AVCDecoderConfiguration(format), trackID: trackID)
    }
  }

  static func video(
    _ sample: YouTubeRTMPSVideoSample, trackID: UInt8 = 0
  ) throws(YouTubeRTMPSError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.video(
        AVCFrame(
          avccData: sample.avccData,
          decodeTimeMilliseconds: sample.decodeTime.milliseconds,
          presentationTimeMilliseconds: sample.presentationTime.milliseconds,
          isKeyFrame: sample.isKeyFrame),
        trackID: trackID)
    }
  }

  static func aacSequenceHeader(
    _ format: YouTubeRTMPSAudioFormat
  ) throws(YouTubeRTMPSError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: format.audioSpecificConfig)
    }
  }

  static func audio(_ sample: YouTubeRTMPSAudioSample) throws(YouTubeRTMPSError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.audio(
        rawAAC: sample.rawAACData,
        presentationTimeMilliseconds: sample.presentationTime.milliseconds)
    }
  }
}

extension AVCDecoderConfiguration {
  init(_ format: YouTubeRTMPSVideoFormat) {
    self.init(
      sequenceParameterSet: format.sequenceParameterSet,
      pictureParameterSet: format.pictureParameterSet,
      nalUnitHeaderLength: format.nalUnitHeaderLength)
  }
}

extension Data {
  mutating func appendUInt32(_ value: UInt32) {
    append(UInt8(truncatingIfNeeded: value >> 24))
    append(UInt8(truncatingIfNeeded: value >> 16))
    append(UInt8(truncatingIfNeeded: value >> 8))
    append(UInt8(truncatingIfNeeded: value))
  }
}
