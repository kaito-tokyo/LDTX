// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The chroma format and bit depths of an H.264 sequence parameter set.
struct AVCSampleFormat: Equatable {
  /// The `profile_idc` values whose AVCDecoderConfigurationRecord carries these fields
  /// (ISO/IEC 14496-15 5.3.4.1). Their SPS carries them too (H.264 7.3.2.1.1).
  static let profilesInConfigurationRecord: Set<UInt8> = [100, 110, 122, 144]

  /// `chroma_format_idc`, 0 to 3.
  let chromaFormat: UInt8
  /// `bit_depth_luma_minus8`, 0 to 6.
  let bitDepthLumaMinus8: UInt8
  /// `bit_depth_chroma_minus8`, 0 to 6.
  let bitDepthChromaMinus8: UInt8

  /// Reads the fields of an SPS NAL unit of one of `profilesInConfigurationRecord`. Returns nil
  /// when the SPS ends early or holds a value H.264 does not allow.
  init?(sequenceParameterSet: Data) {
    // NAL unit header, profile_idc, constraint flags and level_idc come first.
    var reader = ExpGolombReader(sequenceParameterSet.dropFirst(4))
    guard let parameterSetID = reader.unsigned(), parameterSetID <= 31,
      let chromaFormat = reader.unsigned(), chromaFormat <= 3
    else { return nil }
    // separate_colour_plane_flag
    if chromaFormat == 3, reader.bit() == nil { return nil }
    guard let luma = reader.unsigned(), luma <= 6, let chroma = reader.unsigned(), chroma <= 6
    else { return nil }
    self.chromaFormat = UInt8(chromaFormat)
    bitDepthLumaMinus8 = UInt8(luma)
    bitDepthChromaMinus8 = UInt8(chroma)
  }
}

/// Reads bits and `ue(v)` values from NAL unit bytes, skipping emulation prevention bytes.
private struct ExpGolombReader {
  private var bytes: Data.SubSequence
  private var current: UInt8 = 0
  private var remainingBits = 0
  private var zeroByteCount = 0

  init(_ bytes: Data.SubSequence) { self.bytes = bytes }

  mutating func bit() -> UInt8? {
    if remainingBits == 0 {
      guard var byte = bytes.popFirst() else { return nil }
      if zeroByteCount >= 2, byte == 3 {
        guard let next = bytes.popFirst() else { return nil }
        byte = next
        zeroByteCount = 0
      }
      zeroByteCount = byte == 0 ? zeroByteCount + 1 : 0
      current = byte
      remainingBits = 8
    }
    remainingBits -= 1
    return current >> UInt8(remainingBits) & 1
  }

  /// `ue(v)`: n zero bits, a one bit, then n bits. Values of the fields read here are small.
  mutating func unsigned() -> Int? {
    var leadingZeros = 0
    while true {
      guard let bit = bit() else { return nil }
      if bit == 1 { break }
      leadingZeros += 1
      guard leadingZeros <= 16 else { return nil }
    }
    var value = 1
    for _ in 0..<leadingZeros {
      guard let bit = bit() else { return nil }
      value = value << 1 | Int(bit)
    }
    return value - 1
  }
}
