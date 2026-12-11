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
    try require(
      CVPixelBufferCreate(
        nil, width, height, format,
        [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &buffer)
        == kCVReturnSuccess)
    return try require(buffer)
  }

  @Test("Planes become luma and chroma views of the same IOSurface")
  func planesBecomeViews() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let buffer = try makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    CVPixelBufferLockBaseAddress(buffer, [])
    let luma = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
    for row in 0..<4 {
      memset(luma + row * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), 200, 8)
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])

    let textures = try NV12PlaneTextures(pixelBuffer: buffer, device: device)
    expectEqual(textures.luma.pixelFormat, .r8Uint)
    expectTrue(textures.luma.width == 8 && textures.luma.height == 4)
    expectEqual(textures.chroma.pixelFormat, .rg8Uint)
    expectTrue(textures.chroma.width == 4 && textures.chroma.height == 2)
    let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
    expectTrue(textures.luma.iosurface === surface)
    expectEqual(textures.chroma.iosurfacePlane, 1)

    // Read through the GPU, as the renderer does. Reading an IOSurface texture with getBytes
    // on the CPU does not see CPU writes on paravirtualized GPUs such as CI runners.
    let readbackDescriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r8Uint, width: 1, height: 1, mipmapped: false)
    readbackDescriptor.storageMode = .shared
    let readback = try require(device.makeTexture(descriptor: readbackDescriptor))
    let queue = try require(device.makeCommandQueue())
    let commandBuffer = try require(queue.makeCommandBuffer())
    let blit = try require(commandBuffer.makeBlitCommandEncoder())
    blit.copy(
      from: textures.luma, sourceSlice: 0, sourceLevel: 0,
      sourceOrigin: MTLOrigin(x: 3, y: 2, z: 0), sourceSize: MTLSize(width: 1, height: 1, depth: 1),
      to: readback, destinationSlice: 0, destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
    blit.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    expectEqual(commandBuffer.status, .completed)

    var pixel: UInt8 = 0
    readback.getBytes(&pixel, bytesPerRow: 1, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    expectEqual(pixel, 200)
  }

  @Test("Formats other than 8-bit bi-planar 4:2:0 are rejected")
  func otherFormatsAreRejected() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let buffer = try makeBuffer(kCVPixelFormatType_32BGRA)
    #expect(
      throws: NV12PlaneTextures.Failure.unsupportedPixelFormat(kCVPixelFormatType_32BGRA)
    ) {
      try NV12PlaneTextures(pixelBuffer: buffer, device: device)
    }
  }

  @Test("Render target usage applies to both planes")
  func renderTargetUsageAppliesToBothPlanes() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let buffer = try makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    let textures = try NV12PlaneTextures(
      pixelBuffer: buffer, device: device, usage: [.shaderRead, .shaderWrite])
    expectEqual(textures.luma.usage, [.shaderRead, .shaderWrite])
    expectEqual(textures.chroma.usage, [.shaderRead, .shaderWrite])
    try expectEqual(NV12PlaneTextures(pixelBuffer: buffer, device: device).luma.usage, .shaderRead)
  }

  @Test("Plane helper views 10-bit planes and needs an IOSurface")
  func planeHelperViewsTenBitPlanesAndNeedsIOSurface() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let tenBit = try makeBuffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
    let chroma = try require(
      IOSurfacePlaneTexture.make(
        pixelBuffer: tenBit, plane: 1, pixelFormat: .rg16Uint, device: device))
    expectTrue(chroma.width == 4 && chroma.height == 2)
    expectEqual(chroma.iosurfacePlane, 1)

    var cpuOnly: CVPixelBuffer?
    try require(
      CVPixelBufferCreate(
        nil, 8, 4, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &cpuOnly)
        == kCVReturnSuccess)
    let buffer = try require(cpuOnly)
    expectTrue(
      IOSurfacePlaneTexture.make(
        pixelBuffer: buffer, plane: 0, pixelFormat: .r8Uint, device: device)
        == nil)
    #expect(throws: NV12PlaneTextures.Failure.missingIOSurface) {
      try NV12PlaneTextures(pixelBuffer: buffer, device: device)
    }
  }
}
