// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import CoreVideo
import Foundation
import LDTXMP4
@testable import LDTXProgramRuntime
import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite(.timeLimit(.minutes(1)))
  struct TwitchMultitrackRTMPSServiceIntegrationTestSuite {
    @Test("LUB-1077: The VOD mix goes out as its own AAC track after both sequence headers")
    func sendsTheVODMixAsItsOwnTrack() async throws {
      let publisher = FakeTwitchMultitrackPublisher()
      let service = try makeService(
        publisher: publisher,
        vodAudioTrack: TwitchMultitrackVODAudioTrack(trackID: 1, bitRate: 128_000))
      let video = try await makeTwitchVideoSample()
      let audio = try makeTwitchPCMSample(frameCount: 2_048)

      async let publishing: Void = service.waitUntilPublishing()
      // A short PCM buffer yields no AAC packet before the encoder finishes, but it creates the
      // encoders and their formats; the video sample then starts publishing.
      service.appendAudioMix(audio)
      service.appendVODAudioMix(audio)
      service.appendVideo(video, trackID: 0)
      try await publishing
      let result = await service.finish()

      if case .failure(let error) = result { Issue.record("unexpected failure: \(error)") }
      let snapshot = await publisher.snapshot()
      #expect(snapshot.connectCount == 1)
      #expect(snapshot.additionalAudioTrackIDs == [1])
      #expect(snapshot.additionalAudioBitRates == [128_000])
      #expect(snapshot.audioTrackIDs.contains(0))
      #expect(snapshot.audioTrackIDs.contains(1))
    }

    @Test("LUB-1077: Without a VOD track the VOD mix is ignored and no audio track is added")
    func ignoresTheVODMixWithoutAVODTrack() async throws {
      let publisher = FakeTwitchMultitrackPublisher()
      let service = try makeService(publisher: publisher, vodAudioTrack: nil)
      let video = try await makeTwitchVideoSample()
      let audio = try makeTwitchPCMSample(frameCount: 2_048)

      async let publishing: Void = service.waitUntilPublishing()
      service.appendVODAudioMix(audio)
      service.appendAudioMix(audio)
      service.appendVideo(video, trackID: 0)
      try await publishing
      _ = await service.finish()

      let snapshot = await publisher.snapshot()
      #expect(snapshot.additionalAudioTrackIDs.isEmpty)
      #expect(Set(snapshot.audioTrackIDs) == [0])
    }

    private func makeService(
      publisher: FakeTwitchMultitrackPublisher, vodAudioTrack: TwitchMultitrackVODAudioTrack?
    ) throws -> TwitchMultitrackRTMPSService {
      let destination = try YouTubeRTMPSDestination(
        ingestionURL: try #require(URL(string: "rtmps://ingest.example.test/app")),
        streamName: "stream")
      return TwitchMultitrackRTMPSService(
        destination: destination,
        videoTracks: [TwitchMultitrackVideoTrack(trackID: 0, frameRate: 30, bitRate: 800_000)],
        audioBitRate: 160_000,
        vodAudioTrack: vodAudioTrack,
        publisher: publisher,
        failureHandler: { Issue.record("unexpected failure: \($0)") })
    }
  }
}

private actor FakeTwitchMultitrackPublisher: TwitchMultitrackPublishing {
  struct Snapshot: Sendable {
    var connectCount: Int
    var additionalAudioTrackIDs: [UInt8]
    var additionalAudioBitRates: [Int]
    var audioTrackIDs: [UInt8]
  }

  private var connectCount = 0
  private var additionalAudioTrackIDs: [UInt8] = []
  private var additionalAudioBitRates: [Int] = []
  private var audioTrackIDs: [UInt8] = []

  func connect(
    to _: YouTubeRTMPSDestination,
    videoFormat _: YouTubeRTMPSVideoFormat,
    audioFormat _: YouTubeRTMPSAudioFormat,
    additionalVideoFormats _: [(trackID: UInt8, format: YouTubeRTMPSVideoFormat)],
    additionalAudioFormats: [(trackID: UInt8, format: YouTubeRTMPSAudioFormat)]
  ) async throws {
    connectCount += 1
    additionalAudioTrackIDs = additionalAudioFormats.map(\.trackID)
    additionalAudioBitRates = additionalAudioFormats.map(\.format.bitRate)
  }

  func appendVideo(_: YouTubeRTMPSVideoSample, trackID _: UInt8) async throws {}

  func appendAudio(_: YouTubeRTMPSAudioSample, trackID: UInt8) async throws {
    audioTrackIDs.append(trackID)
  }

  func finish() async {}

  func snapshot() -> Snapshot {
    Snapshot(
      connectCount: connectCount, additionalAudioTrackIDs: additionalAudioTrackIDs,
      additionalAudioBitRates: additionalAudioBitRates, audioTrackIDs: audioTrackIDs)
  }
}

private final class TwitchEncodedSampleOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<CMSampleBuffer, Error>] = []

  func append(_ result: Result<CMSampleBuffer, Error>) {
    lock.withLock { results.append(result) }
  }

  func sampleBuffers() throws -> [CMSampleBuffer] {
    try lock.withLock { try results.map { try $0.get() } }
  }
}

private func makeTwitchVideoSample() async throws -> CMSampleBuffer {
  let output = TwitchEncodedSampleOutput()
  let encoder = try H264VideoEncoder(
    configuration: H264VideoEncoderConfiguration(
      width: 320, height: 180, frameRate: 30, bitRate: 800_000)
  ) { output.append($0) }
  var pixelBuffer: CVPixelBuffer?
  let status = CVPixelBufferCreate(
    kCFAllocatorDefault, 320, 180, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixelBuffer)
  #expect(status == kCVReturnSuccess)
  encoder.encode(
    pixelBuffer: try #require(pixelBuffer),
    presentationTime: CMTime(value: 60, timescale: 600),
    duration: CMTime(value: 20, timescale: 600))
  try await withCheckedThrowingContinuation { continuation in
    encoder.finish { continuation.resume(with: $0) }
  }
  return try #require(try output.sampleBuffers().first)
}

private func makeTwitchPCMSample(frameCount: Int) throws -> CMSampleBuffer {
  let byteCount = frameCount * 2 * MemoryLayout<Float32>.size
  var blockBuffer: CMBlockBuffer?
  #expect(
    CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
      blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
      flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &blockBuffer)
      == kCMBlockBufferNoErr)
  let buffer = try #require(blockBuffer)
  #expect(
    CMBlockBufferFillDataBytes(
      with: 0, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: byteCount)
      == kCMBlockBufferNoErr)
  var stream = AudioStreamBasicDescription(
    mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
    mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32,
    mReserved: 0)
  var format: CMAudioFormatDescription?
  #expect(
    CMAudioFormatDescriptionCreate(
      allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0, layout: nil,
      magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
      == noErr)
  var timing = CMSampleTimingInfo(
    duration: CMTime(value: 1, timescale: 48_000),
    presentationTimeStamp: CMTime(value: 48_000, timescale: 48_000), decodeTimeStamp: .invalid)
  var sample: CMSampleBuffer?
  #expect(
    CMSampleBufferCreateReady(
      allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: format,
      sampleCount: frameCount, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
      sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
  return try #require(sample)
}
