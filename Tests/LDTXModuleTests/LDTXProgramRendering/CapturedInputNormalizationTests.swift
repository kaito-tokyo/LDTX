// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import LDTXBackgroundSegmentation
import LDTXCapture
import LDTXCorelibs
import LDTXInternalProtocols
import LDTXProgramRendering
@_spi(CaptureConversion) @testable import LDTXProgramRuntime
import Metal
import Testing

@Suite(.tags(.hard)) struct CapturedInputNormalizationIntegrationTestSuite {
  @Test("LUB-1053: Canonical NV12 uses original buffer and range", arguments: [false, true])
  func canonicalNV12UsesOriginalBufferAndRange(video: Bool) throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: video, values: [81, 90, 240])
    let frame = fixture.frame(input)
    let output = try fixture.normalizer.normalize(frame)
    expectTrue(output.pixelBuffer === input)
    expectEqual(output.sourcePresentationTime, frame.sourcePresentationTime)
    expectEqual(output.captureSessionID, frame.captureSessionID)
    expectEqual(output.sequenceNumber, frame.sequenceNumber)
  }

  @Test("LUB-1053: Accepted frames are cached and passed through unchanged")
  func acceptedFramesAreCachedAndPassedThroughUnchanged() throws {
    let fixture = try Fixture()
    let pipeline = VideoInputPreprocessingPipeline(device: fixture.device)
    pipeline.synchronize(specifications: [
      "camera": .init(cameraID: "camera", captureSessionID: UUID(), mode: .passthrough)
    ])
    let input = try fixture.nv12(video: false, values: [54, 98, 255])
    let firstFrame = fixture.frame(input)
    guard case .ready(let first) = pipeline.process(firstFrame, forInputKey: "camera"),
      case .ready(let repeated) = pipeline.process(firstFrame, forInputKey: "camera")
    else {
      Issue.record("Validation failed")
      return
    }
    expectTrue(first.frame.pixelBuffer === input)
    expectTrue(repeated.frame.pixelBuffer === input)
  }

  @Test("LUB-1053: SMPTE 240M transfer is accepted as BT.709 without conversion")
  func smpte240MTransferIsAcceptedAsBT709WithoutConversion() throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: true, values: [81, 90, 240])
    CVBufferSetAttachment(
      input, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_240M_1995,
      .shouldPropagate)
    try expectTrue(fixture.normalizer.normalize(fixture.frame(input)).pixelBuffer === input)
    expectTrue(
      CFEqual(
        CVBufferCopyAttachment(input, kCVImageBufferTransferFunctionKey, nil),
        kCVImageBufferTransferFunction_SMPTE_240M_1995))
  }

  @Test("LUB-1053: Untagged NV12 is accepted as BT.709", arguments: [false, true])
  func untaggedNV12IsAcceptedAsBT709(video: Bool) throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: video, values: [81, 90, 240])
    CVBufferRemoveAllAttachments(input)
    let frame = fixture.frame(input)
    try expectTrue(fixture.normalizer.normalize(frame).pixelBuffer === input)
    expectTrue(CVBufferCopyAttachment(input, kCVImageBufferYCbCrMatrixKey, nil) == nil)
  }

  @Test(
    "LUB-1053: Non-BT.709 declarations make the input unavailable",
    arguments: [
      (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4),
      (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995),
      (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65),
      (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020),
      (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
      (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG),
      (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB),
    ].map { ($0.0 as String, $0.1 as String) })
  func nonBT709DeclarationsMakeTheInputUnavailable(key: String, value: String) throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: true, values: [81, 90, 240])
    CVBufferSetAttachment(input, key as CFString, value as CFString, .shouldPropagate)
    #expect(throws: CapturedInputNormalizer.Failure.self) {
      try fixture.normalizer.normalize(fixture.frame(input))
    }
  }

  @Test("LUB-1053: Color space synthesized from accepted tags is accepted")
  func colorSpaceSynthesizedFromAcceptedTagsIsAccepted() throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: true, values: [81, 90, 240])
    CVBufferSetAttachment(
      input, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_240M_1995,
      .shouldPropagate)
    let tags = try require(CVBufferCopyAttachments(input, .shouldPropagate))
    let space = try require(CVImageBufferCreateColorSpaceFromAttachments(tags)).takeRetainedValue()
    CVBufferSetAttachment(input, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
    try expectTrue(fixture.normalizer.normalize(fixture.frame(input)).pixelBuffer === input)
  }

  @Test("LUB-1053: Color profiles make the input unavailable")
  func colorProfilesMakeTheInputUnavailable() throws {
    let fixture = try Fixture()
    let space = try require(CGColorSpace(name: CGColorSpace.itur_709))
    let profile = try require(space.copyICCData())
    for (key, value) in [
      (kCVImageBufferICCProfileKey, profile as CFTypeRef),
      (kCVImageBufferCGColorSpaceKey, space as CFTypeRef),
    ] {
      let input = try fixture.nv12(video: true, values: [81, 90, 240])
      CVBufferSetAttachment(input, key, value, .shouldPropagate)
      #expect(throws: CapturedInputNormalizer.Failure.self) {
        try fixture.normalizer.normalize(fixture.frame(input))
      }
    }
  }

  @Test(
    "LUB-1053: Layouts other than 8-bit NV12 make the input unavailable",
    arguments: [
      kCVPixelFormatType_32BGRA, kCVPixelFormatType_422YpCbCr8,
      kCVPixelFormatType_422YpCbCr8_yuvs, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
      kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    ])
  func layoutsOtherThan8BitNV12MakeTheInputUnavailable(format: OSType) throws {
    let fixture = try Fixture()
    let input = try fixture.buffer(format)
    #expect(throws: CapturedInputNormalizer.Failure.self) {
      try fixture.normalizer.normalize(fixture.frame(input))
    }
  }

  @Test("LUB-1053: CLI resize keeps format, range and values", arguments: [false, true])
  func cliResizeKeepsFormatRangeAndValues(video: Bool) throws {
    let fixture = try Fixture()
    let input = try fixture.nv12(video: video, values: [81, 90, 240])
    CVBufferRemoveAllAttachments(input)
    let output = try fixture.normalizer.normalize(pixelBuffer: input, width: 8, height: 2)
    expectTrue(output !== input)
    expectTrue(CVPixelBufferGetWidth(output) == 8 && CVPixelBufferGetHeight(output) == 2)
    expectEqual(CVPixelBufferGetPixelFormatType(output), CVPixelBufferGetPixelFormatType(input))
    let actual = try fixture.values(output)
    expectEqual(actual, [81, 90, 240], "\(actual)")
    expectTrue(
      CFEqual(
        CVBufferCopyAttachment(output, kCVImageBufferYCbCrMatrixKey, nil),
        kCVImageBufferYCbCrMatrix_ITU_R_709_2))
    expectTrue(CVBufferCopyAttachment(input, kCVImageBufferYCbCrMatrixKey, nil) == nil)
  }

  @Test("LUB-1053: Unknown input does not stop other camera or overlay frames and can recover")
  func unknownInputDoesNotStopOtherCameraOrOverlayFramesAndCanRecover() async throws {
    let good = ManualCameraCaptureService()
    let bad = ManualCameraCaptureService()
    let pool = ManualServicePool([good, bad])
    let workspace = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { pool.next() })
    for ids: Set<String> in [["good"], ["good", "bad"]] {
      await withCheckedContinuation { continuation in
        workspace.synchronizePhysicalInputCaptures(
          videoCameraIDs: ids, audioDeviceIDs: [], availableCameraIDs: ids,
          canvasWidth: 16, canvasHeight: 16, frameRate: 30,
          completionHandler: { _ in continuation.resume() })
      }
    }
    let goodStep = CompositeProgramStep(
      id: "good", component: .inputCameraDevice(InputDeviceComponent()))
    let badStep = CompositeProgramStep(
      id: "bad",
      component: .inputCameraDevice(
        InputDeviceComponent(destinationScaleX: 0.25, destinationScaleY: 0.25)))
    let overlay = CompositeProgramStep(
      id: "overlay",
      component: .fillSolidColor(FillSolidColorComponent(red: 1, green: 0, blue: 0, alpha: 0.25)))
    let composite = CompositeProgramDefinition(steps: [overlay, badStep, goodStep])
    let goodKey = composite.inputCameraDeviceMappingKey(for: goodStep)
    let badKey = composite.inputCameraDeviceMappingKey(for: badStep)
    var configuration = ProgramRuntimeConfiguration(
      composite: composite, audioChannels: [], canvasWidth: 16, canvasHeight: 16, outputWidth: 16,
      outputHeight: 16, frameRate: 30, timeSeconds: 0,
      videoPTSMasterCameraID: "good", cameraIDsByInputKey: [goodKey: "good", badKey: "bad"],
      cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [])
    let renderer = ActiveProgramRenderer(captureSessionCoordinator: workspace)
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    let waiting = try renderer.render(configuration: configuration, sessionID: 1, frameID: 0)
    expectTrue(waiting.isPreparingRenderResources)
    _ = try require(try good.emitVideo(frameIndex: 1))
    let fixture = try Fixture()
    let invalidBuffer = try fixture.nv12(video: false, values: [81, 90, 240], iosurface: false)
    CVBufferSetAttachment(
      invalidBuffer, kCVImageBufferTransferFunctionKey, "unknown-transfer" as CFString,
      .shouldPropagate)
    expectTrue(CVBufferCopyAttachment(invalidBuffer, kCVImageBufferTransferFunctionKey, nil) != nil)
    expectTrue(bad.emit(try makeSample(invalidBuffer), kind: .video))
    let first = try renderer.render(configuration: configuration, sessionID: 1, frameID: 1)
    _ = try require(try good.emitVideo(frameIndex: 12))
    let second = try renderer.render(configuration: configuration, sessionID: 1, frameID: 2)
    expectTrue(first.frameID == 1 && second.frameID == 2)
    expectTrue(!first.isPreparingRenderResources && !second.isPreparingRenderResources)
    expectTrue(hash(first.pixelBuffer) != hash(second.pixelBuffer))
    expectEqual(second.presentationTime, CMTime(value: 12, timescale: 30))
    configuration.composite.steps[0].component = .fillSolidColor(
      FillSolidColorComponent(red: 0, green: 1, blue: 0, alpha: 0.25))
    let third = try renderer.render(configuration: configuration, sessionID: 1, frameID: 3)
    expectTrue(hash(second.pixelBuffer) != hash(third.pixelBuffer))
    expectTrue(!third.isPreparingRenderResources)
    // A new known frame recovers the failed input without a pipeline rebuild.
    _ = try require(try bad.emitVideo(frameIndex: 15))
    let recovered = try renderer.render(configuration: configuration, sessionID: 1, frameID: 4)
    expectTrue(!recovered.isPreparingRenderResources)
    await withCheckedContinuation { continuation in workspace.stopAndReset { continuation.resume() }
    }
  }

  @Test("LUB-1053: NV12 runs through real background removal preprocessor")
  func nv12RunsThroughRealBackgroundRemovalPreprocessor() async throws {
    let fixture = try Fixture()
    let pipeline = VideoInputPreprocessingPipeline(
      device: fixture.device,
      backgroundRemovalPreprocessorFactory: { BackgroundRemovalVideoInputPreprocessor(device: $0) })
    let frame = fixture.frame(try fixture.nv12(video: true, values: [128, 90, 64]))
    pipeline.synchronize(specifications: [
      "camera": .init(
        cameraID: "camera", captureSessionID: frame.captureSessionID, mode: .backgroundRemoval)
    ])
    for _ in 0..<1000 {
      switch pipeline.process(frame, forInputKey: "camera") {
      case .ready(let prepared):
        expectEqual(CVPixelBufferGetPlaneCount(prepared.frame.pixelBuffer), 2)
        expectTrue(prepared.frame.pixelBuffer === frame.pixelBuffer)
        expectTrue(prepared.alphaTexture != nil)
        expectEqual(prepared.frame.sourcePresentationTime, frame.sourcePresentationTime)
        return
      case .preparing: try await Task.sleep(for: .milliseconds(20))
      case .unavailable:
        Issue.record("Real background removal rejected NV12")
        return
      }
    }
    Issue.record("Real background-removal model did not become ready within 20 seconds")
  }

  @Test("LUB-1053: Transient background preparation still marks preview preparing")
  func transientBackgroundPreparationStillMarksPreviewPreparing() async throws {
    let camera = ManualCameraCaptureService()
    let workspace = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { camera })
    await withCheckedContinuation { continuation in
      workspace.synchronizePhysicalInputCaptures(
        videoCameraIDs: ["camera"], audioDeviceIDs: [], availableCameraIDs: ["camera"],
        canvasWidth: 16, canvasHeight: 16, frameRate: 30,
        completionHandler: { _ in continuation.resume() })
    }
    _ = try require(try camera.emitVideo(frameIndex: 1))
    let step = CompositeProgramStep(
      id: "camera", component: .inputCameraDevice(InputDeviceComponent()))
    let composite = CompositeProgramDefinition(steps: [step])
    let key = composite.inputCameraDeviceMappingKey(for: step)
    let configuration = ProgramRuntimeConfiguration(
      composite: composite, audioChannels: [], canvasWidth: 16, canvasHeight: 16,
      outputWidth: 16, outputHeight: 16, frameRate: 30, timeSeconds: 0,
      videoPTSMasterCameraID: "camera", cameraIDsByInputKey: [key: "camera"],
      cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [key])
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: workspace,
      backgroundRemovalPreprocessorFactory: { _ in PreparingBackgroundRemoval() })
    renderer.beginSession(1)
    try expectTrue(
      renderer.render(configuration: configuration, sessionID: 1, frameID: 1)
        .isPreparingRenderResources)
    renderer.endSession(1)
    await withCheckedContinuation { continuation in workspace.stopAndReset { continuation.resume() }
    }
  }

  private struct Fixture {
    let device: MTLDevice
    let normalizer: CapturedInputNormalizer
    init() throws {
      device = try require(MTLCreateSystemDefaultDevice())
      normalizer = CapturedInputNormalizer(device: device)
    }
    func buffer(_ format: OSType, iosurface: Bool = true) throws -> CVPixelBuffer {
      var buffer: CVPixelBuffer?
      try require(
        CVPixelBufferCreate(
          nil, 4, 4, format,
          (iosurface
            ? [
              kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
            ] : [:])
            as CFDictionary, &buffer) == kCVReturnSuccess)
      return try require(buffer)
    }
    func frame(_ buffer: CVPixelBuffer, sequence: UInt64 = 31) -> CapturedVideoFrame {
      CapturedVideoFrame(
        pixelBuffer: buffer, sourcePresentationTime: CMTime(value: 31, timescale: 60),
        captureSessionID: UUID(), sequenceNumber: sequence)
    }
    func attach(
      _ buffer: CVPixelBuffer, primaries: CFString = kCVImageBufferColorPrimaries_ITU_R_709_2,
      transfer: CFString = kCVImageBufferTransferFunction_ITU_R_709_2,
      matrix: CFString = kCVImageBufferYCbCrMatrix_ITU_R_709_2
    ) {
      CVBufferSetAttachments(
        buffer,
        [
          kCVImageBufferColorPrimariesKey: primaries, kCVImageBufferTransferFunctionKey: transfer,
          kCVImageBufferYCbCrMatrixKey: matrix,
        ] as CFDictionary, .shouldPropagate)
    }
    func nv12(video: Bool, values: [Int], iosurface: Bool = true) throws -> CVPixelBuffer {
      let buffer = try buffer(
        video
          ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
          : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, iosurface: iosurface)
      CVPixelBufferLockBaseAddress(buffer, [])
      for plane in 0..<2 {
        let ptr = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
          .assumingMemoryBound(to: UInt8.self)
        for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
          for x in 0..<4 {
            ptr[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) + x] = UInt8(
              values[plane == 0 ? 0 : 1 + x % 2])
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, [])
      attach(buffer)
      return buffer
    }
    func values(_ buffer: CVPixelBuffer) throws -> [Int] {
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let y = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(
        to: UInt8.self)
      let uv = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(
        to: UInt8.self)
      return [Int(y[0]), Int(uv[0]), Int(uv[1])]
    }
  }

  private func makeSample(_ buffer: CVPixelBuffer) throws -> CMSampleBuffer {
    var format: CMVideoFormatDescription?
    try require(
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format) == noErr)
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: CMTime(value: 1, timescale: 30), decodeTimeStamp: .invalid)
    try require(
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescription: #require(format),
        sampleTiming: &timing, sampleBufferOut: &sample) == noErr)
    return try require(sample)
  }

  private func hash(_ buffer: CVPixelBuffer) -> Int {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let ptr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    var result = 0
    for y in 0..<CVPixelBufferGetHeight(buffer) {
      for x in 0..<CVPixelBufferGetWidth(buffer) {
        result = result &* 31 &+ Int(ptr[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x])
      }
    }
    return result
  }
}

private final class ManualServicePool: @unchecked Sendable {
  let lock = NSLock()
  var services: [ManualCameraCaptureService]
  init(_ services: [ManualCameraCaptureService]) { self.services = services }
  func next() -> ManualCameraCaptureService { lock.withLock { services.removeFirst() } }
}

private final class PreparingBackgroundRemoval: BackgroundRemovalPreprocessing {
  func process(pixelBuffer: CVPixelBuffer, sequenceNumber: UInt64)
    -> BackgroundRemovalPreprocessingResult
  { .preparing }
}
