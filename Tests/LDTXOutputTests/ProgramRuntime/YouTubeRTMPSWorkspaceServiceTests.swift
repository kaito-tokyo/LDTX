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
  @Suite
  struct YouTubeRTMPSWorkspaceServiceIntegrationTestSuite {
    @Test("LUB-1016: Starts for only the configured landscape canvas")
    func startsForOnlyTheConfiguredLandscapeCanvas() async throws {
      let publisher = FakeDualRTMPSPublisher()
      let destination = try YouTubeRTMPSDestination(
        ingestionURL: try require(URL(string: "rtmps://a.rtmp.youtube.com/live2")),
        streamName: "landscape")
      let service = YouTubeRTMPSWorkspaceService(
        destinations: try YouTubeRTMPSDestinations(landscape: destination),
        publisher: publisher,
        failureHandler: { Issue.record("unexpected failure: \($0)") })
      let video = try await makeVideoSample()
      let audio = try makePCMSample(frameCount: 2_048)

      async let publishing: Void = service.waitUntilPublishing()
      service.appendLandscapeVideo(video)
      service.appendLandscapeAudioMix(audio)
      try await publishing
      let result = await service.finish()

      if case .failure(let error) = result { Issue.record("unexpected failure: \(error)") }
      let snapshot = await publisher.snapshot()
      expectEqual(snapshot.startCount, 1)
      expectEqual(snapshot.videoCanvases, [.landscape])
      expectTrue(snapshot.audioCanvases.contains(.landscape))
      expectTrue(!snapshot.audioCanvases.contains(.portrait))
    }

    @Test("Announces the configured frame rate and bit rates in the stream metadata")
    func announcesConfiguredEncodingMetadata() async throws {
      let publisher = FakeDualRTMPSPublisher()
      let destination = try YouTubeRTMPSDestination(
        ingestionURL: try require(
          URL(string: "rtmps://ingest.global-contribute.live-video.net/app")),
        streamName: "twitch")
      let service = YouTubeRTMPSWorkspaceService(
        destinations: try YouTubeRTMPSDestinations(landscape: destination),
        publisher: publisher,
        videoEncodingMetadata: [
          .landscape: YouTubeRTMPSVideoEncodingMetadata(frameRate: 60, bitRate: 5_000_000)
        ],
        failureHandler: { Issue.record("unexpected failure: \($0)") })

      async let publishing: Void = service.waitUntilPublishing()
      service.appendLandscapeVideo(try await makeVideoSample())
      service.appendLandscapeAudioMix(try makePCMSample(frameCount: 2_048))
      try await publishing
      _ = await service.finish()

      let snapshot = await publisher.snapshot()
      expectEqual(snapshot.videoFormats[.landscape]?.frameRate, 60)
      expectEqual(snapshot.videoFormats[.landscape]?.bitRate, 5_000_000)
      expectEqual(snapshot.audioFormats[.landscape]?.bitRate, 128_000)
    }

    @Test("LUB-1016: Starts after both canvas formats and delivers buffered media in order")
    func startsAfterBothCanvasFormatsAndDeliversBufferedMediaInOrder() async throws {
      let publisher = FakeDualRTMPSPublisher()
      let service = YouTubeRTMPSWorkspaceService(
        destinations: try destinations(),
        publisher: publisher,
        failureHandler: { Issue.record("unexpected failure: \($0)") })
      let video = try await makeVideoSample()
      let audio = try makePCMSample(frameCount: 2_048)

      async let publishing: Void = service.waitUntilPublishing()
      service.appendLandscapeVideo(video)
      service.appendLandscapeAudioMix(audio)
      service.appendPortraitVideo(video)
      service.appendPortraitAudioMix(audio)
      try await publishing
      let result = await service.finish()

      if case .failure(let error) = result { Issue.record("unexpected failure: \(error)") }
      let snapshot = await publisher.snapshot()
      expectEqual(snapshot.startCount, 1)
      expectEqual(snapshot.stopCount, 1)
      expectEqual(snapshot.videoCanvases, [.landscape, .portrait])
      expectTrue(snapshot.audioCanvases.contains(.landscape))
      expectTrue(snapshot.audioCanvases.contains(.portrait))
      expectTrue(!snapshot.landscapeAudioSpecificConfig.isEmpty)
      expectTrue(!snapshot.portraitAudioSpecificConfig.isEmpty)
    }

    @Test("LUB-1016: Publishing wait fails when service finishes before formats arrive")
    func publishingWaitFailsWhenServiceFinishesBeforeFormatsArrive() async throws {
      let service = YouTubeRTMPSWorkspaceService(
        destinations: try destinations(),
        publisher: FakeDualRTMPSPublisher(),
        failureHandler: { Issue.record("unexpected failure: \($0)") })
      let waiter = Task { try await service.waitUntilPublishing() }

      _ = await service.finish()

      do {
        try await waiter.value
        Issue.record("expected stopped error")
      } catch {
        expectEqual(error as? YouTubeRTMPSWorkspaceServiceError, .stopped)
      }
    }

    @Test("LUB-1016: Fails and stops when pending media limit is exceeded")
    func failsAndStopsWhenPendingMediaLimitIsExceeded() async throws {
      let publisher = FakeDualRTMPSPublisher()
      let failure = DispatchSemaphore(value: 0)
      let service = YouTubeRTMPSWorkspaceService(
        destinations: try destinations(),
        publisher: publisher,
        pendingMediaLimit: 1,
        failureHandler: { error in
          expectEqual(error as? YouTubeRTMPSWorkspaceServiceError, .pendingMediaLimitExceeded)
          failure.signal()
        })
      let video = try await makeVideoSample()

      service.appendLandscapeVideo(video)
      service.appendPortraitVideo(video)
      await expectTrue(waits(for: failure, timeout: 2))
      let result = await service.finish()

      guard case .failure(let error) = result else {
        Issue.record("expected failure")
        return
      }
      expectEqual(error as? YouTubeRTMPSWorkspaceServiceError, .pendingMediaLimitExceeded)
      let snapshot = await publisher.snapshot()
      expectEqual(snapshot.startCount, 0)
      expectTrue(snapshot.stopCount >= 1)
    }

    private func destinations() throws -> YouTubeDualRTMPSDestinations {
      try YouTubeDualRTMPSDestinations(
        landscape: YouTubeRTMPSDestination(
          ingestionURL: try require(URL(string: "rtmps://a.rtmp.youtube.com/live2")),
          streamName: "landscape"),
        portrait: YouTubeRTMPSDestination(
          ingestionURL: try require(URL(string: "rtmps://b.rtmp.youtube.com/live2")),
          streamName: "portrait"))
    }

    private func makeVideoSample() async throws -> CMSampleBuffer {
      let output = EncodedRTMPSSampleOutput()
      let encoder = try H264VideoEncoder(
        configuration: H264VideoEncoderConfiguration(
          width: 320, height: 180, frameRate: 30, bitRate: 800_000)
      ) { output.append($0) }
      encoder.encode(
        pixelBuffer: try makePixelBuffer(width: 320, height: 180),
        presentationTime: CMTime(value: 60, timescale: 600),
        duration: CMTime(value: 20, timescale: 600))
      try await withCheckedThrowingContinuation { continuation in
        encoder.finish { continuation.resume(with: $0) }
      }
      return try require(try output.sampleBuffers().first)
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

    private func makePCMSample(frameCount: Int) throws -> CMSampleBuffer {
      let data = Data(repeating: 0, count: frameCount * 2 * MemoryLayout<Float32>.size)
      var blockBuffer: CMBlockBuffer?
      let blockStatus = CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault,
        memoryBlock: nil,
        blockLength: data.count,
        blockAllocator: nil,
        customBlockSource: nil,
        offsetToData: 0,
        dataLength: data.count,
        flags: 0,
        blockBufferOut: &blockBuffer)
      expectEqual(blockStatus, kCMBlockBufferNoErr)
      let buffer = try require(blockBuffer)
      data.withUnsafeBytes { bytes in
        let replaceStatus = CMBlockBufferReplaceDataBytes(
          with: bytes.baseAddress!,
          blockBuffer: buffer,
          offsetIntoDestination: 0,
          dataLength: data.count)
        expectEqual(replaceStatus, kCMBlockBufferNoErr)
      }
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
      var format: CMAudioFormatDescription?
      let formatStatus = CMAudioFormatDescriptionCreate(
        allocator: kCFAllocatorDefault,
        asbd: &stream,
        layoutSize: 0,
        layout: nil,
        magicCookieSize: 0,
        magicCookie: nil,
        extensions: nil,
        formatDescriptionOut: &format)
      expectEqual(formatStatus, noErr)
      var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 48_000),
        presentationTimeStamp: CMTime(value: 48_000, timescale: 48_000),
        decodeTimeStamp: .invalid)
      var sample: CMSampleBuffer?
      let sampleStatus = CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: buffer,
        formatDescription: format,
        sampleCount: frameCount,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &sample)
      expectEqual(sampleStatus, noErr)
      return try require(sample)
    }

    private func waits(for semaphore: DispatchSemaphore, timeout: TimeInterval) async -> Bool {
      await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
          continuation.resume(
            returning: waitForRTMPSWorkspaceSemaphore(semaphore, timeout: timeout))
        }
      }
    }
  }
}

private func waitForRTMPSWorkspaceSemaphore(_ semaphore: DispatchSemaphore, timeout: TimeInterval)
  -> Bool
{
  semaphore.wait(timeout: .now() + timeout) == .success
}

private actor FakeDualRTMPSPublisher: YouTubeRTMPSPublishing {
  struct Snapshot: Sendable {
    var startCount: Int
    var stopCount: Int
    var videoCanvases: [YouTubeRTMPSCanvas]
    var audioCanvases: [YouTubeRTMPSCanvas]
    var landscapeAudioSpecificConfig: Data
    var portraitAudioSpecificConfig: Data
    var videoFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoFormat]
    var audioFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSAudioFormat]
  }

  private var startCount = 0
  private var stopCount = 0
  private var videoCanvases: [YouTubeRTMPSCanvas] = []
  private var audioCanvases: [YouTubeRTMPSCanvas] = []
  private var landscapeAudioSpecificConfig = Data()
  private var portraitAudioSpecificConfig = Data()
  private var videoFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoFormat] = [:]
  private var audioFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSAudioFormat] = [:]

  func start(
    destinations _: YouTubeRTMPSDestinations,
    videoFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoFormat],
    audioFormats: [YouTubeRTMPSCanvas: YouTubeRTMPSAudioFormat]
  ) async throws {
    startCount += 1
    self.videoFormats = videoFormats
    self.audioFormats = audioFormats
    landscapeAudioSpecificConfig = audioFormats[.landscape]?.audioSpecificConfig ?? Data()
    portraitAudioSpecificConfig = audioFormats[.portrait]?.audioSpecificConfig ?? Data()
  }

  func appendVideo(
    _: YouTubeRTMPSVideoSample,
    canvas: YouTubeRTMPSCanvas
  ) async throws {
    videoCanvases.append(canvas)
  }

  func appendAudio(
    _: YouTubeRTMPSAudioSample,
    canvas: YouTubeRTMPSCanvas
  ) async throws {
    audioCanvases.append(canvas)
  }

  func stop() async { stopCount += 1 }

  func snapshot() -> Snapshot {
    Snapshot(
      startCount: startCount,
      stopCount: stopCount,
      videoCanvases: videoCanvases,
      audioCanvases: audioCanvases,
      landscapeAudioSpecificConfig: landscapeAudioSpecificConfig,
      portraitAudioSpecificConfig: portraitAudioSpecificConfig,
      videoFormats: videoFormats,
      audioFormats: audioFormats)
  }
}

private final class EncodedRTMPSSampleOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<CMSampleBuffer, Error>] = []

  func append(_ result: Result<CMSampleBuffer, Error>) {
    lock.withLock { results.append(result) }
  }

  func sampleBuffers() throws -> [CMSampleBuffer] {
    try lock.withLock { try results.map { try $0.get() } }
  }
}
