// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import LDTXInternalProtocols
import LDTXProgramRuntime
import LDTXVideoRendering
import Metal
import Testing

@Suite(.tags(.hard))
struct ProgramPairPreviewRendererIntegrationTestSuite {
  @Test("LUB-1058: Direct region rendering preserves neighbors and uses both chroma planes")
  func directRegionRenderingPreservesNeighborsAndUsesBothChromaPlanes() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let pipeline = try PreviewRegionPipeline.make(device: device)
    let queue = try require(device.makeCommandQueue())
    let command = try require(queue.makeCommandBuffer())
    func texture(_ format: MTLPixelFormat, width: Int, height: Int) throws -> MTLTexture {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: format,
        width: width, height: height, mipmapped: false)
      descriptor.storageMode = .shared
      descriptor.usage = [.shaderRead, .shaderWrite]
      return try require(device.makeTexture(descriptor: descriptor))
    }
    let y = try texture(.r8Uint, width: 2, height: 2)
    let uv = try texture(.rg8Uint, width: 1, height: 1)
    let blueUV = try texture(.rg8Uint, width: 1, height: 1)
    let blue: [UInt8] = [224, 64]
    blue.withUnsafeBytes {
      blueUV.replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 2)
    }
    let output = try texture(.bgra8Unorm, width: 12, height: 4)
    let luma: [UInt8] = [128, 128, 128, 128]
    luma.withUnsafeBytes {
      y.replace(
        region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 2)
    }
    let chroma: [UInt8] = [64, 224]
    chroma.withUnsafeBytes {
      uv.replace(
        region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 2)
    }
    let sentinel = [UInt8](repeating: 17, count: 192)
    sentinel.withUnsafeBytes {
      output.replace(
        region: MTLRegionMake2D(0, 0, 12, 4), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 48)
    }
    let encoder = try require(command.makeComputeCommandEncoder())
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(y, index: 0)
    encoder.setTexture(uv, index: 1)
    encoder.setTexture(output, index: 2)
    PreviewRegionPipeline.setChromaLocation(of: nil, on: encoder)
    for (origin, stateValue) in [
      (1, UInt32(1)), (3, UInt32(1)), (5, UInt32(2)), (7, UInt32(0)), (9, UInt32(3)),
    ] {
      encoder.setTexture(origin == 3 ? blueUV : uv, index: 1)
      var region = SIMD4<UInt32>(UInt32(origin), 1, 2, 2)
      var state = stateValue
      var videoRange = UInt32(0)
      encoder.setBytes(&region, length: 16, index: 0)
      encoder.setBytes(&state, length: 4, index: 1)
      encoder.setBytes(&videoRange, length: 4, index: 2)
      encoder.dispatchThreads(
        MTLSize(width: 2, height: 2, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 2, height: 2, depth: 1))
    }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    expectEqual(command.status, .completed)
    var pixels = [UInt8](repeating: 0, count: 192)
    pixels.withUnsafeMutableBytes {
      output.getBytes(
        $0.baseAddress!, bytesPerRow: 48,
        from: MTLRegionMake2D(0, 0, 12, 4), mipmapLevel: 0)
    }
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
      Array(pixels[(y * 12 + x) * 4..<(y * 12 + x + 1) * 4])
    }
    expectEqual(pixel(0, 0), [17, 17, 17, 17])
    expectTrue(pixel(3, 1)[0] > 240)
    expectTrue(pixel(3, 1)[2] < 40)
    expectTrue(pixel(1, 1)[2] > 240)  // Colored red, rather than luma-only gray.
    expectTrue(pixel(1, 1)[0] < 30)
    expectEqual(pixel(5, 1), [64, 64, 64, 255])
    expectEqual(pixel(7, 1), [0, 0, 0, 255])
    expectEqual(pixel(9, 1), [128, 128, 128, 255])
    expectEqual(pixel(11, 3), [17, 17, 17, 17])

    let pairOutput = try texture(.bgra8Unorm, width: 64, height: 32)
    let transparent = [UInt8](repeating: 0, count: 64 * 32 * 4)
    transparent.withUnsafeBytes {
      pairOutput.replace(
        region: MTLRegionMake2D(0, 0, 64, 32), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 64 * 4)
    }
    let pairRegions = ProgramPairPreviewRegions(
      drawable: CGSize(width: 64, height: 32),
      landscapeSize: CGSize(width: 16, height: 9),
      portraitSize: CGSize(width: 9, height: 16)
    )
    let pairCommand = try require(queue.makeCommandBuffer())
    let pairEncoder = try require(pairCommand.makeComputeCommandEncoder())
    pairEncoder.setComputePipelineState(pipeline)
    pairEncoder.setTexture(y, index: 0)
    pairEncoder.setTexture(uv, index: 1)
    pairEncoder.setTexture(pairOutput, index: 2)
    PreviewRegionPipeline.setChromaLocation(of: nil, on: pairEncoder)
    for rect in [pairRegions.landscape, pairRegions.portrait] {
      var region = SIMD4<UInt32>(
        UInt32(rect.minX), UInt32(rect.minY), UInt32(rect.width), UInt32(rect.height))
      var state = UInt32(1)
      var videoRange = UInt32(0)
      pairEncoder.setBytes(&region, length: 16, index: 0)
      pairEncoder.setBytes(&state, length: 4, index: 1)
      pairEncoder.setBytes(&videoRange, length: 4, index: 2)
      pairEncoder.dispatchThreads(
        MTLSize(width: Int(rect.width), height: Int(rect.height), depth: 1),
        threadsPerThreadgroup: MTLSize(width: 8, height: 4, depth: 1))
    }
    pairEncoder.endEncoding()
    pairCommand.commit()
    pairCommand.waitUntilCompleted()
    expectEqual(pairCommand.status, .completed)
    var pairPixels = [UInt8](repeating: 0, count: 64 * 32 * 4)
    pairPixels.withUnsafeMutableBytes {
      pairOutput.getBytes(
        $0.baseAddress!, bytesPerRow: 64 * 4,
        from: MTLRegionMake2D(0, 0, 64, 32), mipmapLevel: 0)
    }
    let gapPixelOffset = (16 * 64 + Int(pairRegions.gap.midX)) * 4
    expectEqual(pairPixels[gapPixelOffset + 3], 0)
  }

  @Test(
    "LUB-1058: Each preview region follows its frame's chroma location",
    arguments: [2, 4, 12], [false, true])
  func previewChromaLocation(side: Int, videoRange: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let pipeline = try PreviewRegionPipeline.make(device: device)
    let queue = try require(device.makeCommandQueue())
    let command = try require(queue.makeCommandBuffer())
    let format =
      videoRange
      ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    try require(CVPixelBufferCreate(nil, 4, 4, format, attributes, &buffer) == kCVReturnSuccess)
    let frame = try require(buffer)
    defer { withExtendedLifetime(frame) {} }
    // Populate the IOSurface before creating Metal views. On virtual GPUs the
    // preview can read zeros after CPU writes through the texture views.
    try require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
    do {
      defer { CVPixelBufferUnlockBaseAddress(frame, []) }
      let luma = try require(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
      for y in 0..<4 {
        memset(luma + y * CVPixelBufferGetBytesPerRowOfPlane(frame, 0), videoRange ? 126 : 128, 4)
      }
      // Cb increases across the columns and Cr down the rows by 32 per luma pixel.
      let chroma = try require(CVPixelBufferGetBaseAddressOfPlane(frame, 1))
        .assumingMemoryBound(to: UInt8.self)
      for y in 0..<2 {
        let row = chroma + y * CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        for x in 0..<2 {
          row[x * 2] = UInt8(96 + x * 64)
          row[x * 2 + 1] = UInt8(96 + y * 64)
        }
      }
    }
    let planes = try NV12PlaneTextures(pixelBuffer: frame, device: device)
    // Position of the first chroma sample in the 4 by 4 source.
    let locations: [(top: CFString?, bottom: CFString?, x: Float, y: Float)] = [
      (kCVImageBufferChromaLocation_Left, nil, 0.5, 1),
      (nil, nil, 1, 1),
      (kCVImageBufferChromaLocation_TopLeft, nil, 0.5, 0.5),
      (kCVImageBufferChromaLocation_Top, kCVImageBufferChromaLocation_Bottom, 1, 0.5),
      (kCVImageBufferChromaLocation_BottomLeft, nil, 0.5, 1.5),
      (nil, kCVImageBufferChromaLocation_Bottom, 1, 1.5),
      (kCVImageBufferChromaLocation_Center, nil, 1, 1),
    ]
    let width = side * locations.count
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: side, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderWrite
    let output = try require(device.makeTexture(descriptor: descriptor))
    let encoder = try require(command.makeComputeCommandEncoder())
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(planes.luma, index: 0)
    encoder.setTexture(planes.chroma, index: 1)
    encoder.setTexture(output, index: 2)
    var state = UInt32(1)
    var range = UInt32(videoRange ? 1 : 0)
    encoder.setBytes(&state, length: 4, index: 1)
    encoder.setBytes(&range, length: 4, index: 2)
    for (index, location) in locations.enumerated() {
      CVBufferRemoveAllAttachments(frame)
      if let top = location.top {
        CVBufferSetAttachment(frame, kCVImageBufferChromaLocationTopFieldKey, top, .shouldPropagate)
      }
      if let bottom = location.bottom {
        CVBufferSetAttachment(
          frame, kCVImageBufferChromaLocationBottomFieldKey, bottom, .shouldPropagate)
      }
      var region = SIMD4<UInt32>(UInt32(index * side), 0, UInt32(side), UInt32(side))
      encoder.setBytes(&region, length: 16, index: 0)
      PreviewRegionPipeline.setChromaLocation(of: frame, on: encoder)
      encoder.dispatchThreads(
        MTLSize(width: side, height: side, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 4, height: 4, depth: 1))
    }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    try require(command.status == .completed)
    var pixels = [UInt8](repeating: 0, count: width * side * 4)
    pixels.withUnsafeMutableBytes {
      output.getBytes(
        $0.baseAddress!, bytesPerRow: width * 4,
        from: MTLRegionMake2D(0, 0, width, side), mipmapLevel: 0)
    }
    func expected(_ coordinate: Int, first: Float, factor: Float) -> Float {
      let source = (Float(coordinate) + 0.5) * 4 / Float(side)
      let code = 96 + 32 * min(max(source - first, 0), 2)
      let delta = (code - 128) * (videoRange ? 255.0 / 224.0 : 1) + 0.5
      return 128 + factor * delta
    }
    for (index, location) in locations.enumerated() {
      for y in 0..<side {
        for x in 0..<side {
          let base = (y * width + index * side + x) * 4
          let blue = expected(x, first: location.x, factor: 1.8556)
          let red = expected(y, first: location.y, factor: 1.5748)
          try require(
            abs(Float(pixels[base]) - blue) <= 2 && abs(Float(pixels[base + 2]) - red) <= 2,
            "Region \(index) (\(x),\(y)) B/R \(pixels[base])/\(pixels[base + 2]) vs \(blue)/\(red)")
        }
      }
    }
  }

  @Test("LUB-1058: Region rendering expands video-range frames")
  func regionRenderingExpandsVideoRangeFrames() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let pipeline = try PreviewRegionPipeline.make(device: device)
    let queue = try require(device.makeCommandQueue())
    let command = try require(queue.makeCommandBuffer())
    func texture(_ format: MTLPixelFormat, width: Int, height: Int, bytes: [UInt8]) throws
      -> MTLTexture
    {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: format, width: width, height: height, mipmapped: false)
      descriptor.storageMode = .shared
      descriptor.usage = [.shaderRead, .shaderWrite]
      let texture = try require(device.makeTexture(descriptor: descriptor))
      bytes.withUnsafeBytes {
        texture.replace(
          region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
          withBytes: $0.baseAddress!, bytesPerRow: bytes.count / height)
      }
      return texture
    }
    // Video-range black (16) and white (235) columns with neutral chroma.
    let y = try texture(.r8Uint, width: 2, height: 2, bytes: [16, 235, 16, 235])
    let uv = try texture(.rg8Uint, width: 1, height: 1, bytes: [128, 128])
    let output = try texture(
      .bgra8Unorm, width: 4, height: 2, bytes: [UInt8](repeating: 17, count: 32))
    let encoder = try require(command.makeComputeCommandEncoder())
    encoder.setComputePipelineState(pipeline)
    encoder.setTexture(y, index: 0)
    encoder.setTexture(uv, index: 1)
    encoder.setTexture(output, index: 2)
    PreviewRegionPipeline.setChromaLocation(of: nil, on: encoder)
    for (origin, stateValue) in [(0, UInt32(1)), (2, UInt32(3))] {
      var region = SIMD4<UInt32>(UInt32(origin), 0, 2, 2)
      var state = stateValue
      var videoRange = UInt32(1)
      encoder.setBytes(&region, length: 16, index: 0)
      encoder.setBytes(&state, length: 4, index: 1)
      encoder.setBytes(&videoRange, length: 4, index: 2)
      encoder.dispatchThreads(
        MTLSize(width: 2, height: 2, depth: 1),
        threadsPerThreadgroup: MTLSize(width: 2, height: 2, depth: 1))
    }
    encoder.endEncoding()
    command.commit()
    command.waitUntilCompleted()
    expectEqual(command.status, .completed)
    var pixels = [UInt8](repeating: 0, count: 32)
    pixels.withUnsafeMutableBytes {
      output.getBytes(
        $0.baseAddress!, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0)
    }
    for x in 0..<4 {
      let blue = Int(pixels[x * 4])
      let expected = x % 2 == 0 ? 0 : 255
      expectTrue(abs(blue - expected) <= 2, "x=\(x) \(pixels[x * 4..<x * 4 + 4])")
    }
  }
}
