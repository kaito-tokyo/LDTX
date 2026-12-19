// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import LDTXCorelibs
import LDTXProgramRendering
import LDTXVideoComposition
import Metal
import Testing
import simd

@Suite(.tags(.hard))
struct ProgramRenderingOrderIntegrationTestSuite {
  @Test("LUB-1020: Clock does not emit placeholder pixels before retained texture exists")
  func clockDoesNotEmitPlaceholderPixelsBeforeRetainedTextureExists() {
    var commands: [MetalVideoComponentCommand] = []
    ProgramComponent.textOverlay(TextOverlayComponent()).appendComponentCommands(
      to: &commands,
      worldWidth: 1920,
      worldHeight: 1080,
      outputWidth: 1920,
      outputHeight: 1080,
      source: nil,
      timeSeconds: 123
    )

    expectTrue(commands.isEmpty)
  }

  @Test("LUB-1020: Clock emits retained texture command when runtime cache exists")
  func clockEmitsRetainedTextureCommandWhenRuntimeCacheExists() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 320,
      height: 96,
      mipmapped: false
    )
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let step = CompositeProgramStep(id: "clock", component: .textOverlay(TextOverlayComponent()))
    let composite = CompositeProgramDefinition(steps: [step])
    var commands: [MetalVideoComponentCommand] = []

    composite.appendComponentCommands(
      to: &commands,
      worldWidth: 1920,
      worldHeight: 1080,
      outputWidth: 1920,
      outputHeight: 1080,
      retainedTextureForStep: { candidate in
        guard candidate.name == step.name else { return nil }
        return RetainedTextureComponent(
          colorTexture: texture,
          destinationRect: SIMD4<UInt32>(96, 54, 710, 183)
        )
      },
      timeSeconds: 0
    )

    let command = try require(commands.first)
    guard case .retainedTexture(let retained) = command else {
      Issue.record("Expected a retained Clock texture command.")
      return
    }
    expectTrue(retained.colorTexture === texture)
    expectEqual(retained.destinationRect, SIMD4<UInt32>(96, 54, 710, 183))
  }

  @Test("LUB-1072: Web Widget draws only its retained texture")
  func webWidgetDrawsOnlyItsRetainedTexture() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 400,
      height: 300,
      mipmapped: false
    )
    descriptor.usage = .shaderRead
    let texture = try require(device.makeTexture(descriptor: descriptor))
    let step = CompositeProgramStep(
      id: "widget",
      component: .webWidget(
        WebWidgetComponent(
          url: "https://example.com", viewportWidth: 400, viewportHeight: 300,
          destinationX: 0.25, destinationY: 0.5, destinationWidth: 400 / 1920,
          destinationHeight: 300 / 1080)))
    let composite = CompositeProgramDefinition(steps: [step])
    var withoutTexture: [MetalVideoComponentCommand] = []
    var withTexture: [MetalVideoComponentCommand] = []

    composite.appendComponentCommands(
      to: &withoutTexture, worldWidth: 1920, worldHeight: 1080, outputWidth: 1920,
      outputHeight: 1080, timeSeconds: 0)
    composite.appendComponentCommands(
      to: &withTexture, worldWidth: 1920, worldHeight: 1080, outputWidth: 1920,
      outputHeight: 1080,
      retainedTextureForStep: { candidate in
        guard candidate.name == step.name else { return nil }
        return RetainedTextureComponent(
          colorTexture: texture, destinationRect: SIMD4<UInt32>(480, 540, 880, 840))
      },
      timeSeconds: 0)

    expectTrue(withoutTexture.isEmpty)
    expectEqual(withTexture.count, 1)
    guard case .retainedTexture(let retained) = withTexture.first else {
      Issue.record("Expected a retained Web Widget texture command.")
      return
    }
    expectTrue(retained.colorTexture === texture)
    expectEqual(retained.destinationRect, SIMD4<UInt32>(480, 540, 880, 840))
  }

  @Test("LUB-1020: Composite rendering uses last video component as bottom layer")
  func compositeRenderingUsesLastVideoComponentAsBottomLayer() throws {
    let composite = CompositeProgramDefinition(steps: [
      CompositeProgramStep(
        component: .fillSolidColor(
          FillSolidColorComponent(
            red: 1,
            green: 0,
            blue: 0,
            alpha: 1
          ))),
      CompositeProgramStep(
        component: .fillSolidColor(
          FillSolidColorComponent(
            red: 0,
            green: 1,
            blue: 0,
            alpha: 1
          ))),
    ])

    var commands: [MetalVideoComponentCommand] = []
    composite.appendComponentCommands(
      to: &commands, worldWidth: 64, worldHeight: 64, outputWidth: 64, outputHeight: 64,
      timeSeconds: 0)

    let first = try require(commands.first)
    let last = try require(commands.last)
    guard case .solidColor(let bottom) = first,
      case .solidColor(let top) = last
    else {
      Issue.record("Expected solid-color commands in rendered order.")
      return
    }

    expectEqual(bottom.color, SIMD4<Float>(0, 1, 0, 1))
    expectEqual(top.color, SIMD4<Float>(1, 0, 0, 1))
  }

  @Test("LUB-1020: Hidden camera without background removal produces opaque black")
  func hiddenCameraWithoutBackgroundRemovalProducesOpaqueBlack() throws {
    let source = try makeDummySource(hasAlphaMask: false)
    let command = try require(cameraCommand(source: source))

    guard case .solidColor(let fill) = command else {
      Issue.record("Expected a hidden camera to produce a solid-color command.")
      return
    }
    expectEqual(fill.color, SIMD4<Float>(0, 0, 0, 1))
  }

  @Test("LUB-1020: Hidden camera with background removal produces transparent black")
  func hiddenCameraWithBackgroundRemovalProducesTransparentBlack() throws {
    let source = try makeDummySource(hasAlphaMask: true)
    let command = try require(cameraCommand(source: source))

    guard case .solidColor(let fill) = command else {
      Issue.record("Expected a hidden background-removed camera to produce a solid-color command.")
      return
    }
    expectEqual(fill.color, SIMD4<Float>(0, 0, 0, 0))
  }

  @Test("LUB-1020: Captured camera still produces camera input command")
  func capturedCameraStillProducesCameraInputCommand() throws {
    let source = try makeSource(contentKind: .captured, hasAlphaMask: false)
    let command = try require(cameraCommand(source: source))

    guard case .cameraInput = command else {
      Issue.record("Expected an visible camera to keep the normal camera-input command.")
      return
    }
  }

  @Test("LUB-1020: Camera destination uses independent scale axes")
  func cameraDestinationUsesIndependentScaleAxes() throws {
    let source = try makeSource(contentKind: .captured, hasAlphaMask: false)
    var commands: [MetalVideoComponentCommand] = []
    ProgramComponent.inputCameraDevice(
      InputDeviceComponent(destinationScaleX: 0.5, destinationScaleY: 0.25)
    ).appendComponentCommands(
      to: &commands,
      worldWidth: 64,
      worldHeight: 64,
      outputWidth: 64,
      outputHeight: 64,
      source: source,
      timeSeconds: 0
    )

    guard case .cameraInput(let camera) = try require(commands.first) else {
      Issue.record("Expected a camera-input command.")
      return
    }
    expectEqual(camera.destinationRect, SIMD4<UInt32>(0, 0, 32, 16))
  }

  @Test("LUB-1020: Camera negative scales reverse sampling across clipped bounds")
  func cameraNegativeScalesReverseSamplingAcrossClippedBounds() throws {
    let source = try makeSource(contentKind: .captured, hasAlphaMask: false)
    var commands: [MetalVideoComponentCommand] = []
    ProgramComponent.inputCameraDevice(
      InputDeviceComponent(
        destinationX: 16, destinationY: 16,
        destinationScaleX: -0.5, destinationScaleY: -0.25)
    ).appendComponentCommands(
      to: &commands, worldWidth: 64, worldHeight: 64,
      outputWidth: 64, outputHeight: 64, source: source, timeSeconds: 0)
    guard case .cameraInput(let camera) = try require(commands.first) else {
      Issue.record("Expected a camera-input command.")
      return
    }
    expectEqual(camera.destinationRect, SIMD4<UInt32>(0, 0, 16, 16))
    expectEqual(camera.sourceRect, SIMD4<Float>(0.5, 1, -0.5, -1))
  }

  @Test(
    "LUB-1020: An Image draws the centered part of its image that covers the canvas",
    arguments: [
      // A square image on a Landscape canvas shows its middle rows.
      ImageCoverCase(
        canvas: SIMD2(1920, 1080), image: SIMD2(1000, 1000), cropLeft: 0,
        destination: SIMD4(0, 0, 1920, 1080), source: SIMD4(0, 0.21875, 1, 0.5625)),
      // The same image on a Portrait canvas shows its middle columns.
      ImageCoverCase(
        canvas: SIMD2(1080, 1920), image: SIMD2(1000, 1000), cropLeft: 0,
        destination: SIMD4(0, 0, 1080, 1920), source: SIMD4(0.21875, 0, 0.5625, 1)),
      // An image of the canvas's own aspect ratio is shown whole.
      ImageCoverCase(
        canvas: SIMD2(1920, 1080), image: SIMD2(3840, 2160), cropLeft: 0,
        destination: SIMD4(0, 0, 1920, 1080), source: SIMD4(0, 0, 1, 1)),
      // A left inset crops the covering region, not the whole image.
      ImageCoverCase(
        canvas: SIMD2(1080, 1920), image: SIMD2(1000, 1000), cropLeft: 50,
        destination: SIMD4(0, 0, 540, 1920), source: SIMD4(0.5, 0, 0.28125, 1)),
    ])
  func imageCoversCanvas(_ testCase: ImageCoverCase) throws {
    let source = try makeSource(
      contentKind: .captured, hasAlphaMask: false, width: testCase.image.x,
      height: testCase.image.y)
    let camera = try makeSource(contentKind: .captured, hasAlphaMask: false)
    let url = URL(fileURLWithPath: "/tmp/background.png")
    let composite = CompositeProgramDefinition(steps: [
      CompositeProgramStep(
        id: "image",
        component: .image(ImageComponent(imageURL: url, sourceCropLeft: testCase.cropLeft)))
    ])
    var commands: [MetalVideoComponentCommand] = []
    composite.appendComponentCommands(
      to: &commands, worldWidth: testCase.canvas.x, worldHeight: testCase.canvas.y,
      outputWidth: testCase.canvas.x, outputHeight: testCase.canvas.y, source: camera,
      sourceForImage: { $0 == url ? source : nil }, timeSeconds: 0)

    guard case .cameraInput(let image) = try require(commands.first),
      case .nv12Textures(_, let luma, _, _, _, _) = image.source
    else {
      Issue.record("Expected the Image to draw its decoded image.")
      return
    }
    expectEqual(luma.width, testCase.image.x)
    expectEqual(image.destinationRect, testCase.destination)
    expectTrue(simd_distance(image.sourceRect, testCase.source) < 1e-5)
  }

  @Test("LUB-1020: An Image whose image is not decoded draws nothing")
  func imageWithoutDecodedImageDrawsNothing() throws {
    let camera = try makeSource(contentKind: .captured, hasAlphaMask: false)
    for component in [
      ImageComponent(imageURL: URL(fileURLWithPath: "/tmp/background.png")), ImageComponent(),
    ] {
      var commands: [MetalVideoComponentCommand] = []
      CompositeProgramDefinition(steps: [
        CompositeProgramStep(id: "image", component: .image(component))
      ])
      .appendComponentCommands(
        to: &commands, worldWidth: 64, worldHeight: 64, outputWidth: 64, outputHeight: 64,
        source: camera, timeSeconds: 0)
      expectTrue(commands.isEmpty)
    }
  }

  struct ImageCoverCase: Sendable {
    var canvas: SIMD2<Int>
    var image: SIMD2<Int>
    var cropLeft: Float
    var destination: SIMD4<UInt32>
    var source: SIMD4<Float>
  }

  private func cameraCommand(source: MetalVideoSource) -> MetalVideoComponentCommand? {
    var commands: [MetalVideoComponentCommand] = []
    ProgramComponent.inputCameraDevice(InputDeviceComponent()).appendComponentCommands(
      to: &commands,
      worldWidth: 64,
      worldHeight: 64,
      outputWidth: 64,
      outputHeight: 64,
      source: source,
      timeSeconds: 0
    )
    return commands.first
  }

  private func makeDummySource(hasAlphaMask: Bool) throws -> MetalVideoSource {
    try makeSource(contentKind: .dummy, hasAlphaMask: hasAlphaMask)
  }

  private func makeSource(
    contentKind: VideoFrameContentKind,
    hasAlphaMask: Bool,
    width: Int = 16,
    height: Int = 16
  ) throws -> MetalVideoSource {
    let device = try require(MTLCreateSystemDefaultDevice())
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
      &pixelBuffer
    )
    expectEqual(status, kCVReturnSuccess)
    let buffer = try require(pixelBuffer)
    let surface = try require(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue())
    let metalTexture = try require(
      device.makeTexture(
        descriptor: MTLTextureDescriptor.texture2DDescriptor(
          pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false),
        iosurface: surface,
        plane: 0))
    let alphaTexture =
      hasAlphaMask
      ? device.makeTexture(
        descriptor: MTLTextureDescriptor.texture2DDescriptor(
          pixelFormat: .r8Unorm,
          width: 16,
          height: 16,
          mipmapped: false
        ))
      : nil
    return .nv12Textures(
      pixelBuffer: buffer,
      lumaTexture: metalTexture,
      chromaTexture: metalTexture,
      alphaTexture: alphaTexture,
      alphaMaskKind: hasAlphaMask ? .oneComponent8 : nil,
      contentKind: contentKind
    )
  }
}
