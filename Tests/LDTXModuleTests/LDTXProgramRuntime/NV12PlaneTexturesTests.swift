// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import LDTXInternalProtocols
import Metal
import Testing

@Suite("NV12 plane textures", .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct NV12PlaneTexturesUnitTestSuite {
  private func makeBuffer(_ format: OSType, width: Int = 8, height: Int = 4) throws
    -> CVPixelBuffer
  {
    var buffer: CVPixelBuffer?
    try #require(
      CVPixelBufferCreate(
        nil, width, height, format,
        [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer)
        == kCVReturnSuccess)
    return try #require(buffer)
  }

  @Test("Planes become luma and chroma views of the same IOSurface")
  func planesBecomeViews() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let buffer = try makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    CVPixelBufferLockBaseAddress(buffer, [])
    let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
    for row in 0..<4 {
      memset(luma + row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), 200, 8)
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])

    let textures = try NV12PlaneTextures(pixelBuffer: buffer, device: device)
    #expect(textures.luma.pixelFormat == .r8Uint)
    #expect(textures.luma.width == 8 && textures.luma.height == 4)
    #expect(textures.chroma.pixelFormat == .rg8Uint)
    #expect(textures.chroma.width == 4 && textures.chroma.height == 2)
    let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
    #expect(textures.luma.iosurface === surface)
    #expect(textures.chroma.iosurfacePlane == 1)

    var pixel: UInt8 = 0
    textures.luma.getBytes(
      &pixel, bytesPerRow: 1, from: MTLRegionMake2D(3, 2, 1, 1), mipmapLevel: 0)
    #expect(pixel == 200)
  }

  @Test("Formats other than 8-bit bi-planar 4:2:0 are rejected")
  func otherFormatsAreRejected() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let buffer = try makeBuffer(kCVPixelFormatType_32BGRA)
    #expect(
      throws: NV12PlaneTextures.Failure.unsupportedPixelFormat(kCVPixelFormatType_32BGRA)
    ) {
      try NV12PlaneTextures(pixelBuffer: buffer, device: device)
    }
  }
}
