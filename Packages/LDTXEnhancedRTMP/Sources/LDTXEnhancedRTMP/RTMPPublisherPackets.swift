// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMPFormat

extension RTMPPublisherError {
  /// The publisher's error for a format error.
  public init(_ error: RTMPFormatError) {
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
) throws(RTMPPublisherError) -> T {
  do {
    return try body()
  } catch {
    throw RTMPPublisherError(error)
  }
}

/// The FLV packets of a stream, built from the publisher's media values.
enum RTMPPublisherPackets {
  /// The `onMetaData` packet: the top-level fields describe track 0, and
  /// `videoTrackIdInfoMap` describes each additional video track.
  static func metadata(
    videoFormat: RTMPVideoFormat,
    audioFormat: RTMPAudioFormat,
    additionalVideoFormats: [(trackID: UInt8, format: RTMPVideoFormat)] = []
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
    if !additionalVideoFormats.isEmpty {
      properties.append(
        (
          "videoTrackIdInfoMap",
          FLVTrackMetadata.trackIdInfoMap(
            additionalVideoFormats.map {
              (trackID: $0.trackID, properties: videoTrackProperties($0.format))
            })
        ))
    }
    return FLVPacketEncoder.metadata(properties)
  }

  /// A complete descriptor of an additional video track, which E-RTMP sends as FourCC `avc1`.
  private static func videoTrackProperties(_ format: RTMPVideoFormat) -> [(String, AMF0Value)] {
    var properties: [(String, AMF0Value)] = [
      ("videocodecid", .number(FourCC.avc1.metadataNumber))
    ]
    if format.width > 0 { properties.append(("width", .number(Double(format.width)))) }
    if format.height > 0 { properties.append(("height", .number(Double(format.height)))) }
    if format.frameRate > 0 { properties.append(("framerate", .number(format.frameRate))) }
    if format.bitRate > 0 {
      properties.append(("videodatarate", .number(Double(format.bitRate) / 1_000)))
    }
    return properties
  }

  /// What `connect` declares: FourCC `avc1` and the Multitrack capability when additional
  /// video tracks are sent. A legacy-only stream declares nothing, as before.
  static func capabilities(hasAdditionalVideoTracks: Bool) -> EnhancedRTMPCapabilities {
    guard hasAdditionalVideoTracks else { return EnhancedRTMPCapabilities() }
    return EnhancedRTMPCapabilities(
      videoFourCCs: [(.avc1, .canEncode)], capsEx: .multitrack)
  }

  static func avcSequenceHeader(
    _ format: RTMPVideoFormat
  ) throws(RTMPPublisherError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.avcSequenceHeader(AVCDecoderConfiguration(format))
    }
  }

  static func multitrackAVCSequenceStart(
    _ format: RTMPVideoFormat, trackID: UInt8
  ) throws(RTMPPublisherError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.multitrackAVCSequenceStart(
        AVCDecoderConfiguration(format), trackID: trackID)
    }
  }

  static func video(
    _ sample: RTMPVideoSample, trackID: UInt8 = 0
  ) throws(RTMPPublisherError) -> FLVPacket {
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
    _ format: RTMPAudioFormat
  ) throws(RTMPPublisherError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.aacSequenceHeader(audioSpecificConfig: format.audioSpecificConfig)
    }
  }

  static func audio(_ sample: RTMPAudioSample) throws(RTMPPublisherError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.audio(
        rawAAC: sample.rawAACData,
        presentationTimeMilliseconds: sample.presentationTime.milliseconds)
    }
  }
}

extension AVCDecoderConfiguration {
  init(_ format: RTMPVideoFormat) {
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
