// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
@testable import LDTXCapture
@_spi(CaptureConversion) @testable import LDTXProgramRuntime
import LDTXVideoComposition
@testable import LDTXVideoRendering
import Metal
import Testing

@Suite(.tags(.hard)) struct CameraInputFormatIntegrationTestSuite {
  @Test("LUB-1053: Capture requests only 8-bit NV12")
  func captureRequestsOnly8BitNV12() {
    let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let bgra = kCVPixelFormatType_32BGRA
    expectEqual(CaptureSessionManager.preferredVideoPixelFormat(from: [bgra, full, video]), video)
    expectEqual(CaptureSessionManager.preferredVideoPixelFormat(from: [bgra, full]), full)
    expectTrue(CaptureSessionManager.preferredVideoPixelFormat(from: [bgra]) == nil)
    expectTrue(
      CaptureSessionManager.preferredVideoPixelFormat(from: [kCVPixelFormatType_422YpCbCr8]) == nil)
    expectTrue(
      CaptureSessionManager.preferredVideoPixelFormat(from: [kCVPixelFormatType_32ARGB]) == nil)
    expectTrue(CaptureSessionManager.preferredVideoPixelFormat(from: []) == nil)
  }

  @Test(
    "LUB-1053: NV12 range has numerically correct endpoints and color", arguments: [false, true])
  func nv12RangeHasNumericallyCorrectEndpointsAndColor(video: Bool)
    throws
  {
    let context = try Context()
    let format =
      video
      ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    for (sample, expected) in [
      ([16, 128, 128], video ? [0, 128, 128] : [16, 128, 128]),
      ([235, 128, 128], video ? [255, 128, 128] : [235, 128, 128]),
      ([81, 90, 240], video ? [75, 85, 255] : [81, 90, 240]),
    ] {
      let buffer = try context.buffer(format)
      CVPixelBufferLockBaseAddress(buffer, [])
      for plane in 0..<2 {
        let address = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
          .assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
          for column in 0..<4 {
            address[row * stride + column] = UInt8(sample[plane == 0 ? 0 : 1 + column % 2])
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, [])
      let output = try context.render(buffer)
      let actual = try context.values(output)
      for (a, e) in zip(actual, expected) { expectTrue(abs(a - e) <= 1) }
    }
  }

  @Test("LUB-1053: BGRA is unavailable and NV12 passes through with its metadata")
  func bgraIsUnavailableAndNV12PassesThroughWithItsMetadata() throws {
    let context = try Context()
    #expect(throws: CapturedInputNormalizer.Failure.self) {
      try context.render(context.buffer(kCVPixelFormatType_32BGRA))
    }
    let buffer = try context.nv12([54, 98, 255])
    let frame = CapturedVideoFrame(
      pixelBuffer: buffer, sourcePresentationTime: CMTime(value: 41, timescale: 30),
      captureSessionID: UUID(), sequenceNumber: 19)
    let normalized = try context.normalizer.normalize(frame)
    expectTrue(normalized.pixelBuffer === buffer)
    expectEqual(normalized.captureSessionID, frame.captureSessionID)
    expectEqual(normalized.sourcePresentationTime, frame.sourcePresentationTime)
    expectEqual(normalized.sequenceNumber, 19)
  }

  @Test("LUB-1053: Unsupported packed format is rejected at input boundary")
  func unsupportedPackedFormatIsRejectedAtInputBoundary() throws {
    let context = try Context()
    let buffer = try context.buffer(kCVPixelFormatType_32ARGB)
    #expect(throws: VideoCompositorError.self) {
      try VideoInputMetalTextures(pixelBuffer: buffer, device: context.device)
    }
  }

  @Test("LUB-1053: Explicit unsupported color metadata is rejected and next render recovers")
  func explicitUnsupportedColorMetadataIsRejectedAndNextRenderRecovers() throws {
    let context = try Context()
    let buffer = try context.nv12([54, 98, 255])
    CVBufferSetAttachment(
      buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
    #expect(throws: CapturedInputNormalizer.Failure.self) { try context.render(buffer) }
    CVBufferRemoveAttachment(buffer, kCVImageBufferYCbCrMatrixKey)
    let result = try context.values(context.render(buffer))
    for (a, e) in zip(result, [54, 98, 255]) { expectTrue(abs(a - e) <= 1) }
  }

  @Test("LUB-1053: NV12 supports coverage masks")
  func nv12SupportsCoverageMasks() throws {
    let context = try Context()
    let mask = try context.mask(.r8Uint, value: 128)
    let output = try context.render(
      context.nv12([54, 98, 255]), mask: mask, alphaMaskKind: .oneComponent8)
    // Half coverage puts Cr exactly between two code values (191.5).
    for (actual, expected) in zip(try context.values(output), [27, 113, 192]) {
      expectTrue(abs(actual - expected) <= 1)
    }
  }

  @Test(
    "LUB-1053: NV12 keeps the foreground where its share reaches one half",
    arguments: [(UInt8(128), [54, 98, 255]), (UInt8(127), [0, 128, 128])])
  func nv12KeepsTheForegroundWhereItsShareReachesOneHalf(share: UInt8, expected: [Int]) throws {
    let context = try Context()
    let mask = try context.mask(.r8Unorm, value: share)
    let output = try context.render(
      context.nv12([54, 98, 255]), mask: mask, alphaMaskKind: .foregroundShare)
    // The share is not blended: the pixel is either the frame or the cleared canvas.
    for (actual, expected) in zip(try context.values(output), expected) {
      expectTrue(abs(actual - expected) <= 1, "share=\(share)")
    }
  }

  @Test("LUB-1053: NV12 crop and reversed axes use actual input dimensions")
  func nv12CropAndReversedAxesUseActualInputDimensions() throws {
    let context = try Context()
    // Left half red, right half blue. Crop only the right half, reversed.
    let buffer = try context.nv12([54, 98, 255], right: [18, 255, 116])
    let output = try context.render(buffer, sourceRect: SIMD4(1, 1, -0.5, -1))
    // The center of the crop remains blue despite both reversed axes.
    try expectEqual(context.values(output, x: 1, y: 1)[0], 18)
  }

  @Test(
    "LUB-1053: Input buffers are released after success and encoding failure",
    arguments: [false, true]) func inputBuffersAreReleasedAfterSuccessAndEncodingFailure(
      fail: Bool
    ) throws
  {
    let context = try Context()
    weak var releasedBuffer: CVPixelBuffer?
    try autoreleasepool {
      let buffer = try context.nv12([54, 98, 255], iosurface: !fail)
      releasedBuffer = buffer
      if fail {
        CVBufferSetAttachment(
          buffer, kCVImageBufferColorPrimariesKey, "unknown-primaries" as CFString,
          .shouldPropagate)
        #expect(throws: CapturedInputNormalizer.Failure.self) { try context.render(buffer) }
      } else {
        let result = try context.values(context.render(buffer))
        for (a, e) in zip(result, [54, 98, 255]) { expectTrue(abs(a - e) <= 1) }
      }
    }
    expectTrue(releasedBuffer == nil)
  }

  private struct Context {
    let device: MTLDevice
    let compositor: CanvasVideoCompositor
    let normalizer: CapturedInputNormalizer
    init() throws {
      device = try require(MTLCreateSystemDefaultDevice())
      normalizer = CapturedInputNormalizer(device: device)
      compositor = try CanvasVideoCompositor(
        configuration: .init(width: 4, height: 4, pixelBufferPoolMinimumBufferCount: 1),
        device: device)
    }
    func buffer(_ format: OSType, iosurface: Bool = true) throws -> CVPixelBuffer {
      var optional: CVPixelBuffer?
      try require(
        CVPixelBufferCreate(
          nil, 4, 4, format,
          (iosurface
            ? [
              kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
            ] : [:])
            as CFDictionary, &optional) == kCVReturnSuccess)
      return try require(optional)
    }
    /// Full-range NV12 filled with `left` YCbCr, or `left`/`right` halves.
    func nv12(_ left: [Int], right: [Int]? = nil, iosurface: Bool = true) throws -> CVPixelBuffer {
      let buffer = try buffer(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, iosurface: iosurface)
      CVPixelBufferLockBaseAddress(buffer, [])
      for plane in 0..<2 {
        let address = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
          .assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
        for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
          for column in 0..<4 {
            let pixelX = plane == 0 ? column : (column / 2) * 2
            let value = pixelX >= 2 ? (right ?? left) : left
            address[row * stride + column] = UInt8(value[plane == 0 ? 0 : 1 + column % 2])
          }
        }
      }
      CVPixelBufferUnlockBaseAddress(buffer, [])
      return buffer
    }
    func render(
      _ buffer: CVPixelBuffer, mask: MTLTexture? = nil,
      alphaMaskKind: MetalVideoAlphaMaskKind? = nil,
      sourceRect: SIMD4<Float> = SIMD4(0, 0, 1, 1)
    ) throws -> CVPixelBuffer {
      let frame = CapturedVideoFrame(
        pixelBuffer: buffer, sourcePresentationTime: .zero, captureSessionID: UUID(),
        sequenceNumber: 1)
      let normalized = try normalizer.normalize(frame)
      let input = PreparedVideoInput(
        frame: normalized, alphaTexture: mask,
        alphaMaskKind: alphaMaskKind)
      let source = try VideoInputMetalTextures(
        pixelBuffer: normalized.pixelBuffer, device: device
      ).makeSource(
        from: input)
      return try compositor.renderCommands([
        .cameraInput(
          CameraInputComponent(
            source: source, destinationRect: SIMD4(0, 0, 4, 4), sourceRect: sourceRect))
      ])
    }
    /// A 4x4 one-channel mask of `value` in every texel.
    func mask(_ pixelFormat: MTLPixelFormat, value: UInt8) throws -> MTLTexture {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: pixelFormat, width: 4, height: 4, mipmapped: false)
      descriptor.storageMode = .shared
      descriptor.usage = .shaderRead
      let mask = try require(device.makeTexture(descriptor: descriptor))
      let values = [UInt8](repeating: value, count: 16)
      values.withUnsafeBytes {
        mask.replace(
          region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: $0.baseAddress!,
          bytesPerRow: 4)
      }
      return mask
    }
    func values(_ buffer: CVPixelBuffer, x: Int = 0, y row: Int = 0) throws -> [Int] {
      CVPixelBufferLockBaseAddress(buffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
      let y = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(
        to: UInt8.self)
      let uv = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(
        to: UInt8.self)
      return [
        Int(y[row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x]),
        Int(uv[(row / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + (x / 2) * 2]),
        Int(uv[(row / 2) * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + (x / 2) * 2 + 1]),
      ]
    }
  }
}
