// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
@_spi(CaptureConversion) import LDTXProgramRuntime
import Metal
import Testing

@Suite(.tags(.hard)) struct CapturedInputNormalizerScalingIntegrationTestSuite {
  @Test(
    "LUB-1053: Negotiated1080p is scaled to requested720p in its own range",
    arguments: [
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ])
  func negotiated1080pIsScaledToRequested720pInItsOwnRange(format: OSType) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let normalizer = CapturedInputNormalizer(device: device)
    let input = try buffer(width: 1920, height: 1080, format: format)
    let black: UInt8 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 16 : 0
    fill(input, luma: black)
    let output = try normalizer.normalize(pixelBuffer: input, width: 1280, height: 720)
    expectEqual(CVPixelBufferGetWidth(output), 1280)
    expectEqual(CVPixelBufferGetHeight(output), 720)
    expectEqual(CVPixelBufferGetPixelFormatType(output), format)
    expectTrue(abs(Int(firstLuma(output)) - Int(black)) <= 1)
    expectTrue(output !== input)
    expectTrue(
      CFEqual(
        CVBufferCopyAttachment(output, kCVImageBufferTransferFunctionKey, nil),
        kCVImageBufferTransferFunction_ITU_R_709_2))
  }

  @Test("LUB-1053: Normalized frames survive later captures")
  func normalizedFramesSurviveLaterCaptures() throws {
    let normalizer = CapturedInputNormalizer(device: try require(MTLCreateSystemDefaultDevice()))
    let input = try buffer(
      width: 16, height: 8, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    fill(input, luma: 81, cb: 90, cr: 240)
    let first = try normalizer.normalize(pixelBuffer: input, width: 8, height: 12)
    let retainedPixels = lumaBytes(first)
    for (x, y) in [(0, 0), (7, 0), (0, 11), (7, 11), (4, 6)] {
      let value = Int(firstLuma(first, x: x, y: y))
      expectTrue(abs(value - 81) <= 1, "scaled luma at (\(x), \(y)) = \(value)")
    }
    // More frames than the old three-buffer ring must not overwrite a retained frame.
    fill(input, luma: 16)
    var next = first
    for _ in 0..<5 { next = try normalizer.normalize(pixelBuffer: input, width: 8, height: 12) }
    // Lifetime is an exact byte comparison, independent of the color expectation.
    expectEqual(lumaBytes(first), retainedPixels)
    expectTrue(abs(Int(firstLuma(next)) - 16) <= 1)
  }

  @Test("LUB-1053: Scaling uses the whole input instead of cropping to canvas")
  func scalingUsesTheWholeInputInsteadOfCroppingToCanvas() throws {
    let normalizer = CapturedInputNormalizer(device: try require(MTLCreateSystemDefaultDevice()))
    let input = try buffer(
      width: 16, height: 8, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    fill(input, luma: 16)
    CVPixelBufferLockBaseAddress(input, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(input, 0)!.assumingMemoryBound(to: UInt8.self)
    for row in 0..<8 {
      for column in 8..<16 { y[row * CVPixelBufferGetBytesPerRowOfPlane(input, 0) + column] = 235 }
    }
    CVPixelBufferUnlockBaseAddress(input, [])
    let output = try normalizer.normalize(pixelBuffer: input, width: 8, height: 12)
    expectTrue(firstLuma(output, x: 1, y: 10) <= 17)
    expectTrue(firstLuma(output, x: 6, y: 10) >= 234)
  }

  @Test("LUB-1053: Rejected input is reported and next valid frame recovers")
  func rejectedInputIsReportedAndNextValidFrameRecovers() throws {
    let normalizer = CapturedInputNormalizer(device: try require(MTLCreateSystemDefaultDevice()))
    let bgra = try buffer(width: 16, height: 16, format: kCVPixelFormatType_32BGRA)
    #expect(throws: (any Error).self) {
      try normalizer.normalize(pixelBuffer: bgra, width: 8, height: 8)
    }
    let input = try buffer(
      width: 16, height: 16, format: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    fill(input, luma: 0)
    CVBufferSetAttachment(
      input, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, .shouldPropagate)
    #expect(throws: (any Error).self) {
      try normalizer.normalize(pixelBuffer: input, width: 8, height: 8)
    }
    CVBufferRemoveAttachment(input, kCVImageBufferYCbCrMatrixKey)
    _ = try normalizer.normalize(pixelBuffer: input, width: 8, height: 8)
  }

  private func buffer(width: Int, height: Int, format: OSType, iosurface: Bool = true) throws
    -> CVPixelBuffer
  {
    var result: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      nil, width, height, format,
      (iosurface
        ? [
          kCVPixelBufferIOSurfacePropertiesKey as String: [:],
          kCVPixelBufferMetalCompatibilityKey as String: true,
        ] as CFDictionary : nil), &result)
    expectEqual(status, kCVReturnSuccess)
    return try require(result)
  }
  private func lumaBytes(_ buffer: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    return (0..<CVPixelBufferGetHeightOfPlane(buffer, 0)).flatMap { row in
      Array(
        UnsafeBufferPointer(
          start: base.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
          count: CVPixelBufferGetWidthOfPlane(buffer, 0)))
    }
  }

  private func firstLuma(_ buffer: CVPixelBuffer, x: Int = 0, y: Int = 0) -> UInt8 {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    return CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.advanced(
      by: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x
    ).load(as: UInt8.self)
  }
  private func fill(_ buffer: CVPixelBuffer, luma: UInt8, cb: UInt8 = 128, cr: UInt8 = 128) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    if CVPixelBufferGetPlaneCount(buffer) == 0 {
      memset(
        CVPixelBufferGetBaseAddress(buffer), 0,
        CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
      return
    }
    memset(
      CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(luma),
      CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
    let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt8.self)
    for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, 1) {
      for column in 0..<CVPixelBufferGetWidthOfPlane(buffer, 1) {
        let offset = row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + column * 2
        uv[offset] = cb
        uv[offset + 1] = cr
      }
    }
  }
}
