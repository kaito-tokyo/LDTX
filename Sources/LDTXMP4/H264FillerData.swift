// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation

/// Filler data NAL units, which a constant bit rate encoder adds to reach its rate. ISO/IEC
/// 14496-15 does not allow them in the samples of an MP4 file. They carry no picture data.
enum H264FillerData {
  private static let nalUnitType: UInt8 = 12
  private static let lengthSize = 4

  /// The sample without its filler data NAL units. The other NAL units, the timing and the
  /// attachments are the same, and the media data is shared with `sampleBuffer`, not copied.
  ///
  /// Returns `sampleBuffer` itself when it has no filler data, when it is not one sample of NAL
  /// units with 4-byte lengths, or when nothing else would remain.
  static func removed(from sampleBuffer: CMSampleBuffer) -> CMSampleBuffer {
    guard CMSampleBufferGetNumSamples(sampleBuffer) == 1,
      let format = sampleBuffer.formatDescription, usesFourByteLengths(format),
      let data = sampleBuffer.dataBuffer,
      let ranges = rangesWithoutFiller(in: data),
      let remaining = referencing(ranges, of: data)
    else { return sampleBuffer }
    return replacingData(of: sampleBuffer, with: remaining, format: format) ?? sampleBuffer
  }

  /// The byte ranges around the filler data, or nil when there is nothing to remove.
  private static func rangesWithoutFiller(in data: CMBlockBuffer) -> [Range<Int>]? {
    let end = CMBlockBufferGetDataLength(data)
    var ranges: [Range<Int>] = []
    var foundFiller = false
    var offset = 0
    while offset < end {
      // The length, then the first byte of the NAL unit, whose low 5 bits are its type.
      var header = [UInt8](repeating: 0, count: lengthSize + 1)
      guard end - offset >= header.count,
        CMBlockBufferCopyDataBytes(
          data, atOffset: offset, dataLength: header.count, destination: &header) == noErr
      else { return nil }
      let length = header.prefix(lengthSize).reduce(0) { $0 << 8 | Int($1) }
      guard length > 0, length <= end - offset - lengthSize else { return nil }
      let next = offset + lengthSize + length
      if header[lengthSize] & 0x1F == nalUnitType {
        foundFiller = true
      } else if let last = ranges.last, last.upperBound == offset {
        ranges[ranges.count - 1] = last.lowerBound..<next
      } else {
        ranges.append(offset..<next)
      }
      offset = next
    }
    return foundFiller && !ranges.isEmpty ? ranges : nil
  }

  private static func referencing(
    _ ranges: [Range<Int>], of data: CMBlockBuffer
  ) -> CMBlockBuffer? {
    var result: CMBlockBuffer?
    guard
      CMBlockBufferCreateEmpty(
        allocator: kCFAllocatorDefault, capacity: UInt32(ranges.count), flags: 0,
        blockBufferOut: &result) == noErr,
      let result
    else { return nil }
    for range in ranges {
      guard
        CMBlockBufferAppendBufferReference(
          result, targetBBuf: data, offsetToData: range.lowerBound, dataLength: range.count,
          flags: 0) == noErr
      else { return nil }
    }
    return result
  }

  private static func replacingData(
    of sampleBuffer: CMSampleBuffer, with data: CMBlockBuffer, format: CMFormatDescription
  ) -> CMSampleBuffer? {
    var timing = CMSampleTimingInfo()
    guard
      CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &timing) == noErr
    else { return nil }
    var size = CMBlockBufferGetDataLength(data)
    var result: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: data, formatDescription: format,
        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &result) == noErr,
      let result
    else { return nil }
    CMPropagateAttachments(sampleBuffer, destination: result)
    if let source = CMSampleBufferGetSampleAttachmentsArray(
      sampleBuffer, createIfNecessary: false) as? [NSDictionary],
      let attachments = source.first
    {
      guard
        let destination = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)
          as? [NSMutableDictionary],
        let target = destination.first
      else { return nil }
      target.setDictionary(attachments as? [AnyHashable: Any] ?? [:])
    }
    return result
  }

  private static func usesFourByteLengths(_ format: CMFormatDescription) -> Bool {
    guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 else {
      return false
    }
    var size: Int32 = 0
    let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
      format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
      parameterSetCountOut: nil, nalUnitHeaderLengthOut: &size)
    return status == noErr && size == lengthSize
  }
}
