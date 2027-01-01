// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXCorelibs
import LDTXInternalProtocols
import LDTXProgramRendering
@testable import LDTXProgramRuntime
import LDTXVideoComposition
@testable import LDTXVideoRendering
import Metal
import Testing

@Suite(.tags(.hard))
struct CanvasVideoCompositorIntegrationTestSuite {
  private static let width = 96
  private static let height = 64

  private func directCommand(
    _ buffer: CVPixelBuffer, device: MTLDevice,
    placement: InputDeviceComponent = .init()
  ) throws -> MetalVideoComponentCommand {
    let planes = try NV12PlaneTextures(pixelBuffer: buffer, device: device, normalized: true)
    let source = MetalVideoSource.nv12Textures(
      pixelBuffer: buffer, lumaTexture: planes.luma,
      chromaTexture: planes.chroma, alphaTexture: nil, alphaMaskKind: nil,
      contentKind: .screenCapture)
    return .directScreen(
      try require(
        DirectScreenComponent(
          source: source,
          placement: placement, canvasWidth: 64, canvasHeight: 48)))
  }

  @Test("LUB-1087: Direct bounds exclude camera chroma correction only within the clipped layer")
  func directAboveCamera() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let camera = try edgeCommand(
      makeChromaEdge(width: 64, height: 48), rect: [0, 0, 64, 48], device: device)
    let baseline = try Planes(compositor.renderCommands([camera]))
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let source = try Planes(input)
    let direct = try directCommand(
      input, device: device,
      placement: .init(sourceCropLeft: 9.375, destinationX: 40, destinationY: 24))
    guard case .directScreen(let layer) = direct else {
      Issue.record("Expected Direct")
      return
    }
    expectEqual(layer.sourceOrigin, [6, 0])
    expectEqual(layer.destinationRect, [40, 24, 64, 48])
    let result = try Planes(compositor.renderCommands([camera, direct]))
    var reference = baseline.chroma
    for row in 12..<24 {
      for column in 40..<64 {
        reference[row * 64 + column] = source.chroma[(row - 12) * 64 + column - 40 + 6]
      }
    }
    expectTrue(result.chroma == reference)
    for placement in [
      InputDeviceComponent(destinationX: -64), InputDeviceComponent(destinationY: 48),
      InputDeviceComponent(sourceCropTop: 50, sourceCropBottom: 50),
      InputDeviceComponent(destinationX: .infinity),
      InputDeviceComponent(destinationX: -3),
      InputDeviceComponent(destinationY: 1),
      InputDeviceComponent(destinationX: 2.25),
      InputDeviceComponent(sourceCropLeft: 10),
      InputDeviceComponent(sourceCropRight: 1.5625),
      InputDeviceComponent(sourceCropBottom: 6.25),
      InputDeviceComponent(destinationScaleX: 1, destinationScaleY: 0.5),
      InputDeviceComponent(destinationScaleX: -1, destinationScaleY: 1),
    ] {
      expectTrue(
        DirectScreenComponent(
          source: layer.source, placement: placement,
          canvasWidth: 64, canvasHeight: 48) == nil)
    }
  }

  @Test("LUB-1087: Direct preserves all 256 byte codes in Y, Cb and Cr without resampling")
  func directScreenByteIdentity() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    CVPixelBufferLockBaseAddress(input, [])
    for plane in 0...1 {
      let bytes = try require(CVPixelBufferGetBaseAddressOfPlane(input, plane))
        .assumingMemoryBound(to: UInt8.self)
      let stride = CVPixelBufferGetBytesPerRowOfPlane(input, plane)
      for row in 0..<(48 >> plane) {
        for column in 0..<64 {
          let index = (row * 64 + column) >> plane
          let value = UInt8(truncatingIfNeeded: index * 131)
          bytes[row * stride + column] = plane == 1 && column % 2 == 1 ? ~value : value
        }
      }
    }
    CVPixelBufferUnlockBaseAddress(input, [])
    let direct = try directCommand(input, device: device)
    let expected = try Planes(input)
    let transparent = MetalVideoComponentCommand.solidColor(
      .init(color: [0, 0, 0, 0], destinationRect: [0, 16, 64, 28]))
    let reference = try Fixture.makeCamera(videoRange: true, device: device)
    try compositor.renderCommands([direct], into: reference)
    for buffer in [
      reference, try compositor.renderCommands([direct]),
      try compositor.renderCommands([direct, transparent]),
    ] {
      let output = try Planes(buffer)
      expectTrue(output.luma == expected.luma)
      expectTrue(output.chroma == expected.chroma)
    }
  }

  @Test("LUB-1087: Direct copies and both overlay paths preserve the screen chroma location")
  func screenChromaLocation() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let keys = [
      kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey,
    ]
    for key in keys {
      CVBufferSetAttachment(input, key, kCVImageBufferChromaLocation_Left, .shouldPropagate)
    }
    let direct = try directCommand(input, device: device)
    let shifted = try directCommand(input, device: device, placement: .init(destinationX: 2))
    let small = MetalVideoComponentCommand.solidColor(
      .init(color: [1, 0, 0, 1], destinationRect: [8, 6, 18, 22]))
    let large = MetalVideoComponentCommand.solidColor(
      .init(color: [1, 0, 0, 1], destinationRect: [8, 6, 60, 44]))
    for layers in [[shifted], [direct, small], [direct, large]] {
      let output = try compositor.renderCommands(layers)
      for key in keys {
        var mode = CVAttachmentMode.shouldNotPropagate
        let location = try require(CVBufferCopyAttachment(output, key, &mode))
        expectTrue(CFEqual(location, kCVImageBufferChromaLocation_Left))
        expectEqual(mode, .shouldPropagate)
      }
      expectEqual(
        chroma(in: output, x: 1, y: 0),
        chroma(in: input, x: layers.count == 1 ? 0 : 1, y: 0))
      try compositor.renderCommands([], into: output)
      for key in keys { expectTrue(CVBufferCopyAttachment(output, key, nil) == nil) }
    }
    try compositor.renderCommands([direct, small], into: input)
    for key in keys {
      let location = try require(CVBufferCopyAttachment(input, key, nil))
      expectTrue(CFEqual(location, kCVImageBufferChromaLocation_Left))
    }
  }

  @Test(
    "LUB-1087: Zooming a screen crop excludes bright borders from luma and chroma",
    arguments: [false, true])
  func screenCropSampling(leftSited: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 8, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try makeNV12InputPixelBuffer(width: 8, height: 8)
    if leftSited {
      CVBufferSetAttachment(
        input, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left,
        .shouldPropagate)
    }
    do {
      CVPixelBufferLockBaseAddress(input, [])
      defer { CVPixelBufferUnlockBaseAddress(input, []) }
      for plane in 0...1 {
        let base = try require(CVPixelBufferGetBaseAddressOfPlane(input, plane))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(input, plane)
        for row in 0..<(8 >> plane) {
          let line = base.advanced(by: row * stride)
          memset(line, 224, 8)
          if ((2 >> plane)..<(6 >> plane)).contains(row) {
            memset(line.advanced(by: 2), plane == 0 ? 48 : 64, 4)
          }
        }
      }
    }
    let screen = try edgeCommand(
      input, rect: [0, 0, 8, 8], device: device,
      crop: [0.25, 0.25, 0.5, 0.5], contentKind: .screenCapture)
    let result = try Planes(compositor.renderCommands([screen]))
    expectTrue(result.luma.allSatisfy { $0 == 48 })
    expectTrue(result.chroma.allSatisfy { $0 == 64 })
  }

  @Test(
    "LUB-1087: Reversing a screen crop preserves every luma pixel and chroma pair",
    arguments: [true, false], [true, false])
  func mirroredScreenCrop(horizontal: Bool, vertical: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 32, height: 24, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try Fixture.makeCamera(videoRange: false, device: device)
    let original = try Planes(input)
    let screen = try edgeCommand(
      input, rect: [0, 0, 32, 24], device: device,
      crop: [
        horizontal ? 0.75 : 0.25, vertical ? 0.75 : 0.25,
        horizontal ? -0.5 : 0.5, vertical ? -0.5 : 0.5,
      ], contentKind: .screenCapture)
    let result = try Planes(compositor.renderCommands([screen]))
    for (bytes, source, actual) in [
      (1, original.luma, result.luma), (2, original.chroma, result.chroma),
    ] {
      var expected: [UInt8] = []
      for row in 0..<(24 / bytes) {
        let y = 12 / bytes + (vertical ? 24 / bytes - 1 - row : row)
        for col in stride(from: 0, to: 32, by: bytes) {
          let x = 16 + (horizontal ? 32 - bytes - col : col)
          let start = y * 64 + x
          expected.append(contentsOf: source[start..<(start + bytes)])
        }
      }
      expectTrue(actual == expected)
    }
  }

  @Test(
    "LUB-1087: Mirroring a crop through a texel center keeps its first luma or chroma sample",
    arguments: [
      (550, Float(0.05), Float(0), 1045, 0, 27, true),
      (540, 0.05, 0, 1026, 1, 13, true),
      (1080, 0.5375, 0.0411, 910, 0, 580, true),
      (550, 0.0501, 0, 1044, 0, 27, false),
    ])
  func mirroredScreenSampleBoundary(
    width: Int, before: Float, after: Float, extent: Int, plane: Int, column: Int, included: Bool
  ) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    // Mark just one column. At exactly 5% the crop includes center 27.5 for
    // 550 px luma and 13.5 for 540 px chroma. At 5.01% it must exclude 27.5.
    let input = try makeNV12InputPixelBuffer(width: width, height: 8)
    do {
      CVPixelBufferLockBaseAddress(input, [])
      defer { CVPixelBufferUnlockBaseAddress(input, []) }
      for index in 0...1 {
        let base = try require(CVPixelBufferGetBaseAddressOfPlane(input, index))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(input, index)
        for row in 0..<(8 >> index) {
          let line = base.advanced(by: row * stride)
          memset(line, 224, width)
          if index == plane { memset(line.advanced(by: column << plane), 48, 1 << plane) }
        }
      }
    }
    let planes = try NV12PlaneTextures(pixelBuffer: input, device: device, normalized: true)
    let source = MetalVideoSource.nv12Textures(
      pixelBuffer: input, lumaTexture: planes.luma, chromaTexture: planes.chroma,
      alphaTexture: nil, alphaMaskKind: nil, contentKind: .screenCapture)
    let canvasWidth = extent + extent % 2
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: canvasWidth, height: 8, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    func sample(mirrored: Bool) throws -> Int {
      var layer = InputDeviceComponent(
        sourceCropRight: after * 100, sourceCropLeft: before * 100,
        destinationX: mirrored ? Float(extent) : 0)
      layer.destinationScaleX = mirrored ? -2 : 2
      var commands: [MetalVideoComponentCommand] = []
      ProgramComponent.inputCameraDevice(layer).appendComponentCommands(
        to: &commands, worldWidth: canvasWidth, worldHeight: 8, outputWidth: canvasWidth,
        outputHeight: 8, source: source, timeSeconds: 0)
      let output = try compositor.renderCommands(commands)
      if plane == 0 { return Int(luma(in: output, x: mirrored ? extent - 1 : 0, y: 0)) }
      return Int(chroma(in: output, x: mirrored ? extent / 2 - 1 : 0, y: 0).x)
    }
    let forward = try sample(mirrored: false)
    let reverse = try sample(mirrored: true)
    expectEqual(forward < 128, included)
    expectTrue(abs(forward - reverse) <= 1)
  }

  @Test(
    "LUB-1087: Moving a screen preserves its extent with integer or fractional crop edges",
    arguments: [(1920, 1080), (1280, 720)])
  func screenCropExtent(width: Int, height: Int) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let buffer = try OutputCanvasResourceManager(minimumBufferCount: 1).pixelBuffer(
      for: .init(
        width: width, height: height, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
    let planes = try NV12PlaneTextures(pixelBuffer: buffer, device: device, normalized: true)
    let source = MetalVideoSource.nv12Textures(
      pixelBuffer: buffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
      alphaTexture: nil, alphaMaskKind: nil, contentKind: .screenCapture)
    let cases: [(Int, Float, Float, Float)] = [
      (0, 0.1, 0.8, 0.1), (1, 0.1, 0.8, 0.1),
      (1, 0.3, 0.6, 0.1), (7, 0.3, 0.6, 0.1),
      (832, 0.39, 0.51, 0.1), (833, 0.39, 0.51, 0.1),
      (832, 0.36, 0.54, 0.1), (833, 0.36, 0.54, 0.1),
      (1, 0.1412, 0.6338, 0.225), (832, 0.1412, 0.6338, 0.225),
      (832, 0.3901, 0.51, 0.0999), (833, 0.3901, 0.51, 0.0999),
    ]
    for (offset, before, after, extent) in cases where offset < height {
      // Follow the saved Workspace's conversion from rational insets to percentages.
      let leading = before * 100
      let trailing = after * 100
      let layer = InputDeviceComponent(
        sourceCropTop: leading, sourceCropRight: trailing,
        sourceCropBottom: trailing, sourceCropLeft: leading,
        destinationX: Float(offset), destinationY: Float(offset))
      var commands: [MetalVideoComponentCommand] = []
      ProgramComponent.inputCameraDevice(layer).appendComponentCommands(
        to: &commands, worldWidth: width, worldHeight: height,
        outputWidth: width, outputHeight: height, source: source, timeSeconds: 0)
      let rect: SIMD4<UInt32>
      switch try require(commands.first) {
      case .directScreen(let direct):
        expectEqual(offset, 0)
        rect = direct.destinationRect
      case .cameraInput(let camera):
        expectTrue(offset != 0)
        expectTrue(abs(camera.sourceRect.z - extent) < 0.0000001)
        expectTrue(abs(camera.sourceRect.w - extent) < 0.0000001)
        rect = camera.destinationRect
      default:
        Issue.record("Expected a screen")
        return
      }
      expectEqual(rect.lowHalf, SIMD2(repeating: UInt32(offset)))
      let size = SIMD2(UInt32(Float(width) * extent), UInt32(Float(height) * extent))
      expectEqual(rect.highHalf &- rect.lowHalf, size)
    }
  }

  @Test(
    "LUB-1087: Mirroring a fractional crop keeps the scaled size and source interval",
    arguments: [
      (Float(0.3901), Float(0.51), Float(0.5), 95, 53),
      (0.3901, 0.51, 1, 191, 107), (0.3901, 0.51, 1.5, 287, 161),
      (0.3, 0.54, 1.25, 384, 216), (0.3001, 0.54, 1.25, 383, 215),
    ])
  func mirroredFractionalExtent(
    before: Float, after: Float, scale: Float, expectedWidth: Int, expectedHeight: Int
  ) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let buffer = try OutputCanvasResourceManager(minimumBufferCount: 1).pixelBuffer(
      for: .init(
        width: 1920, height: 1080, pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
    let planes = try NV12PlaneTextures(pixelBuffer: buffer, device: device, normalized: true)
    let source = MetalVideoSource.nv12Textures(
      pixelBuffer: buffer, lumaTexture: planes.luma, chromaTexture: planes.chroma,
      alphaTexture: nil, alphaMaskKind: nil, contentKind: .screenCapture)
    let width = UInt32(expectedWidth)
    let height = UInt32(expectedHeight)
    let extent = 1 - before - after
    for x in [scale, -scale] {
      for y in [scale, -scale] {
        var layer = InputDeviceComponent(
          sourceCropTop: before * 100, sourceCropRight: after * 100, sourceCropBottom: after * 100,
          sourceCropLeft: before * 100,
          destinationX: 832, destinationY: 832)
        layer.destinationScaleX = x
        layer.destinationScaleY = y
        var commands: [MetalVideoComponentCommand] = []
        ProgramComponent.inputCameraDevice(layer).appendComponentCommands(
          to: &commands, worldWidth: 1920, worldHeight: 1080, outputWidth: 1920, outputHeight: 1080,
          source: source, timeSeconds: 0)
        guard case .cameraInput(let camera) = try require(commands.first) else {
          Issue.record("A fractional crop should use the screen sampler")
          return
        }
        let left = x > 0 ? 832 : 832 - width
        let top = y > 0 ? 832 : 832 - height
        expectEqual(camera.destinationRect, [left, top, left + width, top + height])
        expectTrue(abs(camera.sourceRect.x - (x > 0 ? before : 1 - after)) < 0.0000001)
        expectTrue(abs(camera.sourceRect.y - (y > 0 ? before : 1 - after)) < 0.0000001)
        expectTrue(abs(camera.sourceRect.z - (x > 0 ? extent : -extent)) < 0.0000001)
        expectTrue(abs(camera.sourceRect.w - (y > 0 ? extent : -extent)) < 0.0000001)
      }
    }
  }

  @Test(
    "LUB-1087: In-place crop and zoom match a separate output on both NV12 planes",
    arguments: [true, false])
  func sampledScreenInPlace(videoRange: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try Fixture.makeCamera(videoRange: videoRange, device: device)
    if videoRange {
      CVBufferSetAttachment(
        input, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center,
        .shouldPropagate)
    }
    let screen = try edgeCommand(
      input, rect: [0, 0, 64, 48], device: device,
      crop: [0.25, 0.25, 0.5, 0.5], contentKind: .screenCapture)
    let reference = try Fixture.makeCamera(videoRange: videoRange, device: device)
    try compositor.renderCommands([screen], into: reference)
    try compositor.renderCommands([screen], into: input)
    let expected = try Planes(reference)
    let actual = try Planes(input)
    expectTrue(actual.luma == expected.luma)
    expectTrue(actual.chroma == expected.chroma)
  }

  @Test("LUB-1087: A shared IOSurface survives interrupted rendering and copy back")
  func sharedScreenSurfaceRetry() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let surface = try require(CVPixelBufferGetIOSurface(input)?.takeUnretainedValue())
    var alias: Unmanaged<CVPixelBuffer>?
    try require(CVPixelBufferCreateWithIOSurface(nil, surface, nil, &alias) == kCVReturnSuccess)
    let output = try require(alias).takeRetainedValue()
    let screen = try edgeCommand(
      input, rect: [0, 0, 64, 48], device: device,
      crop: [0.25, 0.25, 0.5, 0.5], contentKind: .screenCapture)
    let original = try Planes(input)
    let reference = try Fixture.makeCamera(videoRange: true, device: device)
    try compositor.renderCommands([screen], into: reference)
    var attempts = 0
    try compositor.renderCommands([screen], into: output) { _ in
      attempts += 1
      if attempts <= 2 {
        let source = try? Planes(input)
        expectTrue(source?.luma == original.luma)
        expectTrue(source?.chroma == original.chroma)
      }
      if attempts == 3 { fillLuma(of: output, with: 233) }
      guard attempts == 1 || attempts == 3 else { return nil }
      return CommandBufferFailure(underlyingError: MTLCommandBufferError(.internal))
    }
    expectEqual(attempts, 4)
    let expected = try Planes(reference)
    let actual = try Planes(output)
    expectTrue(actual.luma == expected.luma)
    expectTrue(actual.chroma == expected.chroma)
  }

  @Test("LUB-1087: Mixed screen grids shift only the incompatible chroma")
  func mixedScreenChroma() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let left = try Fixture.makeCamera(videoRange: true, device: device)
    let center = try Fixture.makeCamera(videoRange: true, device: device)
    let key = kCVImageBufferChromaLocationTopFieldKey
    for input in [left, center] {
      let tag =
        input === left ? kCVImageBufferChromaLocation_Left : kCVImageBufferChromaLocation_Center
      CVBufferSetAttachment(input, key, tag, .shouldPropagate)
      CVPixelBufferLockBaseAddress(input, [])
      defer { CVPixelBufferUnlockBaseAddress(input, []) }
      let uv = try require(CVPixelBufferGetBaseAddressOfPlane(input, 1))
      let stride = CVPixelBufferGetBytesPerRowOfPlane(input, 1)
      for y in 0...1 {
        uv.advanced(by: y * stride).storeBytes(
          of: SIMD4<UInt8>(64, 192, 192, 64), as: SIMD4<UInt8>.self)
      }
    }
    for (base, top) in [(center, left), (left, center)] {
      let bottom = try directCommand(base, device: device)
      let shifted = try directCommand(top, device: device, placement: .init(destinationX: 2))
      expectEqual(compositor.renderPlan(for: [bottom, shifted]), .composite)
      let output = try compositor.renderCommands([bottom, shifted])
      let tag = try require(CVBufferCopyAttachment(output, key, nil))
      let expected = try require(CVBufferCopyAttachment(base, key, nil))
      expectTrue(CFEqual(tag, expected))
      // Half a luma pixel is one quarter of a chroma texel.
      let x = base === center ? 1 : 2
      expectEqual(chroma(in: output, x: x, y: 0), base === center ? [96, 160] : [160, 96])
      expectEqual(chroma(in: output, x: 0, y: 0), [64, 192])
      expectEqual(luma(in: output, x: 4, y: 0), luma(in: top, x: 2, y: 0))

      // Leave only the first block or start at the second. The hidden side
      // of the sharp edge must never bleed into a cropped Direct layer.
      let crop = InputDeviceComponent(
        sourceCropRight: base === center ? 96.875 : 0,
        sourceCropLeft: base === center ? 0 : 3.125)
      let cropped = try directCommand(top, device: device, placement: crop)
      let edge = try compositor.renderCommands([bottom, cropped])
      expectEqual(chroma(in: edge, x: 0, y: 0), base === center ? [64, 192] : [192, 64])

      let replacement = try directCommand(top, device: device)
      let layers = [bottom, shifted, replacement]
      expectEqual(compositor.renderPlan(for: layers), .screens)
      let replaced = try compositor.renderCommands(layers)
      let finalTag = try require(CVBufferCopyAttachment(replaced, key, nil))
      expectTrue(CFEqual(finalTag, try require(CVBufferCopyAttachment(top, key, nil))))
      expectEqual(try Planes(replaced).chroma, try Planes(top).chroma)
    }

    let rect: SIMD4<UInt32> = [0, 0, 64, 48]
    let sampled = try edgeCommand(left, rect: rect, device: device, contentKind: .screenCapture)
    let normalized = try compositor.renderCommands([sampled])
    expectEqual(chroma(in: normalized, x: 0, y: 0), [96, 160])
    let camera = try edgeCommand(center, rect: rect, device: device)
    let background = try directCommand(left, device: device)
    let blended = try compositor.renderCommands([background, camera])
    expectEqual(chroma(in: blended, x: 1, y: 0), [160, 96])
    let matching = try edgeCommand(left, rect: rect, device: device)
    let aligned = try compositor.renderCommands([background, matching])
    expectEqual(chroma(in: aligned, x: 0, y: 0), [80, 176])
  }

  @Test(
    "LUB-1087: Direct clips the cropped source and overwrites an earlier Direct layer at even offsets"
  )
  func directScreenPlacement() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let bottom = try directCommand(input, device: device)
    let top = try directCommand(
      input, device: device,
      placement: .init(
        sourceCropTop: 25, sourceCropRight: 25, sourceCropBottom: 25,
        sourceCropLeft: 25, destinationX: -6, destinationY: 4))
    let expected = try Planes(input)
    let output = try Planes(compositor.renderCommands([bottom, top]))
    for plane in 0...1 {
      let original = plane == 0 ? expected.luma : expected.chroma
      let result = plane == 0 ? output.luma : output.chroma
      var reference = original
      for y in (4 >> plane)..<(28 >> plane) {
        for x in 0..<26 {
          reference[y * 64 + x] = original[(y + (8 >> plane)) * 64 + x + 22]
        }
      }
      expectTrue(result == reference)
    }
  }

  @Test(
    "LUB-1087: Only covered Direct pixels and their shared chroma change under an overlay",
    arguments: [Float(0), Float(0.5), Float(1)], [false, true])
  func directScreenOverlay(opacity: Float, leftSited: Bool) throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    if leftSited {
      CVBufferSetAttachment(
        input, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left,
        .shouldPropagate)
    }
    let direct = try directCommand(input, device: device)
    let overlay = MetalVideoComponentCommand.solidColor(
      SolidColorComponent(color: [1, 0, 0, 1], destinationRect: [1, 1, 2, 2], opacity: opacity))
    let expected = try Planes(input)
    let output = try Planes(compositor.renderCommands([direct, overlay]))
    expectTrue(output.luma.prefix(65) == expected.luma.prefix(65))
    expectTrue(output.luma.dropFirst(66) == expected.luma.dropFirst(66))
    expectTrue(output.chroma.dropFirst(2) == expected.chroma.dropFirst(2))
    let y = Float(expected.luma[65]) * (1 - opacity) + 63 * opacity
    expectTrue(abs(Float(output.luma[65]) - y) <= 1)
    for channel in 0...1 {
      let original = Float(expected.chroma[channel])
      let red: Float = channel == 0 ? 102 : 240
      let value = original + (red - original) * opacity / 4
      expectTrue(abs(Float(output.chroma[channel]) - value) <= 1)
    }
  }

  @Test("LUB-1087: Pooled Direct copies clear gaps and replace complete chroma blocks in order")
  func directScreenNV12Composition() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let back = try directCommand(input, device: device)
    let other = try Fixture.makeCamera(videoRange: true, device: device)
    fillLuma(of: other, with: 128)
    let top = try directCommand(
      other, device: device,
      placement: .init(sourceCropTop: 25, sourceCropRight: 25, destinationX: 6, destinationY: -4))
    let bottom = try directCommand(
      input, device: device, placement: .init(destinationX: -26, destinationY: 8))
    let reference = try Fixture.makeCamera(videoRange: true, device: device)
    for layers in [[back], [bottom], [bottom, top], [top, bottom], [top, back, bottom], []] {
      expectEqual(compositor.renderPlan(for: layers), .screens)
      let actual = try Planes(compositor.renderCommands(layers))
      try compositor.renderCommands(layers, into: reference)
      let expected = try Planes(reference)
      expectTrue(actual.luma == expected.luma)
      expectTrue(actual.chroma == expected.chroma)
    }
    let blank = try Planes(compositor.renderCommands([]))
    expectTrue(blank.luma.allSatisfy { $0 == 16 })
    expectTrue(blank.chroma.allSatisfy { $0 == 128 })
    let partial = try Planes(compositor.renderCommands([bottom, top]))
    expectEqual(partial.luma[63], 16)
    expectEqual(partial.chroma[63], 128)

    // The fully composed reference path must not clear an aliased destination before reading it.
    try compositor.renderCommands([bottom, top], into: input)
    let aliased = try Planes(input)
    expectTrue(aliased.luma == partial.luma)
    expectTrue(aliased.chroma == partial.chroma)
  }

  @Test("LUB-1087: Partial composition matches the complete Canvas, including odd overlay edges")
  func directScreenOverlayRegion() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let configuration = VideoCompositorConfiguration(
      width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1)
    let compositor = try CanvasVideoCompositor(
      configuration: configuration,
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let screen = try directCommand(input, device: device)
    let displaced = try directCommand(
      input, device: device, placement: .init(destinationX: 16, destinationY: 22))
    let camera = try makeChromaEdge(width: 64, height: 48)
    let (color, alpha) = try Fixture.makeOverlay(device: device)
    let rect: SIMD4<UInt32> = [15, 13, 41, 31]
    let part: CanvasVideoCompositor.RenderPlan = .region([14, 12, 42, 32])
    let overlay = MetalVideoComponentCommand.retainedTexture(
      .init(
        colorTexture: color, alphaTexture: alpha, destinationRect: rect, sourceRect: [1, 0, 0, 1]))
    let unmasked = try edgeCommand(camera, rect: rect, device: device, crop: [0.1, 0.2, 0.7, 0.6])
    let masked = try edgeCommand(camera, rect: rect, device: device, withOpaqueMask: true)
    let gradient = MetalVideoComponentCommand.linearGradient(
      .init(
        start: [0, 0], end: [1, 1], startColor: [1, 0, 0, 1], endColor: [0, 0, 1, 0.2],
        destinationRect: rect))
    let patch = MetalVideoComponentCommand.testPattern(
      .init(timeSeconds: 0.25, destinationRect: [3, 5, 11, 9]))
    let badge = MetalVideoComponentCommand.solidColor(
      .init(color: [0.4, 0, 0.9, 0.55], destinationRect: [27, 23, 34, 28]))
    let reference = try Fixture.makeCamera(videoRange: true, device: device)
    let cases: [([MetalVideoComponentCommand], CanvasVideoCompositor.RenderPlan)] = [
      ([screen, overlay], part), ([screen, unmasked], part),
      ([screen, masked, overlay], part), ([screen, gradient], part),
      ([screen, unmasked, displaced], part), ([screen, displaced, overlay], part),
      ([screen, patch, displaced, badge], .region([2, 4, 34, 28])),
      ([screen, patch, badge, screen], .region([2, 4, 34, 28])),
      (
        [screen, patch, .testPattern(.init(timeSeconds: 0, destinationRect: [59, 41, 64, 48]))],
        .composite
      ),
      (
        [screen, .solidColor(.init(color: [1, 0, 0, 0.7], destinationRect: [63, 47, 64, 48]))],
        .region([62, 46, 64, 48])
      ),
      (
        [screen, .solidColor(.init(color: [1, 0, 1, 0.3], destinationRect: [0, 0, 64, 48]))],
        .composite
      ),
      ([displaced, overlay], .composite), ([overlay, screen], .composite),
    ]
    for (index, entry) in cases.enumerated() {
      let (commands, plan) = entry
      expectEqual(compositor.renderPlan(for: commands), plan, "Case \(index)")
      let result = try Planes(compositor.renderCommands(commands))
      try compositor.renderCommands(commands, into: reference)
      let expected = try Planes(reference)
      expectTrue(result.luma == expected.luma, "Case \(index) Y")
      expectTrue(result.chroma == expected.chroma, "Case \(index) CbCr")
    }
    let fullRange = try CanvasVideoCompositor(configuration: configuration, device: device)
    expectEqual(fullRange.renderPlan(for: [screen]), .composite)
    expectEqual(fullRange.renderPlan(for: [screen, overlay]), .composite)
    let narrower = try CanvasVideoCompositor(
      configuration: .init(width: 32, height: 24, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    expectEqual(narrower.renderPlan(for: [screen]), .composite)
  }

  @Test("LUB-1087: A GPU reset retries both Direct copies and partial composition")
  func interruptedScreenCommands() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let compositor = try CanvasVideoCompositor(
      configuration: .init(width: 64, height: 48, pixelBufferPoolMinimumBufferCount: 1),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, device: device)
    let input = try Fixture.makeCamera(videoRange: true, device: device)
    let screen = try directCommand(input, device: device)
    let clipped = try directCommand(input, device: device, placement: .init(destinationX: -2))
    let overlay = MetalVideoComponentCommand.solidColor(
      .init(color: [0, 1, 0, 0.5], destinationRect: [5, 19, 13, 23]))
    for commands in [[clipped], [screen, overlay]] {
      let expected = try Planes(compositor.renderCommands(commands))
      let output = try compositor.renderCommands([])
      var attempts = 0
      try compositor.renderCommands(commands, into: output, pooled: true) { _ in
        attempts += 1
        if attempts == 1 {
          fillLuma(of: output, with: 233)
          return CommandBufferFailure(underlyingError: MTLCommandBufferError(.internal))
        }
        return nil
      }
      expectEqual(attempts, 2)
      let actual = try Planes(output)
      expectTrue(actual.luma == expected.luma)
      expectTrue(actual.chroma == expected.chroma)
    }
  }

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
    crop: SIMD4<Float> = [0, 0, 1, 1], withOpaqueMask: Bool = false,
    contentKind: VideoFrameContentKind = .captured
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
          contentKind: contentKind),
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

  static func makeCamera(videoRange: Bool, device: MTLDevice) throws -> CVPixelBuffer {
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

  static func makeOverlay(device: MTLDevice) throws -> (MTLTexture, MTLTexture) {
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
