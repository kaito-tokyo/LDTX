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
  /// `videoTrackIdInfoMap` and `audioTrackIdInfoMap` describe each additional track.
  static func metadata(
    videoFormat: RTMPVideoFormat,
    audioFormat: RTMPAudioFormat,
    additionalVideoFormats: [(trackID: UInt8, format: RTMPVideoFormat)] = [],
    additionalAudioFormats: [(trackID: UInt8, format: RTMPAudioFormat)] = []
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
    if !additionalAudioFormats.isEmpty {
      properties.append(
        (
          "audioTrackIdInfoMap",
          FLVTrackMetadata.trackIdInfoMap(
            additionalAudioFormats.map {
              (trackID: $0.trackID, properties: audioTrackProperties($0.format))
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

  /// What `connect` declares: FourCC `avc1` or `mp4a` for each media type sent as additional
  /// tracks, and the Multitrack capability. A legacy-only stream declares nothing, as before.
  static func capabilities(
    hasAdditionalVideoTracks: Bool, hasAdditionalAudioTracks: Bool = false
  ) -> EnhancedRTMPCapabilities {
    guard hasAdditionalVideoTracks || hasAdditionalAudioTracks else {
      return EnhancedRTMPCapabilities()
    }
    return EnhancedRTMPCapabilities(
      videoFourCCs: hasAdditionalVideoTracks ? [(.avc1, .canEncode)] : [],
      audioFourCCs: hasAdditionalAudioTracks ? [(.mp4a, .canEncode)] : [],
      capsEx: .multitrack)
  }

  /// A complete descriptor of an additional audio track, which E-RTMP sends as FourCC `mp4a`.
  private static func audioTrackProperties(_ format: RTMPAudioFormat) -> [(String, AMF0Value)] {
    var properties: [(String, AMF0Value)] = [
      ("audiocodecid", .number(FourCC.mp4a.metadataNumber))
    ]
    if format.sampleRate > 0 { properties.append(("samplerate", .number(format.sampleRate))) }
    if format.channelCount > 0 {
      properties.append(("channels", .number(Double(format.channelCount))))
    }
    if format.bitRate > 0 {
      properties.append(("audiodatarate", .number(Double(format.bitRate) / 1_000)))
    }
    return properties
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

  /// Track 0's legacy AAC sequence header, then a multitrack sequence start per additional track.
  static func aacSequenceHeaders(
    _ format: RTMPAudioFormat,
    additional: [(trackID: UInt8, format: RTMPAudioFormat)]
  ) throws(RTMPPublisherError) -> [FLVPacket] {
    var headers = [try aacSequenceHeader(format)]
    for track in additional {
      headers.append(
        try withPublisherErrors { () throws(RTMPFormatError) in
          try FLVPacketEncoder.multitrackAACSequenceStart(
            audioSpecificConfig: track.format.audioSpecificConfig, trackID: track.trackID)
        })
    }
    return headers
  }

  static func audio(
    _ sample: RTMPAudioSample, trackID: UInt8 = 0
  ) throws(RTMPPublisherError) -> FLVPacket {
    try withPublisherErrors { () throws(RTMPFormatError) in
      try FLVPacketEncoder.audio(
        rawAAC: sample.rawAACData,
        presentationTimeMilliseconds: sample.presentationTime.milliseconds, trackID: trackID)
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
