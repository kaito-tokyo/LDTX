// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXCorelibs
import LDTXInternalProtocols
@testable import LDTXProgramRuntime
import LDTXVideoComposition
@testable import LDTXVideoRendering
import Metal
import Testing

@Suite(.tags(.hard))
struct CanvasVideoCompositorIntegrationTestSuite {
  private static let width = 96
  private static let height = 64

  @Test(
    "LUB-1021: Camera chroma retains a sharp edge at 100% and 85%",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil),
    arguments: [false, true])
  func cameraChromaSamplesOutputBlockCenter(shrunk: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 80, height: 40, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try makeChromaEdge(width: 80, height: 40)
    let rect: SIMD4<UInt32> = shrunk ? [4, 2, 72, 36] : [0, 0, 80, 40]
    let direct = try edgeCommand(input, rect: rect, device: device)
    let fallback = try edgeCommand(input, rect: rect, device: device, withOpaqueMask: true)
    let output = try compositor.renderCommands([direct])
    let baseline = try compositor.renderCommands([fallback])

    expectEqual(try Planes(output).luma, try Planes(baseline).luma)
    let boundary = shrunk ? 19 : 20
    expectEqual(chroma(in: output, x: boundary - 1, y: 8), SIMD2<UInt8>(64, 192))
    expectEqual(chroma(in: output, x: boundary, y: 8), SIMD2<UInt8>(192, 64))
    expectTrue(chroma(in: baseline, x: boundary - 1, y: 8).x > 64)
    expectTrue(chroma(in: baseline, x: boundary, y: 8).x < 192)
    if !shrunk {
      expectEqual(try Planes(output).chroma, try Planes(input).chroma)
    }
  }

  @Test(
    "LUB-1021: Partial camera blocks and layers above the camera keep per-pixel blending",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil),
    arguments: [Float(1), Float(0.5)])
  func overlaidBlocksKeepPerPixelBlending(opacity: Float) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 80, height: 40, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try makeChromaEdge(width: 80, height: 40)
    let rect: SIMD4<UInt32> = [0, 1, 80, 39]
    let camera = try edgeCommand(input, rect: rect, device: device)
    let fallback = try edgeCommand(input, rect: rect, device: device, withOpaqueMask: true)
    let overlay = MetalVideoComponentCommand.solidColor(
      SolidColorComponent(color: [0, 0, 1, 1], destinationRect: [39, 4, 50, 21], opacity: opacity))
    let background = MetalVideoComponentCommand.solidColor(
      SolidColorComponent(color: [0, 1, 0, 1], destinationRect: [0, 0, 80, 40], opacity: 0.5))
    let output = try compositor.renderCommands([background, camera, overlay])
    let baseline = try compositor.renderCommands([background, fallback, overlay])

    expectEqual(try Planes(output).luma, try Planes(baseline).luma)
    for y in 0..<20 {
      for x in 0..<40 where y == 0 || y == 19 || ((2...10).contains(y) && (19..<25).contains(x)) {
        #expect(chroma(in: output, x: x, y: y) == chroma(in: baseline, x: x, y: y))
      }
    }
    expectEqual(chroma(in: output, x: 19, y: 12), SIMD2<UInt8>(64, 192))
    expectTrue(chroma(in: output, x: 19, y: 12) != chroma(in: baseline, x: 19, y: 12))
  }

  @Test(
    "LUB-1021: Cropped portrait camera respects odd placement and explicit chroma location",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func croppedPortraitCameraRespectsChromaLocation() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 40, height: 80, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try makeChromaEdge(width: 80, height: 40)
    let rect: SIMD4<UInt32> = [1, 3, 37, 77]
    let crop: SIMD4<Float> = [0.25 + 0.5 / 36, 0, 0.5, 1]
    let camera = try edgeCommand(input, rect: rect, device: device, crop: crop)
    let fallback = try edgeCommand(
      input, rect: rect, device: device, crop: crop, withOpaqueMask: true)
    let baseline = try compositor.renderCommands([fallback])
    let untagged = try compositor.renderCommands([camera])
    expectEqual(chroma(in: untagged, x: 8, y: 20), SIMD2<UInt8>(64, 192))
    expectEqual(chroma(in: untagged, x: 10, y: 20), SIMD2<UInt8>(192, 64))
    expectTrue(chroma(in: untagged, x: 8, y: 20) != chroma(in: baseline, x: 8, y: 20))
    for x in 0..<20 {
      for y in [1, 38] {
        expectEqual(chroma(in: untagged, x: x, y: y), chroma(in: baseline, x: x, y: y))
      }
    }

    CVBufferSetAttachment(
      input, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center,
      .shouldPropagate)
    let centered = try compositor.renderCommands([camera])
    expectEqual(try Planes(centered).chroma, try Planes(untagged).chroma)

    CVBufferSetAttachment(
      input, kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferChromaLocation_Left,
      .shouldPropagate)
    let nonCentered = try compositor.renderCommands([camera])
    expectEqual(try Planes(nonCentered).chroma, try Planes(baseline).chroma)
    expectEqual(try Planes(nonCentered).luma, try Planes(untagged).luma)
  }

  private func makeChromaEdge(width: Int, height: Int) throws -> CVPixelBuffer {
    let buffer = try makeNV12InputPixelBuffer(width: width, height: height)
    fillLuma(of: buffer, with: 128)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let uv = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
      .assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for row in 0..<(height / 2) {
      for x in 0..<(width / 2) {
        let left = x < width / 4
        uv[row * stride + x * 2] = left ? 64 : 192
        uv[row * stride + x * 2 + 1] = left ? 192 : 64
      }
    }
    return buffer
  }

  private func edgeCommand(
    _ buffer: CVPixelBuffer, rect: SIMD4<UInt32>, device: MTLDevice,
    crop: SIMD4<Float> = [0, 0, 1, 1], withOpaqueMask: Bool = false
  ) throws -> MetalVideoComponentCommand {
    let planes = try NV12PlaneTextures(pixelBuffer: buffer, device: device, normalized: true)
    var mask: MTLTexture?
    if withOpaqueMask {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: 2, height: 2, mipmapped: false)
      let texture = try require(device.makeTexture(descriptor: descriptor))
      let opaque = [UInt8](repeating: 255, count: 4)
      texture.replace(
        region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: opaque, bytesPerRow: 2)
      mask = texture
    }
    return .cameraInput(
      CameraInputComponent(
        source: .nv12Textures(
          pixelBuffer: buffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
          alphaTexture: mask, alphaMaskKind: withOpaqueMask ? .foregroundShare : nil,
          contentKind: .captured),
        destinationRect: rect, sourceRect: crop))
  }

  @Test(
    "LUB-1021: Canvas compositor writes video range into video-range buffers",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorWritesVideoRange() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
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
      expectEqual(
        CVPixelBufferGetPixelFormatType(videoBuffer),
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
      let fullPlanes = try Planes(fullBuffer)
      let videoPlanes = try Planes(videoBuffer)
      let expectedLuma = fullPlanes.luma.map { 16 + Double($0) * 219 / 255 }
      let expectedChroma = fullPlanes.chroma.map { 128 + (Double($0) - 128) * 224 / 255 }
      let luma = Difference(expectedLuma, videoPlanes.luma.map(Double.init))
      let chroma = Difference(expectedChroma, videoPlanes.chroma.map(Double.init))
      expectTrue(luma.maximum <= 1, "\(name) luma \(luma)")
      expectTrue(chroma.maximum <= 1, "\(name) chroma \(chroma)")
      expectTrue(videoPlanes.luma.allSatisfy { (16...235).contains($0) }, "\(name)")
      expectTrue(videoPlanes.chroma.allSatisfy { (16...240).contains($0) }, "\(name)")
    }
  }

  @Test(
    "LUB-1021: Canvas compositor clears every frame",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func canvasCompositorClearsEveryFrame() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 8, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      device: device)

    _ = try compositor.renderCommands([
      .solidColor(
        SolidColorComponent(color: SIMD4<Float>(1, 1, 1, 1), destinationRect: [0, 0, 8, 8]))
    ])
    let planes = try Planes(compositor.renderCommands([]))

    expectTrue(planes.luma.allSatisfy { $0 == 16 })
    expectTrue(planes.chroma.allSatisfy { $0 == 128 })
  }

  @Test(
    "LUB-1021: A frame discarded by a GPU reset is drawn again",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil), arguments: [1, 2])
  func interruptedFrameIsDrawnAgain(interruptions: Int) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let fixture = try Fixture(device: device)
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: Self.width, height: Self.height, pixelBufferPoolMinimumBufferCount: 1),
      device: device)

    for (name, components) in fixture.compositions {
      let expected = try Planes(compositor.renderCommands(components))
      let output = try compositor.renderCommands([])
      var submissions = 0
      try compositor.renderCommands(components, into: output) { _ in
        submissions += 1
        return submissions <= interruptions
          ? CommandBufferFailure(underlyingError: MTLCommandBufferError(.internal)) : nil
      }
      let planes = try Planes(output)
      expectEqual(submissions, interruptions + 1, "\(name)")
      expectEqual(planes.luma, expected.luma, "\(name)")
      expectEqual(planes.chroma, expected.chroma, "\(name)")
    }
  }

  @Test(
    "LUB-1021: A command buffer that keeps failing or caused its error fails the render",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil),
    arguments: [
      (MTLCommandBufferError.Code.internal, 3), (.timeout, 1), (.pageFault, 1), (.outOfMemory, 1),
    ])
  func persistentOrOwnFailureFailsTheRender(
    code: MTLCommandBufferError.Code, expectedSubmissions: Int
  ) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 8, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let output = try compositor.renderCommands([])
    var submissions = 0

    do {
      try compositor.renderCommands([], into: output) { _ in
        submissions += 1
        return CommandBufferFailure(underlyingError: MTLCommandBufferError(code))
      }
      Issue.record("The render succeeded.")
    } catch VideoCompositorError.renderFailed {
    }

    expectEqual(submissions, expectedSubmissions)
    // The compositor stays usable: a later frame renders normally.
    _ = try compositor.renderCommands([])
  }

  @Test(
    "LUB-1021: Retained texture rejects destination outside output bounds",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func retainedTextureRejectsDestinationOutsideOutputBounds() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 2,
      height: 2,
      mipmapped: false
    )
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 4,
        height: 4,
        pixelBufferPoolMinimumBufferCount: 1
      ), device: device)

    #expect(throws: VideoCompositorError.self) {
      try compositor.renderCommands([
        .retainedTexture(
          RetainedTextureComponent(
            colorTexture: texture,
            destinationRect: SIMD4<UInt32>(3, 0, 5, 2)
          ))
      ])
    }
  }

  @Test(
    "LUB-1021: Retained texture accepts reversed source axes",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func retainedTextureAcceptsReversedSourceAxes() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 2,
      height: 2,
      mipmapped: false
    )
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 4,
        height: 4,
        pixelBufferPoolMinimumBufferCount: 1
      ), device: device)

    _ = try compositor.renderCommands([
      .retainedTexture(
        RetainedTextureComponent(
          colorTexture: texture,
          destinationRect: SIMD4<UInt32>(0, 0, 4, 4),
          sourceRect: SIMD4<Float>(1, 1, 0, 0)
        ))
    ])
  }

  @Test(
    "LUB-1021: Retained texture rejects explicitly non sampleable texture",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func retainedTextureRejectsExplicitlyNonSampleableTexture() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 2,
      height: 2,
      mipmapped: false
    )
    descriptor.usage = .renderTarget
    descriptor.storageMode = .private
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 4,
        height: 4,
        pixelBufferPoolMinimumBufferCount: 1
      ), device: device)

    #expect(throws: VideoCompositorError.self) {
      try compositor.renderCommands([
        .retainedTexture(
          RetainedTextureComponent(
            colorTexture: texture,
            destinationRect: SIMD4<UInt32>(0, 0, 2, 2)
          ))
      ])
    }
  }

  @Test(
    "LUB-1021: Retained clock texture composites into NV12 planes",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func retainedClockTextureCompositesIntoNV12Planes() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let clockRenderer = try MetalTextOverlayRenderer(device: device)
    let overlay = try clockRenderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "12:34:56",
        component: TextOverlayComponent(
          foregroundRed: 1,
          foregroundGreen: 0,
          foregroundBlue: 0,
          foregroundAlpha: 0.5
        ),
        pixelWidth: 96,
        pixelHeight: 56
      ))
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 128,
        height: 72,
        pixelBufferPoolMinimumBufferCount: 3
      ), device: device)

    let output = try compositor.renderCommands([
      .solidColor(
        SolidColorComponent(
          color: SIMD4<Float>(0, 0, 0, 1),
          destinationRect: SIMD4<UInt32>(0, 0, 128, 72)
        )),
      .retainedTexture(
        RetainedTextureComponent(
          colorTexture: overlay.colorTexture,
          alphaTexture: overlay.alphaTexture,
          destinationRect: SIMD4<UInt32>(16, 8, 112, 64)
        )),
    ])

    // Outside the glyphs the retained image must leave the canvas untouched.
    expectEqual(luma(in: output, x: 16, y: 8), 0)
    expectEqual(chroma(in: output, x: 8, y: 4), SIMD2<UInt8>(128, 128))
    expectEqual(lumaExtrema(in: output).maximum, 27)
    expectEqual(luma(in: output, x: 8, y: 4), 0)

    let transparentGlyphs = try clockRenderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "12:34:56",
        component: TextOverlayComponent(),
        pixelWidth: 128,
        pixelHeight: 72
      ))
    expectTrue(transparentGlyphs.alphaTexture != nil)
    let glyphOutput = try compositor.renderCommands([
      .retainedTexture(
        RetainedTextureComponent(
          colorTexture: transparentGlyphs.colorTexture,
          alphaTexture: transparentGlyphs.alphaTexture,
          destinationRect: SIMD4<UInt32>(0, 0, 128, 72)
        ))
    ])
    let extrema = lumaExtrema(in: glyphOutput)
    expectEqual(extrema.minimum, 0)
    expectTrue(extrema.maximum > 220)
  }

  @Test(
    "LUB-1021: Transparent clock chroma uses premultiplied glyph coverage",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func transparentClockChromaUsesPremultipliedGlyphCoverage() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let width = 128
    let height = 72
    let clockRenderer = try MetalTextOverlayRenderer(device: device)
    let overlay = try clockRenderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "12:34",
        component: TextOverlayComponent(
          foregroundRed: 1,
          foregroundGreen: 0,
          foregroundBlue: 0,
        ),
        pixelWidth: width,
        pixelHeight: height
      ))
    let alphaTexture = try require(overlay.alphaTexture)
    let alpha = try readR8Texture(alphaTexture, using: device)
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: width,
        height: height,
        pixelBufferPoolMinimumBufferCount: 1
      ), device: device)
    let output = try compositor.renderCommands([
      .retainedTexture(
        RetainedTextureComponent(
          colorTexture: overlay.colorTexture,
          alphaTexture: alphaTexture,
          destinationRect: SIMD4<UInt32>(0, 0, UInt32(width), UInt32(height))
        ))
    ])

    var edgeCell: (x: Int, y: Int, alphaSum: Int)?
    for chromaY in 0..<(height / 2) {
      for chromaX in 0..<(width / 2) {
        let samples = [
          alpha[(chromaY * 2) * width + chromaX * 2],
          alpha[(chromaY * 2) * width + chromaX * 2 + 1],
          alpha[(chromaY * 2 + 1) * width + chromaX * 2],
          alpha[(chromaY * 2 + 1) * width + chromaX * 2 + 1],
        ]
        guard samples.contains(0), samples.contains(where: { $0 > 0 }) else {
          continue
        }
        edgeCell = (chromaX, chromaY, samples.reduce(0) { $0 + Int($1) })
        break
      }
      if edgeCell != nil { break }
    }

    let selectedEdgeCell = try require(edgeCell)
    let weight = 4 * 255
    let inverseAlphaSum = weight - selectedEdgeCell.alphaSum
    let expectedCb =
      (99 * selectedEdgeCell.alphaSum + 128 * inverseAlphaSum + weight / 2) / weight
    let expectedCr =
      (255 * selectedEdgeCell.alphaSum + 128 * inverseAlphaSum + weight / 2) / weight
    let expected = SIMD2<UInt8>(UInt8(expectedCb), UInt8(expectedCr))
    expectEqual(chroma(in: output, x: selectedEdgeCell.x, y: selectedEdgeCell.y), expected)
  }

  @Test(
    "LUB-1021: Opaque retained texture blends every partial chroma cell at odd bounds",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func opaqueRetainedTextureBlendsEveryPartialChromaCellAtOddBounds() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: 2, height: 2, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let red = [UInt16](repeating: 0xf800, count: 4)
    red.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: 4)
    }
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 4,
        height: 4,
        pixelBufferPoolMinimumBufferCount: 1
      ), device: device)

    let output = try compositor.renderCommands([
      .retainedTexture(
        RetainedTextureComponent(
          colorTexture: texture,
          destinationRect: SIMD4<UInt32>(1, 1, 3, 3)
        ))
    ])

    // Each chroma cell covers one red luma sample and three untouched
    // black samples: ((99,255) + 3 * (128,128) + 2) / 4.
    for y in 0..<2 {
      for x in 0..<2 {
        expectEqual(chroma(in: output, x: x, y: y), SIMD2<UInt8>(121, 160))
      }
    }
  }

  @Test(
    "LUB-1021: Solid color produces NV12 pixel buffer",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func solidColorProducesNV12PixelBuffer() throws {
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 64,
        height: 48,
        pixelBufferPoolMinimumBufferCount: 3
      ))
    let output = try compositor.renderCommands([
      .solidColor(
        SolidColorComponent(
          color: SIMD4<Float>(1, 0, 0, 1),
          destinationRect: SIMD4<UInt32>(0, 0, 64, 48)
        ))
    ])

    expectEqual(
      CVPixelBufferGetPixelFormatType(output), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
    expectEqual(CVPixelBufferGetWidth(output), 64)
    expectEqual(CVPixelBufferGetHeight(output), 48)
    expectEqual(CVPixelBufferGetPlaneCount(output), 2)
  }

  @Test(
    "Concurrent renders into pooled output buffers keep their own pixels",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func concurrentRendersIntoPooledOutputBuffersKeepTheirOwnPixels() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 16, height: 8, pixelBufferPoolMinimumBufferCount: 2),
      device: device)
    let levels: [UInt8] = [16, 48, 80, 112, 144, 176, 208, 240]
    let outputs = OutputSlots(count: levels.count)
    // Each render runs on whichever worker thread Dispatch picks, as on the render queue.
    DispatchQueue.concurrentPerform(iterations: levels.count) { index in
      let gray = Float(levels[index]) / 255
      outputs.store(
        Result {
          try compositor.renderCommands([
            .solidColor(
              SolidColorComponent(
                color: SIMD4<Float>(gray, gray, gray, 1),
                destinationRect: SIMD4<UInt32>(0, 0, 16, 8)))
          ])
        }, at: index)
    }
    for (index, level) in levels.enumerated() {
      let output = try outputs.result(at: index).get()
      let luma = try readR8Texture(
        NV12PlaneTextures(pixelBuffer: output, device: device).luma, using: device)
      expectTrue(luma.allSatisfy { abs(Int($0) - Int(level)) <= 1 }, "level \(level)")
    }
  }

  @Test(
    "Rendering into the same output buffer again replaces its pixels",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func renderingIntoTheSameOutputBufferAgainReplacesItsPixels() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 16, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let output = try compositor.renderCommands([])
    for level in [UInt8(64), 192] {
      let gray = Float(level) / 255
      try compositor.renderCommands(
        [
          .solidColor(
            SolidColorComponent(
              color: SIMD4<Float>(gray, gray, gray, 1),
              destinationRect: SIMD4<UInt32>(0, 0, 16, 8)))
        ], into: output)
      let luma = try readR8Texture(
        NV12PlaneTextures(pixelBuffer: output, device: device).luma, using: device)
      expectTrue(luma.allSatisfy { abs(Int($0) - Int(level)) <= 1 }, "level \(level)")
    }
  }

  @Test(
    "LUB-1021: Fill programs produce single component NV12 pixel buffer",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func fillProgramsProduceSingleComponentNV12PixelBuffer() throws {
    let device = try require(MTLCreateSystemDefaultDevice())

    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 128,
        height: 72,
        pixelBufferPoolMinimumBufferCount: 3
      ), device: device)
    let fullFrame = SIMD4<UInt32>(0, 0, 128, 72)
    let commands: [MetalVideoComponentCommand] = [
      .solidColor(
        SolidColorComponent(color: SIMD4<Float>(0.95, 0.20, 0.18, 1), destinationRect: fullFrame)),
      .linearGradient(
        LinearGradientComponent(
          start: SIMD2<Float>(0, 0), end: SIMD2<Float>(1, 1),
          startColor: SIMD4<Float>(0.10, 0.72, 0.95, 1),
          endColor: SIMD4<Float>(0.08, 0.16, 0.50, 1), destinationRect: fullFrame)),
      .radialGradient(
        RadialGradientComponent(
          center: SIMD2<Float>(0.5, 0.5), outerRadius: 0.72,
          innerColor: SIMD4<Float>(0.96, 0.96, 0.98, 1),
          outerColor: SIMD4<Float>(0.42, 0.10, 0.80, 1), destinationRect: fullFrame)),
      .conicGradient(
        ConicGradientComponent(
          center: SIMD2<Float>(0.5, 0.5), startColor: SIMD4<Float>(0.95, 0.18, 0.60, 1),
          endColor: SIMD4<Float>(0.12, 0.75, 0.90, 1), destinationRect: fullFrame)),
      .cameraInput(
        CameraInputComponent(
          source: try makeNV12InputSource(width: 128, height: 72, device: device),
          destinationRect: fullFrame)),
      .testPattern(TestPatternComponent(timeSeconds: 1.25, destinationRect: fullFrame)),
    ]

    for command in commands {
      let output = try compositor.renderCommands([command])

      expectEqual(
        CVPixelBufferGetPixelFormatType(output), kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
      expectEqual(CVPixelBufferGetWidth(output), 128)
      expectEqual(CVPixelBufferGetHeight(output), 72)
      expectEqual(CVPixelBufferGetPlaneCount(output), 2)
    }
  }

  @Test(
    "LUB-1021: Pattern changes when time advances",
    .enabled(if: MTLCreateSystemDefaultDevice() != nil))
  func testPatternChangesWhenTimeAdvances() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: 128,
        height: 72,
        pixelBufferPoolMinimumBufferCount: 2
      ), device: device)

    let first = try compositor.renderCommands([
      .testPattern(TestPatternComponent(timeSeconds: 0, destinationRect: [0, 0, 128, 72]))
    ])
    let advanced = try compositor.renderCommands([
      .testPattern(TestPatternComponent(timeSeconds: 1, destinationRect: [0, 0, 128, 72]))
    ])

    expectTrue(luma(in: first, x: 0, y: 0) != luma(in: advanced, x: 0, y: 0))
  }

  private func makeNV12InputPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?
    let attributes: [String: Any] = [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
      kCVPixelBufferIOSurfacePropertiesKey as String: [:],
      kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
      attributes as CFDictionary,
      &pixelBuffer
    )
    try require(status == kCVReturnSuccess)
    return try require(pixelBuffer)
  }

  private func makeNV12InputSource(width: Int, height: Int, device: MTLDevice) throws
    -> MetalVideoSource
  {
    let pixelBuffer = try makeNV12InputPixelBuffer(width: width, height: height)
    fillLuma(of: pixelBuffer, with: 192)
    let textures = try NV12PlaneTextures(pixelBuffer: pixelBuffer, device: device, normalized: true)
    return .nv12Textures(
      pixelBuffer: pixelBuffer,
      lumaTexture: textures.luma,
      chromaTexture: textures.chroma,
      alphaTexture: nil,
      alphaMaskKind: nil,
      contentKind: .captured
    )
  }

  /// Reads a one-byte-per-pixel texture through a GPU blit into a plain staging texture, so
  /// IOSurface-backed textures are never read with `getBytes` on the CPU.
  private func readR8Texture(_ texture: MTLTexture, using device: MTLDevice) throws -> [UInt8] {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: texture.pixelFormat,
      width: texture.width,
      height: texture.height,
      mipmapped: false
    )
    descriptor.storageMode = .shared
    let stagingTexture = try require(device.makeTexture(descriptor: descriptor))
    let commandQueue = try require(device.makeCommandQueue())
    let commandBuffer = try require(commandQueue.makeCommandBuffer())
    let encoder = try require(commandBuffer.makeBlitCommandEncoder())
    encoder.copy(
      from: texture,
      sourceSlice: 0,
      sourceLevel: 0,
      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
      to: stagingTexture,
      destinationSlice: 0,
      destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
    )
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    expectEqual(commandBuffer.status, .completed)

    var bytes = [UInt8](repeating: 0, count: texture.width * texture.height)
    stagingTexture.getBytes(
      &bytes,
      bytesPerRow: texture.width,
      from: MTLRegionMake2D(0, 0, texture.width, texture.height),
      mipmapLevel: 0
    )
    return bytes
  }

  private func fillLuma(of pixelBuffer: CVPixelBuffer, with value: UInt8) {
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

    guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
      Issue.record("Missing luma plane")
      return
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    for row in 0..<height {
      baseAddress.advanced(by: row * bytesPerRow)
        .assumingMemoryBound(to: UInt8.self)
        .initialize(repeating: value, count: bytesPerRow)
    }
  }

  private func luma(in pixelBuffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
      Issue.record("Missing luma plane")
      return 0
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    return
      baseAddress
      .advanced(by: y * bytesPerRow + x)
      .assumingMemoryBound(to: UInt8.self)
      .pointee
  }

  private func chroma(in pixelBuffer: CVPixelBuffer, x: Int, y: Int) -> SIMD2<UInt8> {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
      Issue.record("Missing chroma plane")
      return .zero
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
    let pixel =
      baseAddress
      .advanced(by: y * bytesPerRow + x * 2)
      .assumingMemoryBound(to: UInt8.self)
    return SIMD2<UInt8>(pixel[0], pixel[1])
  }

  private func lumaExtrema(in pixelBuffer: CVPixelBuffer) -> (minimum: UInt8, maximum: UInt8) {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
      Issue.record("Missing luma plane")
      return (0, 0)
    }
    let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
    let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
    let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    var minimum = UInt8.max
    var maximum = UInt8.min
    for y in 0..<height {
      let row =
        baseAddress
        .advanced(by: y * bytesPerRow)
        .assumingMemoryBound(to: UInt8.self)
      for x in 0..<width {
        minimum = min(minimum, row[x])
        maximum = max(maximum, row[x])
      }
    }
    return (minimum, maximum)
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
      let planes = try NV12PlaneTextures(pixelBuffer: pixelBuffer, device: device, normalized: true)
      return .cameraInput(
        CameraInputComponent(
          source: .nv12Textures(
            pixelBuffer: pixelBuffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
            alphaTexture: mask, alphaMaskKind: mask == nil ? nil : .foregroundShare,
            contentKind: .captured),
          destinationRect: rect, sourceRect: sourceRect
        ))
    }

    let background: MetalVideoComponentCommand = .solidColor(
      SolidColorComponent(
        color: SIMD4<Float>(0.372, 0.698, 0.796, 1), destinationRect: [0, 0, 96, 64]
      ))
    compositions = [
      ("solid", [background]),
      (
        "translucent solid",
        [
          background,
          .solidColor(
            SolidColorComponent(
              color: SIMD4<Float>(0.9, 0.2, 0.1, 1), destinationRect: [8, 8, 72, 40], opacity: 0.5
            )),
        ]
      ),
      (
        "gradients",
        [
          background,
          .linearGradient(
            LinearGradientComponent(
              start: [0, 0], end: [1, 1], startColor: [1, 0, 0, 1], endColor: [0, 0, 1, 0.5],
              destinationRect: [0, 0, 48, 32]
            )),
          .radialGradient(
            RadialGradientComponent(
              center: [0.5, 0.5], innerRadius: 0.1, outerRadius: 0.5, innerColor: [1, 1, 0, 1],
              outerColor: [0, 1, 0, 0], destinationRect: [48, 0, 96, 32], opacity: 0.8
            )),
          .conicGradient(
            ConicGradientComponent(
              center: [0.5, 0.5], startAngleRadians: 0.3, startColor: [0, 1, 1, 1],
              endColor: [1, 0, 1, 1], destinationRect: [0, 32, 48, 64]
            )),
        ]
      ),
      (
        "test pattern",
        [.testPattern(TestPatternComponent(timeSeconds: 0.25, destinationRect: [0, 0, 96, 64]))]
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
          .retainedTexture(
            RetainedTextureComponent(
              colorTexture: overlayColor, alphaTexture: overlayAlpha,
              destinationRect: [8, 8, 88, 56]
            )),
          .retainedTexture(
            RetainedTextureComponent(
              colorTexture: overlayColor, destinationRect: [0, 48, 32, 64],
              sourceRect: [1, 1, 0, 0]
            )),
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
    let buffer = try require(pixelBuffer)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let luma = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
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
    let chroma = try require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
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
      pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    var values = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        let dx = Float(x - width / 2) / Float(width / 2)
        let dy = Float(y - height / 2) / Float(height / 2)
        values[y * width + x] = UInt8(max(0, min(1, (1 - dx * dx - dy * dy) * 2)) * 255)
      }
    }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: values,
      bytesPerRow: width)
    return texture
  }

  private static func makeOverlay(device: MTLDevice) throws -> (MTLTexture, MTLTexture) {
    let width = 40
    let height = 24
    let colorDescriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: width, height: height, mipmapped: false)
    colorDescriptor.usage = .shaderRead
    let color = try require(device.makeTexture(descriptor: colorDescriptor))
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
    let alpha = try require(device.makeTexture(descriptor: alphaDescriptor))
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
      let base = try require(CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane))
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

/// Collects results from `DispatchQueue.concurrentPerform` workers.
// @unchecked Sendable: `results` is read and written only while holding `lock`.
private final class OutputSlots: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [Result<CVPixelBuffer, any Error>?]

  init(count: Int) { results = Array(repeating: nil, count: count) }

  func store(_ result: Result<CVPixelBuffer, any Error>, at index: Int) {
    lock.withLock { results[index] = result }
  }

  func result(at index: Int) throws -> Result<CVPixelBuffer, any Error> {
    try require(lock.withLock { results[index] })
  }
}
