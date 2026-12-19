// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import LDTXAudioKit
import LDTXMP4
@testable import LDTXProgramRuntime
import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct YouTubeOutputMediaSampleConverterIntegrationTestSuite {
    @Test("LUB-1067: Keeps raw AAC audio specific config magic cookie")
    func keepsRawAACAudioSpecificConfigMagicCookie() {
      let cookie = Data([0x11, 0x90])

      expectEqual(
        YouTubeOutputMediaSampleConverter.audioSpecificConfig(fromMagicCookie: cookie), cookie)
    }

    @Test("LUB-1067: Extracts AAC audio specific config from ESDS magic cookie")
    func extractsAACAudioSpecificConfigFromESDSMagicCookie() {
      let cookie = Data([
        0x03, 0x80, 0x80, 0x80, 0x22, 0x00, 0x00, 0x00, 0x04, 0x80, 0x80, 0x80, 0x14,
        0x40, 0x14, 0x00, 0x18, 0x00, 0x00, 0x01, 0xf4, 0x00, 0x00, 0x01, 0xf4, 0x00,
        0x05, 0x80, 0x80, 0x80, 0x02, 0x11, 0x90, 0x06, 0x80, 0x80, 0x80, 0x01, 0x02,
      ])

      expectEqual(
        YouTubeOutputMediaSampleConverter.audioSpecificConfig(fromMagicCookie: cookie),
        Data([0x11, 0x90]))
    }

    @Test("LUB-1067: Rejects malformed ESDS magic cookie") func rejectsMalformedESDSMagicCookie() {
      let cookie = Data([0x03, 0x80, 0x80, 0x80, 0x01, 0x05, 0x82, 0x01])

      expectTrue(
        YouTubeOutputMediaSampleConverter.audioSpecificConfig(fromMagicCookie: cookie) == nil)
    }

    @Test("LUB-1067: Converts high resolution time without intermediate overflow")
    func convertsHighResolutionTimeWithoutIntermediateOverflow() throws {
      let time = YouTubeOutputMediaTime(
        value: 9_223_372_036_000_000, timescale: 1_000_000_000)

      let converted = try YouTubeOutputMediaSampleConverter.rtmpsTime(time)

      expectEqual(converted.milliseconds, 9_223_372_036)
    }

    @Test("LUB-1067: Converts encoded H264 sample to format and access unit")
    func convertsEncodedH264SampleToFormatAndAccessUnit() async throws {
      let output = EncodedSampleOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000)
      ) { output.append($0) }
      encoder.encode(
        pixelBuffer: try makePixelBuffer(width: 320, height: 180),
        presentationTime: CMTime(value: 90, timescale: 600),
        duration: CMTime(value: 20, timescale: 600))
      try await finish(encoder)
      let sample = try require(try output.sampleBuffers().first)

      let format = try YouTubeOutputMediaSampleConverter.h264Format(from: sample)
      let accessUnit = try YouTubeOutputMediaSampleConverter.h264AccessUnit(from: sample)

      expectEqual(format.width, 320)
      expectEqual(format.height, 180)
      expectEqual(format.nalUnitHeaderLength, 4)
      expectTrue(format.parameterSets.count >= 2)
      expectTrue(format.parameterSets.allSatisfy { !$0.isEmpty })
      expectEqual(accessUnit.presentationTime, YouTubeOutputMediaTime(value: 90, timescale: 600))
      expectEqual(accessUnit.duration, YouTubeOutputMediaTime(value: 20, timescale: 600))
      expectTrue(accessUnit.isKeyFrame)
      try expectEqual(accessUnit.avccData, data(from: sample))
      expectTrue(accessUnit.avccData.count > 4)

      let rtmpsFormat = try YouTubeOutputMediaSampleConverter.rtmpsVideoFormat(from: sample)
      let rtmpsSample = try YouTubeOutputMediaSampleConverter.rtmpsVideoSample(from: sample)
      expectEqual(rtmpsFormat.sequenceParameterSet, format.parameterSets[0])
      expectEqual(rtmpsFormat.pictureParameterSet, format.parameterSets[1])
      expectEqual(rtmpsFormat.nalUnitHeaderLength, 4)
      expectEqual(rtmpsSample.avccData, accessUnit.avccData)
      expectEqual(rtmpsSample.presentationTime.milliseconds, 150)
      expectEqual(rtmpsSample.decodeTime.milliseconds, 150)
      expectTrue(rtmpsSample.isKeyFrame)
    }

    @Test("LUB-1067: Converts encoded AAC format and packets")
    func convertsEncodedAACFormatAndPackets() throws {
      let pcm = try makePCMSample(
        data: Data(repeating: 0, count: 8 * 2_048), frameCount: 2_048, startFrame: 0)
      let encoder = try AACAudioEncoder(
        inputFormatDescription: try require(pcm.formatDescription))
      var encoded = try encoder.encode(pcm)
      encoded.append(contentsOf: try encoder.finish())
      let sample = try require(encoded.first)

      let format = try YouTubeOutputMediaSampleConverter.rtmpsAudioFormat(
        from: try require(sample.formatDescription))
      let packets = try YouTubeOutputMediaSampleConverter.rtmpsAudioSamples(from: sample)

      expectTrue(!format.audioSpecificConfig.isEmpty)
      expectEqual(packets.count, CMSampleBufferGetNumSamples(sample))
      expectTrue(packets.allSatisfy { !$0.rawAACData.isEmpty })
      expectEqual(
        packets.first?.presentationTime.milliseconds,
        sample.presentationTimeStamp.value * 1_000
          / Int64(sample.presentationTimeStamp.timescale))
      for index in packets.indices {
        var timing = CMSampleTimingInfo()
        expectEqual(
          CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing), noErr)
        expectEqual(
          packets[index].presentationTime.milliseconds,
          timing.presentationTimeStamp.value * 1_000
            / Int64(timing.presentationTimeStamp.timescale))
      }
    }

    private func finish(_ encoder: H264VideoEncoder) async throws {
      try await withCheckedThrowingContinuation { continuation in
        encoder.finish { continuation.resume(with: $0) }
      }
    }

    private func makePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
      var pixelBuffer: CVPixelBuffer?
      let status = CVPixelBufferCreate(
        kCFAllocatorDefault, width, height,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
        &pixelBuffer)
      expectEqual(status, kCVReturnSuccess)
      return try require(pixelBuffer)
    }

    private func makePCMSample(data: Data, frameCount: Int, startFrame: Int) throws
      -> CMSampleBuffer
    {
      var stream = AudioStreamBasicDescription(
        mSampleRate: 48_000,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 8,
        mFramesPerPacket: 1,
        mBytesPerFrame: 8,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0)
      return try makeAudioSample(
        data: data, frameCount: frameCount, startFrame: startFrame, stream: &stream)
    }

    private func makeAudioSample(
      data: Data,
      frameCount: Int,
      startFrame: Int,
      stream: inout AudioStreamBasicDescription
    ) throws -> CMSampleBuffer {
      var createdBlockBuffer: CMBlockBuffer?
      let blockStatus = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: data.count,
        blockAllocator: nil,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: data.count,
        flags: 0,
        blockBufferOut: &createdBlockBuffer)
      expectEqual(blockStatus, kCMBlockBufferNoErr)
      let blockBuffer = try require(createdBlockBuffer)
      data.withUnsafeBytes { bytes in
        let replaceStatus = CMBlockBufferReplaceDataBytes(
          with: bytes.baseAddress!,
          blockBuffer: blockBuffer,
          offsetIntoDestination: 0,
          dataLength: data.count)
        expectEqual(replaceStatus, kCMBlockBufferNoErr)
      }

      var formatDescription: CMAudioFormatDescription?
      let formatStatus = CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &stream,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &formatDescription)
      expectEqual(formatStatus, noErr)
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 48_000),
        presentationTimeStamp: CMTime(value: CMTimeValue(startFrame), timescale: 48_000),
        decodeTimeStamp: .invalid)
      var sampleBuffer: CMSampleBuffer?
      let sampleStatus = CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: blockBuffer,
        formatDescription: formatDescription,
        sampleCount: frameCount,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &sampleBuffer)
      expectEqual(sampleStatus, noErr)
      return try require(sampleBuffer)
    }

    private func data(from sample: CMSampleBuffer) throws -> Data {
      let block = try require(sample.dataBuffer)
      let count = CMBlockBufferGetDataLength(block)
      var data = Data(count: count)
      let status = data.withUnsafeMutableBytes { bytes in
        CMBlockBufferCopyDataBytes(
          block, atOffset: 0, dataLength: count, destination: bytes.baseAddress!)
      }
      expectEqual(status, kCMBlockBufferNoErr)
      return data
    }
  }
}

private final class EncodedSampleOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<CMSampleBuffer, Error>] = []

  func append(_ result: Result<CMSampleBuffer, Error>) {
    lock.withLock { results.append(result) }
  }

  func sampleBuffers() throws -> [CMSampleBuffer] {
    try lock.withLock { try results.map { try $0.get() } }
  }
}
