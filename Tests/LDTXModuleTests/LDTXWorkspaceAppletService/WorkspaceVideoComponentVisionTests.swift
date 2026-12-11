// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import CoreVideo
import Foundation
import LDTXCapture
import LDTXCorelibs
import LDTXInternalProtocols
import LDTXProgramRuntime
import LDTXTaskQueue
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
import Metal
import Testing

@Suite(.tags(.hard), .serialized)
@MainActor
struct WorkspaceVideoComponentVisionIntegrationTestSuite {
  @Test("LUB-1045: Generated components are rejected as OCR inputs", arguments: [false, true])
  func generatedComponentsAreRejectedAsOCRInputs(isClock: Bool) throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = makeRuntime(capture: capture)
    runtime.installComponentFrameRenderer(
      VideoComponentFrameRenderer(
        captureSessionCoordinator: capture))
    defer { runtime.shutdown() }
    let component =
      try isClock
      ? runtime.addClock(displayName: "Clock") : runtime.addTestPattern(displayName: "Pattern")
    do {
      _ = try runtime.addOcrVision(displayName: "OCR", videoComponentInternalID: component)
      Issue.record("Expected unsupported OCR input to be rejected")
    } catch let error as WorkspaceV4ValidationError {
      expectTrue(error.diagnostics.contains { $0.error == .unsupportedVisionInput })
    }
    expectTrue(runtime.definition.visions.isEmpty)
    expectTrue(runtime.definition.programs.isEmpty)
  }

  @Test("LUB-1045: Shared camera uses independent effects for OCR")
  func sharedCameraUsesIndependentEffectsForOCR() async throws {
    let service = ManualCameraCaptureService()
    let capture = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let runtime = makeRuntime(
      capture: capture,
      assignments: [
        1: .avCaptureDevice(uniqueID: "camera"), 2: .avCaptureDevice(uniqueID: "camera"),
      ])
    runtime.installComponentFrameRenderer(
      VideoComponentFrameRenderer(
        captureSessionCoordinator: capture,
        backgroundRemovalPreprocessorFactory: { device in ZeroAlphaPreprocessor(device: device) }))
    defer { runtime.shutdown() }
    try runtime.editDefinition { definition in
      definition.videoComponents = [Int64(1), 2].map { id in
        .with { wrapper in
          wrapper.videoComponent = .vfxSource(
            .with { source in
              source.internalID = id
              source.displayName = "Camera \(id)"
              source.deviceWidth = 1280
              source.deviceHeight = 720
              if id == 2 {
                source.effects = [
                  .with {
                    $0.videoEffect = .backgroundRemoval(.with { $0.model = .mediapipeLandscape })
                  }
                ]
              }
            })
        }
      }
    }
    let failures: Set<String> = await withCheckedContinuation { continuation in
      runtime.synchronizeCaptureInputs(availableCameraIDs: ["camera"]) {
        continuation.resume(returning: $0)
      }
    }
    expectTrue(failures.isEmpty)
    expectEqual(service.startCount, 1)
    _ = try require(try service.emitVideo(frameIndex: 1))
    let captured = try require(capture.latestVisionFrame(forCameraID: "camera"))
    expectEqual(CVPixelBufferGetWidth(captured.pixelBuffer), 1920)
    try expectEqual(runtime.visionInputSize(componentID: 1), CGSize(width: 1280, height: 720))
    let rawID = try runtime.addOcrVision(displayName: "Raw OCR", videoComponentInternalID: 1)
    let effectID = try runtime.addOcrVision(displayName: "Effect OCR", videoComponentInternalID: 2)
    let context = runtime.visionFeatureContext
    let raw = try await readyFrame(runtime: runtime, vision: try require(context.vision(rawID)))
    let effect = try await readyFrame(
      runtime: runtime, vision: try require(context.vision(effectID)))
    expectEqual(raw.image.extent, effect.image.extent)
    expectEqual(raw.image.extent, CGRect(x: 0, y: 0, width: 1280, height: 720))
    var croppedVision = try require(context.vision(rawID))
    croppedVision.regionOfInterest = .with {
      $0.x = .with { $0.num = 640 }
      $0.width = .with { $0.num = 640 }
    }
    let cropped = try await readyFrame(runtime: runtime, vision: croppedVision)
    expectEqual(cropped.image.extent, CGRect(x: 640, y: 0, width: 640, height: 720))
    // A zero-alpha effect produces black; the unprocessed synthetic pattern remains visible.
    try expectTrue(maximumLuma(raw.image) > 80)
    try expectTrue(maximumLuma(effect.image) < 5)
    expectEqual(service.startCount, 1)
    await withCheckedContinuation { continuation in capture.stopAndReset { continuation.resume() } }
  }

  @Test("LUB-1045: Unassigned source reports failure") func unassignedSourceReportsFailure()
    async throws
  {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = makeRuntime(capture: capture)
    let source = try runtime.addVFXSource(displayName: "Camera")
    let id = try runtime.addOcrVision(displayName: "OCR", videoComponentInternalID: source)
    let context = runtime.visionFeatureContext
    let vision = try require(context.vision(id))
    await #expect(throws: WorkspaceVisionFeatureError.vfxSourceHasNoPhysicalCamera) {
      try await context.frameForVision(vision)
    }
  }

  private func readyFrame(runtime: WorkspaceWindowRuntime, vision: Ldtx_Workspace_V4_OcrVision)
    async throws -> WorkspaceVisionAnalysisFrame
  {
    for _ in 0..<100 {
      do {
        return try await runtime.visionFeatureContext.frameForVision(vision)
      } catch WorkspaceVisionFeatureError.frameUnavailable {
        try await Task.sleep(for: .milliseconds(20))
      }
    }
    throw WorkspaceVisionFeatureError.frameUnavailable
  }

  private func maximumLuma(_ image: CIImage) throws -> UInt8 {
    let context = CIContext()
    let filter = try require(CIFilter(name: "CIAreaMaximum"))
    filter.setValue(image, forKey: kCIInputImageKey)
    filter.setValue(CIVector(cgRect: image.extent), forKey: kCIInputExtentKey)
    let output = try require(filter.outputImage)
    var pixel = [UInt8](repeating: 0, count: 4)
    context.render(
      output, toBitmap: &pixel, rowBytes: 4,
      bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8,
      colorSpace: CGColorSpaceCreateDeviceRGB())
    return pixel.prefix(3).max() ?? 0
  }

  private func makeRuntime(
    capture: WorkspaceCaptureSessionCoordinator,
    assignments: [Int64: WorkspacePhysicalDeviceID] = [:]
  ) -> WorkspaceWindowRuntime {
    let box = WorkspaceBox()
    let persistence = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: {
        try WorkspaceBundleValidatorV4.validate($0)
        box.workspace = $0
      }, url: nil)
    return WorkspaceWindowRuntime(
      persistence: persistence, captureSessionCoordinator: capture,
      physicalDeviceIDs: { assignments })
  }

  private final class WorkspaceBox {
    var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
  }
}

private final class ZeroAlphaPreprocessor: BackgroundRemovalPreprocessing {
  private let device: any MTLDevice
  init(device: any MTLDevice) { self.device = device }
  func process(pixelBuffer: CVPixelBuffer, sequenceNumber: UInt64)
    -> BackgroundRemovalPreprocessingResult
  {
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return .unavailable }
    let bytes = [UInt8](repeating: 0, count: width * height)
    bytes.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, width, height),
        mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width)
    }
    return .ready(alphaTexture: texture)
  }
}
