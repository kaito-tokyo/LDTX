// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXInternalProtocols
import LDTXVideoComposition
@testable import LDTXVideoRendering
import Metal
import Testing

@Suite(.tags(.hard))
struct CanvasVideoCompositorIntegrationTestSuite {
  private static let width = 96
  private static let height = 64

  @Test(
    "LUB-1021: Canvas compositor matches the integer compositor",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorMatchesIntegerCompositor() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let fixture = try Fixture(device: device)
    let configuration = VideoCompositorConfiguration(
      width: Self.width, height: Self.height, pixelBufferPoolMinimumBufferCount: 1)
    let reference = try VideoCompositor(configuration: configuration, device: device)
    let canvas = try CanvasVideoCompositor(configuration: configuration, device: device)

    for (name, components) in fixture.compositions {
      let expected = try Planes(reference.renderCommands(components))
      let actual = try Planes(canvas.renderCommands(components))
      let luma = Difference(expected.luma, actual.luma)
      let chroma = Difference(expected.chroma, actual.chroma)
      // The canvas rounds once per frame where the integer compositor truncates per layer, and
      // it averages chroma from full-resolution samples instead of sampling at chroma sites.
      #expect(luma.maximum <= 3, "\(name) luma \(luma)")
      #expect(luma.mean <= 0.75, "\(name) luma \(luma)")
      // The test pattern's hard stripe edges fall inside 2x2 blocks, where the integer compositor
      // takes one chroma sample at the block center and the canvas averages the four pixels.
      guard name != "test pattern" else { continue }
      #expect(chroma.percentile99 <= 3, "\(name) chroma \(chroma)")
      #expect(chroma.mean <= 1, "\(name) chroma \(chroma)")
    }
  }

  @Test(
    "LUB-1021: Canvas compositor writes video range into video-range buffers",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorWritesVideoRange() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let fixture = try Fixture(device: device)
    let configuration = VideoCompositorConfiguration(
      width: Self.width, height: Self.height, pixelBufferPoolMinimumBufferCount: 1)
    let full = try CanvasVideoCompositor(configuration: configuration, device: device)
    let video = try CanvasVideoCompositor(
      configuration: configuration,
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      device: device)

    for (name, components) in fixture.compositions {
      let fullBuffer = try full.renderCommands(components)
      let videoBuffer = try video.renderCommands(components)
      #expect(
        CVPixelBufferGetPixelFormatType(videoBuffer)
          == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
      let fullPlanes = try Planes(fullBuffer)
      let videoPlanes = try Planes(videoBuffer)
      let expectedLuma = fullPlanes.luma.map { 16 + Double($0) * 219 / 255 }
      let expectedChroma = fullPlanes.chroma.map { 128 + (Double($0) - 128) * 224 / 255 }
      let luma = Difference(expectedLuma, videoPlanes.luma.map(Double.init))
      let chroma = Difference(expectedChroma, videoPlanes.chroma.map(Double.init))
      #expect(luma.maximum <= 1, "\(name) luma \(luma)")
      #expect(chroma.maximum <= 1, "\(name) chroma \(chroma)")
      #expect(videoPlanes.luma.allSatisfy { (16...235).contains($0) }, "\(name)")
      #expect(videoPlanes.chroma.allSatisfy { (16...240).contains($0) }, "\(name)")
    }
  }

  @Test(
    "LUB-1021: Canvas compositor clears every frame",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorClearsEveryFrame() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 8, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      device: device)

    _ = try compositor.render([
      SolidColorComponent(color: SIMD4<Float>(1, 1, 1, 1), destinationRect: [0, 0, 8, 8])
    ])
    let planes = try Planes(compositor.render([]))

    #expect(planes.luma.allSatisfy { $0 == 16 })
    #expect(planes.chroma.allSatisfy { $0 == 128 })
  }

  @Test(
    "LUB-1021: Canvas compositor rejects retained textures outside the output",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorRejectsRetainedTextureOutsideOutput() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: 2, height: 2, mipmapped: false)
    descriptor.usage = .shaderRead
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 4, height: 4, pixelBufferPoolMinimumBufferCount: 1),
      device: device)

    #expect(throws: VideoCompositorError.self) {
      try compositor.render([
        RetainedTextureComponent(colorTexture: texture, destinationRect: [3, 0, 5, 2])
      ])
    }
  }
}

// MARK: - Fixture

private struct Fixture {
  let compositions: [(String, [MetalVideoComponentCommand])]
  // Inputs stay alive for every render.
  private let retained: [AnyObject]

  init(device: MTLDevice) throws {
    let videoCamera = try Self.makeCamera(videoRange: true, device: device)
    let fullCamera = try Self.makeCamera(videoRange: false, device: device)
    let mask = try Self.makeMask(device: device)
    let (overlayColor, overlayAlpha) = try Self.makeOverlay(device: device)
    retained = [videoCamera, fullCamera, mask, overlayColor, overlayAlpha]

    func camera(
      _ pixelBuffer: CVPixelBuffer, mask: MTLTexture? = nil, rect: SIMD4<UInt32>,
      sourceRect: SIMD4<Float> = [0, 0, 1, 1]
    ) throws -> MetalVideoComponentCommand {
      let planes = try NV12PlaneTextures(pixelBuffer: pixelBuffer, device: device)
      return CameraInputComponent(
        source: .nv12Textures(
          pixelBuffer: pixelBuffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
          alphaTexture: mask, alphaMaskKind: mask == nil ? nil : .rawFloat16,
          contentKind: .captured),
        destinationRect: rect, sourceRect: sourceRect
      ).makeCommand()
    }

    let background = SolidColorComponent(
      color: SIMD4<Float>(0.372, 0.698, 0.796, 1), destinationRect: [0, 0, 96, 64]
    ).makeCommand()
    compositions = [
      ("solid", [background]),
      (
        "translucent solid",
        [
          background,
          SolidColorComponent(
            color: SIMD4<Float>(0.9, 0.2, 0.1, 1), destinationRect: [8, 8, 72, 40], opacity: 0.5
          ).makeCommand(),
        ]
      ),
      (
        "gradients",
        [
          background,
          LinearGradientComponent(
            start: [0, 0], end: [1, 1], startColor: [1, 0, 0, 1], endColor: [0, 0, 1, 0.5],
            destinationRect: [0, 0, 48, 32]
          ).makeCommand(),
          RadialGradientComponent(
            center: [0.5, 0.5], innerRadius: 0.1, outerRadius: 0.5, innerColor: [1, 1, 0, 1],
            outerColor: [0, 1, 0, 0], destinationRect: [48, 0, 96, 32], opacity: 0.8
          ).makeCommand(),
          ConicGradientComponent(
            center: [0.5, 0.5], startAngleRadians: 0.3, startColor: [0, 1, 1, 1],
            endColor: [1, 0, 1, 1], destinationRect: [0, 32, 48, 64]
          ).makeCommand(),
        ]
      ),
      (
        "test pattern",
        [TestPatternComponent(timeSeconds: 0.25, destinationRect: [0, 0, 96, 64]).makeCommand()]
      ),
      ("video-range camera", [try camera(videoCamera, rect: [0, 0, 96, 64])]),
      (
        "full-range cropped camera",
        [
          background,
          try camera(
            fullCamera, rect: [16, 8, 80, 56], sourceRect: [0.25, 0.1, 0.5, 0.75]),
        ]
      ),
      (
        "masked camera",
        [background, try camera(videoCamera, mask: mask, rect: [32, 16, 96, 64])]
      ),
      (
        "retained texture",
        [
          background,
          RetainedTextureComponent(
            colorTexture: overlayColor, alphaTexture: overlayAlpha,
            destinationRect: [8, 8, 88, 56]
          ).makeCommand(),
          RetainedTextureComponent(
            colorTexture: overlayColor, destinationRect: [0, 48, 32, 64],
            sourceRect: [1, 1, 0, 0]
          ).makeCommand(),
        ]
      ),
    ]
  }

  private static func makeCamera(videoRange: Bool, device: MTLDevice) throws -> CVPixelBuffer {
    let width = 64
    let height = 48
    let format =
      videoRange
      ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    var pixelBuffer: CVPixelBuffer?
    CVPixelBufferCreate(
      kCFAllocatorDefault, width, height, format,
      [
        kCVPixelBufferIOSurfacePropertiesKey: [:],
        kCVPixelBufferMetalCompatibilityKey: true,
      ] as CFDictionary, &pixelBuffer)
    let buffer = try #require(pixelBuffer)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
      .assumingMemoryBound(to: UInt8.self)
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let (low, high) = videoRange ? (16, 235) : (0, 255)
    for y in 0..<height {
      for x in 0..<width {
        // A continuous triangle wave, so small sampling-position differences stay small.
        let phase = (x * 3 + y * 5) % 128
        luma[y * lumaStride + x] = UInt8(low + (high - low) * min(phase, 127 - phase) / 63)
      }
    }
    let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
      .assumingMemoryBound(to: UInt8.self)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for y in 0..<(height / 2) {
      for x in 0..<(width / 2) {
        chroma[y * chromaStride + 2 * x] = UInt8(64 + (x * 4) % 128)
        chroma[y * chromaStride + 2 * x + 1] = UInt8(192 - (y * 5) % 128)
      }
    }
    return buffer
  }

  private static func makeMask(device: MTLDevice) throws -> MTLTexture {
    let width = 32
    let height = 18
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r16Float, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    let texture = try #require(device.makeTexture(descriptor: descriptor))
    var values = [Float16](repeating: 0, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        let dx = Float(x - width / 2) / Float(width / 2)
        let dy = Float(y - height / 2) / Float(height / 2)
        values[y * width + x] = Float16(max(0, min(1, (1 - dx * dx - dy * dy) * 2)))
      }
    }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values,
      bytesPerRow: width * 2)
    return texture
  }

  private static func makeOverlay(device: MTLDevice) throws -> (MTLTexture, MTLTexture) {
    let width = 40
    let height = 24
    let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: width, height: height, mipmapped: false)
    colorDescriptor.usage = .shaderRead
    let color = try #require(device.makeTexture(descriptor: colorDescriptor))
    var colors = [UInt16](repeating: 0, count: width * height)
    var alphas = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        let red = UInt16((x * 31) / (width - 1))
        let green = UInt16((y * 63) / (height - 1))
        colors[y * width + x] = red << 11 | green << 5 | 12
        alphas[y * width + x] = (x / 4 + y / 4) % 2 == 0 ? 255 : UInt8((x * 255) / (width - 1))
      }
    }
    color.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: colors,
      bytesPerRow: width * 2)
    let alphaDescriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
    alphaDescriptor.usage = .shaderRead
    let alpha = try #require(device.makeTexture(descriptor: alphaDescriptor))
    alpha.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: alphas,
      bytesPerRow: width)
    return (color, alpha)
  }
}

// MARK: - Comparison

private struct Planes {
  let luma: [UInt8]
  let chroma: [UInt8]

  init(_ pixelBuffer: CVPixelBuffer) throws {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    func read(_ plane: Int, bytesPerPixel: Int) throws -> [UInt8] {
      let base = try #require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane))
        .assumingMemoryBound(to: UInt8.self)
      let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane)
      let rowBytes = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane) * bytesPerPixel
      return (0..<CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)).flatMap { row in
        Array(UnsafeBufferPointer(start: base + row * stride, count: rowBytes))
      }
    }
    luma = try read(0, bytesPerPixel: 1)
    chroma = try read(1, bytesPerPixel: 2)
  }
}

private struct Difference: CustomStringConvertible {
  let maximum: Double
  let mean: Double
  let percentile99: Double

  init(_ expected: [UInt8], _ actual: [UInt8]) {
    self.init(expected.map(Double.init), actual.map(Double.init))
  }

  init(_ expected: [Double], _ actual: [Double]) {
    let differences = zip(expected, actual).map { abs($0 - $1) }.sorted()
    maximum = differences.last ?? 0
    mean = differences.reduce(0, +) / Double(max(differences.count, 1))
    percentile99 = differences.isEmpty ? 0 : differences[differences.count * 99 / 100]
  }

  var description: String {
    String(format: "max %.1f mean %.2f p99 %.1f", maximum, mean, percentile99)
  }
}
