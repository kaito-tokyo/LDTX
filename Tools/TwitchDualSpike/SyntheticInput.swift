// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import LDTXTwitchEnhancedBroadcasting

/// One NV12 buffer per Canvas tick, shared by all renditions of that Canvas.
struct SyntheticInput {
  let canvas: TwitchClientConfigurationCanvas
  private let pool: CVPixelBufferPool

  init(_ canvas: TwitchClientConfigurationCanvas) throws {
    self.canvas = canvas
    var pool: CVPixelBufferPool?
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferWidthKey: canvas.width, kCVPixelBufferHeightKey: canvas.height,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == 0,
      let pool
    else { throw SpikeError.media }
    self.pool = pool
  }

  func render(tick: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == 0, let buffer,
      CVPixelBufferLockBaseAddress(buffer, []) == 0
    else { throw SpikeError.media }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let width = canvas.width
    let height = canvas.height
    let portrait = width < height
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
      let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)
    else { throw SpikeError.media }
    let bar = (tick * 8) % (portrait ? height : width)
    for y in 0..<height {
      let row = luma + y * stride
      memset(row, Int32(16 + (y + tick) % 200), width)
      if portrait {
        if abs(y - bar) < 32 { memset(row, 235, width) }
      } else {
        memset(row + bar, 235, min(64, width - bar))
      }
    }
    memset(chroma, portrait ? 160 : 100, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
    return buffer
  }

  static func silence(tick: Int, fps: Int) throws -> CMSampleBuffer {
    let count = 48_000 / fps
    let bytes = count * 8
    var storage: CMBlockBuffer?
    var stream = AudioStreamBasicDescription(
      mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
      mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
      mReserved: 0)
    var format: CMAudioFormatDescription?
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 48_000),
      presentationTimeStamp: CMTime(value: Int64(tick * count), timescale: 48_000),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: bytes,
        flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &storage) == noErr,
      let storage,
      CMBlockBufferFillDataBytes(
        with: 0, blockBuffer: storage, offsetIntoDestination: 0, dataLength: bytes) == noErr,
      CMAudioFormatDescriptionCreate(
        allocator: nil, asbd: &stream, layoutSize: 0, layout: nil, magicCookieSize: 0,
        magicCookie: nil, extensions: nil, formatDescriptionOut: &format) == noErr,
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: storage, formatDescription: format, sampleCount: count,
        sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
        sampleSizeArray: nil, sampleBufferOut: &sample) == noErr, let sample
    else { throw SpikeError.media }
    return sample
  }
}
