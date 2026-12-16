// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// A value that cannot be written as, or read from, an RTMP chunk or an FLV packet.
public enum RTMPFormatError: Error, Equatable, Sendable {
  /// A Set Chunk Size message carries zero.
  case invalidChunkSize
  /// A chunk header has an unknown format, or a compressed header has no earlier header to
  /// extend.
  case invalidChunkHeader
  /// A chunk continues a message beyond its declared length.
  case invalidChunkLength
  /// A message is longer than the 24-bit message length field.
  case messageTooLong
  /// A media timestamp is negative, a composition time offset does not fit in 24 bits, or a
  /// video frame is empty.
  case invalidTimestamp
  /// The H.264 parameter sets cannot form an AVC decoder configuration record.
  case invalidAVCConfiguration
  /// The AAC AudioSpecificConfig is empty.
  case emptyAudioSpecificConfig
  /// The raw AAC frame is empty.
  case emptyAACFrame
  /// An FLV packet ends before a field its header announces.
  case truncatedPacket
  /// An FLV packet uses a codec, packet type or signal this module does not read. Per E-RTMP v2,
  /// unrecognized critical signaling fails in a controlled way rather than being guessed at.
  case unsupportedPacket
}
