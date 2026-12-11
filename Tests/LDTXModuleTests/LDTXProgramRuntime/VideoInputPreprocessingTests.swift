// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import LDTXInternalProtocols
@testable import LDTXProgramRuntime
import Metal
import Testing

@Suite(.tags(.hard))
struct VideoInputPreprocessingIntegrationTestSuite {
  @Test("LUB-1053: Passthrough keeps captured pixel buffer unmodified")
  func passthroughKeepsCapturedPixelBufferUnmodified() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let pixelBuffer = try makePixelBuffer()
    let frame = CapturedVideoFrame(
      pixelBuffer: pixelBuffer,
      sourcePresentationTime: CMTime(value: 7, timescale: 60),
      captureSessionID: UUID(),
      sequenceNumber: 42
    )

    let result = CameraInputStage(device: device).process(
      frame, cameraID: "camera", mode: .passthrough)

    guard case .ready(let prepared) = result else {
      Issue.record("Passthrough must make the captured frame ready")
      return
    }
    expectTrue(prepared.frame.pixelBuffer === pixelBuffer)
    expectEqual(prepared.frame.sourcePresentationTime, frame.sourcePresentationTime)
    expectEqual(prepared.frame.sequenceNumber, frame.sequenceNumber)
    expectTrue(prepared.alphaTexture == nil)
    expectTrue(prepared.alphaMaskKind == nil)
  }

  @Test("LUB-1053: Renderers sharing a stage segment each camera frame with one model")
  func renderersSharingAStageSegmentEachCameraFrameWithOneModel() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let mask = try require(makeMaskTexture(device: device))
    let factory = CountingFactory { MaskPreprocessor(mask: mask) }
    let stage = CameraInputStage(
      device: device, backgroundRemovalPreprocessorFactory: factory.make)
    let landscape = VideoInputPreprocessingPipeline(stage: stage)
    let portrait = VideoInputPreprocessingPipeline(stage: stage)
    let captureSessionID = UUID()
    let specification = VideoInputPipelineSpecification(
      cameraID: "camera", captureSessionID: captureSessionID, mode: .backgroundRemoval)
    landscape.synchronize(specifications: ["main": specification])
    portrait.synchronize(specifications: ["inset": specification])
    let frame = CapturedVideoFrame(
      pixelBuffer: try makePixelBuffer(),
      sourcePresentationTime: CMTime(value: 1, timescale: 60),
      captureSessionID: captureSessionID,
      sequenceNumber: 1
    )

    let results = [
      landscape.process(frame, forInputKey: "main"),
      portrait.process(frame, forInputKey: "inset"),
    ]

    expectEqual(factory.count, 1)
    for result in results {
      guard case .ready(let prepared) = result else {
        Issue.record("Both renderers must receive the shared mask")
        continue
      }
      expectTrue(prepared.alphaTexture === mask)
      expectTrue(prepared.frame.pixelBuffer === frame.pixelBuffer)
    }
    expectTrue(landscape.id != portrait.id)
  }

  @Test("LUB-1053: A new capture session rebuilds the camera's segmentation model")
  func newCaptureSessionRebuildsTheCamerasSegmentationModel() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let mask = try require(makeMaskTexture(device: device))
    let factory = CountingFactory { MaskPreprocessor(mask: mask) }
    let stage = CameraInputStage(
      device: device, backgroundRemovalPreprocessorFactory: factory.make)
    let pixelBuffer = try makePixelBuffer()

    for (sessionID, sequenceNumber) in [(UUID(), UInt64(1)), (UUID(), 1)] {
      _ = stage.process(
        CapturedVideoFrame(
          pixelBuffer: pixelBuffer, sourcePresentationTime: .zero,
          captureSessionID: sessionID, sequenceNumber: sequenceNumber),
        cameraID: "camera", mode: .backgroundRemoval)
    }

    expectEqual(factory.count, 2)
  }

  @Test("LUB-1053: Idle camera state and segmentation models are released")
  func idleCameraStateAndSegmentationModelsAreReleased() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let mask = try require(makeMaskTexture(device: device))
    let factory = CountingFactory { MaskPreprocessor(mask: mask) }
    let clock = TestUptime()
    let stage = CameraInputStage(
      device: device, backgroundRemovalPreprocessorFactory: factory.make,
      uptime: { clock.now })
    let captureSessionID = UUID()
    let pixelBuffer = try makePixelBuffer()
    func process(_ cameraID: String, _ mode: VideoInputPreprocessingMode) {
      _ = stage.process(
        CapturedVideoFrame(
          pixelBuffer: pixelBuffer, sourcePresentationTime: .zero,
          captureSessionID: captureSessionID, sequenceNumber: 1),
        cameraID: cameraID, mode: mode)
    }

    process("segmented", .backgroundRemoval)
    process("other", .passthrough)
    clock.now += CameraInputStage.backgroundRemovalIdleLimit
    process("segmented", .passthrough)

    var cached = stage.cachedCameraIDsForTesting
    expectEqual(cached.validation, ["segmented", "other"])
    expectTrue(cached.backgroundRemoval.isEmpty)

    clock.now += CameraInputStage.validationIdleLimit
    process("segmented", .backgroundRemoval)

    cached = stage.cachedCameraIDsForTesting
    expectEqual(cached.validation, ["segmented"])
    expectEqual(cached.backgroundRemoval, ["segmented"])
    expectEqual(factory.count, 2)
  }

  @Test("LUB-1053: Pipeline rebuilds all blocks when specification changes")
  func pipelineRebuildsAllBlocksWhenSpecificationChanges() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let pipeline = VideoInputPreprocessingPipeline(
      device: device
    )
    let firstSessionID = UUID()
    let initial = [
      "input": VideoInputPipelineSpecification(
        cameraID: "camera",
        captureSessionID: firstSessionID,
        mode: .passthrough
      )
    ]

    expectTrue(pipeline.synchronize(specifications: initial))
    expectTrue(!pipeline.synchronize(specifications: initial))

    let restarted = [
      "input": VideoInputPipelineSpecification(
        cameraID: "camera",
        captureSessionID: UUID(),
        mode: .passthrough
      )
    ]
    expectTrue(pipeline.synchronize(specifications: restarted))

    let reconfigured = [
      "input": VideoInputPipelineSpecification(
        cameraID: "camera",
        captureSessionID: restarted["input"]?.captureSessionID,
        mode: .backgroundRemoval
      )
    ]
    expectTrue(pipeline.synchronize(specifications: reconfigured))
  }

  @Test("LUB-1053: Pipeline uses injected background removal implementation")
  func pipelineUsesInjectedBackgroundRemovalImplementation() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    var factoryCallCount = 0
    let pipeline = VideoInputPreprocessingPipeline(
      device: device,
      backgroundRemovalPreprocessorFactory: { _ in
        factoryCallCount += 1
        return UnavailableBackgroundRemovalPreprocessor()
      }
    )
    let specification = [
      "input": VideoInputPipelineSpecification(
        cameraID: "camera",
        captureSessionID: UUID(),
        mode: .backgroundRemoval
      )
    ]

    expectTrue(pipeline.synchronize(specifications: specification))
    expectEqual(factoryCallCount, 0)

    let frame = CapturedVideoFrame(
      pixelBuffer: try makePixelBuffer(),
      sourcePresentationTime: CMTime(value: 7, timescale: 60),
      captureSessionID: UUID(),
      sequenceNumber: 42
    )
    guard case .unavailable = pipeline.process(frame, forInputKey: "input") else {
      Issue.record("The injected background-removal implementation must handle the frame")
      return
    }
    expectEqual(factoryCallCount, 1)
  }

  @Test("LUB-1053: Background removal receives the original captured frame")
  func backgroundRemovalReceivesTheOriginalCapturedFrame() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let spy = BackgroundRemovalSpy()
    let pipeline = VideoInputPreprocessingPipeline(
      device: device,
      backgroundRemovalPreprocessorFactory: { _ in spy }
    )
    let captureSessionID = UUID()
    expectTrue(
      pipeline.synchronize(specifications: [
        "input": VideoInputPipelineSpecification(
          cameraID: "camera",
          captureSessionID: captureSessionID,
          mode: .backgroundRemoval
        )
      ]))
    let pixelBuffer = try makePixelBuffer()
    let frame = CapturedVideoFrame(
      pixelBuffer: pixelBuffer,
      sourcePresentationTime: CMTime(value: 91, timescale: 60),
      captureSessionID: captureSessionID,
      sequenceNumber: 42
    )

    _ = pipeline.process(frame, forInputKey: "input")

    expectTrue(spy.pixelBuffer === pixelBuffer)
    expectEqual(spy.sequenceNumber, 42)
  }

  private func makeMaskTexture(device: MTLDevice) -> MTLTexture? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r16Float, width: 4, height: 4, mipmapped: false)
    return device.makeTexture(descriptor: descriptor)
  }

  private func makePixelBuffer() throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      16,
      16,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
      &pixelBuffer)
    expectEqual(status, kCVReturnSuccess)
    return try require(pixelBuffer)
  }
}

private final class UnavailableBackgroundRemovalPreprocessor: BackgroundRemovalPreprocessing {
  func process(
    pixelBuffer: CVPixelBuffer,
    sequenceNumber: UInt64
  ) -> BackgroundRemovalPreprocessingResult {
    .unavailable
  }
}

private final class BackgroundRemovalSpy: BackgroundRemovalPreprocessing {
  private(set) var pixelBuffer: CVPixelBuffer?
  private(set) var sequenceNumber: UInt64?

  func process(
    pixelBuffer: CVPixelBuffer,
    sequenceNumber: UInt64
  ) -> BackgroundRemovalPreprocessingResult {
    self.pixelBuffer = pixelBuffer
    self.sequenceNumber = sequenceNumber
    return .unavailable
  }
}

private final class MaskPreprocessor: BackgroundRemovalPreprocessing {
  private let mask: any MTLTexture

  init(mask: any MTLTexture) {
    self.mask = mask
  }

  func process(
    pixelBuffer: CVPixelBuffer,
    sequenceNumber: UInt64
  ) -> BackgroundRemovalPreprocessingResult {
    .ready(alphaTexture: mask)
  }
}

private final class CountingFactory {
  private let body: () -> any BackgroundRemovalPreprocessing
  private(set) var count = 0

  init(_ body: @escaping () -> any BackgroundRemovalPreprocessing) {
    self.body = body
  }

  func make(_ device: any MTLDevice) -> any BackgroundRemovalPreprocessing {
    count += 1
    return body()
  }
}

// @unchecked Sendable: tests read and advance `now` on one thread.
private final class TestUptime: @unchecked Sendable {
  var now: TimeInterval = 100
}
