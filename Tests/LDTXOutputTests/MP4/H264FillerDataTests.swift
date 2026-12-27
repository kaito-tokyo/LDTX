// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
@testable import LDTXMP4
import Testing

extension OutputTestSuite {
  @Suite("H264FillerData") struct H264FillerDataUnitTestSuite {
    private static let sei: [UInt8] = [0, 0, 0, 3, 0x06, 0x05, 0x80]
    private static let idr: [UInt8] = [0, 0, 0, 4, 0x65, 1, 2, 3]
    private static let slice: [UInt8] = [0, 0, 0, 2, 0x41, 9]
    private static let filler: [UInt8] = [0, 0, 0, 5, 0x0C, 0xFF, 0xFF, 0xFF, 0x80]

    struct Removal: Sendable, CustomTestStringConvertible {
      var testDescription: String
      var input: [UInt8]
      var output: [UInt8]

      static let all = [
        Removal(testDescription: "at the end", input: sei + idr + filler, output: sei + idr),
        Removal(testDescription: "at the start", input: filler + slice, output: slice),
        Removal(
          testDescription: "between and repeated", input: sei + filler + filler + idr + filler,
          output: sei + idr),
      ]
    }

    @Test("LUB-1061: Filler data is removed and the rest is unchanged", arguments: Removal.all)
    func fillerDataIsRemoved(_ removal: Removal) throws {
      let source = try Self.sample(removal.input, isSync: false)
      let result = H264FillerData.removed(from: source)
      #expect(try Self.bytes(of: result) == removal.output)
      #expect(try Self.bytes(of: source) == removal.input)
      #expect(CMSampleBufferGetTotalSampleSize(result) == removal.output.count)
      #expect(result.presentationTimeStamp == source.presentationTimeStamp)
      #expect(result.decodeTimeStamp == source.decodeTimeStamp)
      #expect(result.duration == source.duration)
      #expect(result.formatDescription == source.formatDescription)
      #expect(Self.isNotSync(result) == true)
      #expect(
        CMGetAttachment(result, key: "tokyo.kaito.test" as CFString, attachmentModeOut: nil)
          as? String == "kept")
    }

    @Test("LUB-1061: A key frame stays a key frame without its filler data")
    func keyFrameStaysAKeyFrame() throws {
      let result = H264FillerData.removed(
        from: try Self.sample(Self.idr + Self.filler, isSync: true))
      #expect(try Self.bytes(of: result) == Self.idr)
      #expect(Self.isNotSync(result) != true)
    }

    @Test(
      "LUB-1061: A sample without removable filler data is returned as it is",
      arguments: [
        sei + idr, filler,
        // A length beyond the end, a zero length, and a cut length after filler data.
        filler + [0, 0, 0, 9, 0x41, 1], filler + [0, 0, 0, 0, 0x41], filler + [0, 0, 1],
      ])
    func otherSamplesAreReturnedAsTheyAre(_ input: [UInt8]) throws {
      let source = try Self.sample(input, isSync: true)
      #expect(H264FillerData.removed(from: source) === source)
    }

    @Test("LUB-1061: Filler data is found in media data split over memory blocks")
    func fillerDataIsFoundAcrossMemoryBlocks() throws {
      let input = Self.sei + Self.idr + Self.filler
      // The second block starts inside the length of the filler data.
      let split = Self.sei.count + Self.idr.count + 2
      let source = try Self.sample(input, isSync: true, splitAt: split)
      #expect(try Self.bytes(of: H264FillerData.removed(from: source)) == Self.sei + Self.idr)
    }

    private static func isNotSync(_ sample: CMSampleBuffer) -> Bool? {
      let attachments =
        CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[CFString: Any]]
      return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool
    }

    private static func bytes(of sample: CMSampleBuffer) throws -> [UInt8] {
      let data = try #require(sample.dataBuffer)
      var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
      try #require(
        CMBlockBufferCopyDataBytes(
          data, atOffset: 0, dataLength: bytes.count, destination: &bytes) == noErr)
      return bytes
    }

    private static func block(_ bytes: [UInt8]) throws -> CMBlockBuffer {
      var block: CMBlockBuffer?
      try #require(
        CMBlockBufferCreateWithMemoryBlock(
          allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
          customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
          flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr)
      let result = try #require(block)
      try #require(
        CMBlockBufferReplaceDataBytes(
          with: bytes, blockBuffer: result, offsetIntoDestination: 0, dataLength: bytes.count)
          == noErr)
      return result
    }

    private static func sample(
      _ bytes: [UInt8], isSync: Bool, splitAt split: Int? = nil
    ) throws -> CMSampleBuffer {
      let data = try block(Array(bytes[..<(split ?? bytes.count)]))
      if let split {
        let rest = try block(Array(bytes[split...]))
        try #require(
          CMBlockBufferAppendBufferReference(
            data, targetBBuf: rest, offsetToData: 0, dataLength: 0, flags: 0) == noErr)
      }
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 60),
        presentationTimeStamp: CMTime(value: 7, timescale: 60),
        decodeTimeStamp: CMTime(value: 6, timescale: 60))
      var size = bytes.count
      var sample: CMSampleBuffer?
      try #require(
        CMSampleBufferCreateReady(
          allocator: nil, dataBuffer: data, formatDescription: try format(), sampleCount: 1,
          sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
          sampleSizeArray: &size, sampleBufferOut: &sample) == noErr)
      let result = try #require(sample)
      CMSetAttachment(
        result, key: "tokyo.kaito.test" as CFString, value: "kept" as CFString,
        attachmentMode: kCMAttachmentMode_ShouldPropagate)
      if !isSync {
        let attachments = try #require(
          CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true)
            as? [NSMutableDictionary])
        attachments[0][kCMSampleAttachmentKey_NotSync] = true
      }
      return result
    }

    private static func format() throws -> CMFormatDescription {
      // The SPS and PPS VideoToolbox writes for a 1080x1920 High profile stream.
      let sps: [UInt8] = [0x67, 0x64, 0x00, 0x2A, 0xAC, 0x56, 0x80, 0x44, 0x03, 0xC7, 0x97, 0x40]
      let pps: [UInt8] = [0x68, 0xEE, 0x3C, 0xB0]
      return try CMVideoFormatDescription(h264ParameterSets: [Data(sps), Data(pps)])
    }
  }
}
