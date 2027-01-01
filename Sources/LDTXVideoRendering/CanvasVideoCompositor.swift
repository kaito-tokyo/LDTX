// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import IOSurface
import LDTXInternalProtocols
import LDTXVideoComposition
import Metal
import OSLog
import simd

/// Copies aligned screens directly into NV12 and composites layers that require blending.
///
/// Blended regions are drawn as quads into an `rgba16Float` canvas that holds gamma-domain BT.709
/// Y′CbCr, blended with fixed-function source-over blending, and one compute pass then packs the
/// canvas into the NV12 output. Blended pixels are quantized once per frame.
/// The output range follows the output buffer. `420f` is written full range and `420v`
/// video range, and the buffer is tagged BT.709. See `Sources/LDTXVideoRendering/docs/canvas-compositor.md`.
// @unchecked Sendable: `lock` serializes every render and access to the lazy `canvas`. The
// other members are immutable `let`s; the Metal objects are thread-safe and
// `outputCanvasResourceManager` locks its pixel-buffer pools.
public final class CanvasVideoCompositor: @unchecked Sendable {
  public let configuration: VideoCompositorConfiguration
  public let device: MTLDevice
  public let outputPixelFormat: OSType

  private let commandQueue: MTLCommandQueue
  private var canvas: MTLTexture?
  private let solidColorPipeline: MTLRenderPipelineState
  private let linearGradientPipeline: MTLRenderPipelineState
  private let radialGradientPipeline: MTLRenderPipelineState
  private let conicGradientPipeline: MTLRenderPipelineState
  private let testPatternPipeline: MTLRenderPipelineState
  private let cameraPipelines: [CameraAlphaKind: MTLRenderPipelineState]
  private let directScreenPipeline: MTLRenderPipelineState
  private let retainedTexturePipeline: MTLRenderPipelineState
  private let retainedTextureAlphaPipeline: MTLRenderPipelineState
  private let packPipeline: MTLComputePipelineState
  private let clearScreenPipeline: MTLComputePipelineState
  private let directCameraChromaPipeline: MTLComputePipelineState
  private let outputCanvasResourceManager: OutputCanvasResourceManager
  private let outputPixelBufferRequest: OutputCanvasResourceManager.PixelBufferRequest
  private let lock = NSLock()

  private static let logger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "CanvasVideoCompositor")

  private enum CameraAlphaKind: UInt32, CaseIterable {
    case none = 0
    case oneComponent8 = 1
    case foregroundShare = 2
  }

  // Layouts match the structs in CanvasCompositorShaders.metal.
  private struct QuadUniforms {
    var destinationRect: SIMD4<Float>
    var canvasSize: SIMD2<Float>
    var padding = SIMD2<Float>.zero
  }

  private struct GradientUniforms {
    var color0: SIMD4<Float>
    var color1: SIMD4<Float>
    var geometry: SIMD4<Float>
  }

  private struct CameraUniforms {
    var sourceOrigin: SIMD2<Float>
    var sourceScale: SIMD2<Float>
    var videoRange: UInt32
    var padding0: UInt32 = 0
    var chromaOffset = SIMD2<Float>.zero
    var lumaBounds = SIMD4<Float>(0, 0, 1, 1)
    var chromaBounds = SIMD4<Float>(0, 0, 1, 1)
  }

  private struct RetainedUniforms {
    var sourceOrigin: SIMD2<Float>
    var sourceScale: SIMD2<Float>
  }

  private struct DirectChromaUniforms {
    var camera: CameraUniforms
    var firstBlock: SIMD2<UInt32>
    var layerIndex: UInt32
    var layerCount: UInt32
    var outputVideoRange: UInt32
  }

  /// A progressive screen uses the top-field location. Preserve both original
  /// attachments, including their absence, when publishing a pooled buffer.
  private struct ChromaGrid {
    let top: CFTypeRef?
    let bottom: CFTypeRef?
    let offset: SIMD2<Float>

    init(_ buffer: CVPixelBuffer? = nil) {
      top = buffer.flatMap {
        CVBufferCopyAttachment($0, kCVImageBufferChromaLocationTopFieldKey, nil)
      }
      bottom = buffer.flatMap {
        CVBufferCopyAttachment($0, kCVImageBufferChromaLocationBottomFieldKey, nil)
      }
      // Offsets from the center of a 2x2 block in luma pixels.
      let location = top ?? bottom
      if let location, CFEqual(location, kCVImageBufferChromaLocation_Left) {
        offset = [-0.5, 0]
      } else if let location, CFEqual(location, kCVImageBufferChromaLocation_TopLeft) {
        offset = [-0.5, -0.5]
      } else if let location, CFEqual(location, kCVImageBufferChromaLocation_Top) {
        offset = [0, -0.5]
      } else if let location, CFEqual(location, kCVImageBufferChromaLocation_BottomLeft) {
        offset = [-0.5, 0.5]
      } else if let location, CFEqual(location, kCVImageBufferChromaLocation_Bottom) {
        offset = [0, 0.5]
      } else {
        offset = .zero
      }
    }

    func apply(to buffer: CVPixelBuffer) {
      func set(_ key: CFString, _ value: CFTypeRef?) {
        if let value {
          CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
        } else {
          CVBufferRemoveAttachment(buffer, key)
        }
      }
      set(kCVImageBufferChromaLocationTopFieldKey, top)
      set(kCVImageBufferChromaLocationBottomFieldKey, bottom)
    }
  }

  /// Use the bottom visible Direct screen as the output grid. An opaque
  /// full-screen replacement hides any incompatible grids below it.
  private func renderOptions(
    for components: [MetalVideoComponentCommand], pooled: Bool
  ) -> (plan: RenderPlan, grid: ChromaGrid) {
    var output: ChromaGrid?
    var mixed = false
    for case .directScreen(let screen) in components {
      guard case .nv12Textures(let buffer, _, _, _, _, _) = screen.source else { continue }
      let grid = ChromaGrid(buffer)
      if let current = output, screen.destinationRect != canvasBounds {
        if grid.offset != current.offset { mixed = true }
      } else {
        output = grid
        mixed = false
      }
    }
    let plan = pooled && !mixed ? pooledPlan(for: components) : .composite
    return (plan, output ?? ChromaGrid())
  }

  /// - Parameter outputPixelFormat: `kCVPixelFormatType_420YpCbCr8BiPlanarFullRange` (the
  ///   default) or `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`.
  public init(
    configuration: VideoCompositorConfiguration,
    outputPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    outputCanvasResourceManager: OutputCanvasResourceManager? = nil,
    device: MTLDevice? = MTLCreateSystemDefaultDevice()
  ) throws {
    guard configuration.width > 0,
      configuration.height > 0,
      configuration.pixelBufferPoolMinimumBufferCount > 0,
      Self.isSupportedOutputFormat(outputPixelFormat)
    else {
      throw VideoCompositorError.invalidConfiguration
    }
    guard let device, let commandQueue = device.makeCommandQueue() else {
      throw VideoCompositorError.metalDeviceUnavailable
    }

    self.configuration = configuration
    self.device = device
    self.outputPixelFormat = outputPixelFormat
    self.commandQueue = commandQueue
    self.outputCanvasResourceManager =
      outputCanvasResourceManager
      ?? OutputCanvasResourceManager(
        minimumBufferCount: configuration.pixelBufferPoolMinimumBufferCount)
    outputPixelBufferRequest = OutputCanvasResourceManager.PixelBufferRequest(
      width: configuration.width,
      height: configuration.height,
      pixelFormat: outputPixelFormat
    )

    do {
      let library = try MetalBundleLibrary.make(
        device: device, bundleOf: CanvasVideoCompositorBundleToken.self)
      func render(
        _ fragment: String, constants: MTLFunctionConstantValues? = nil,
        overwrite: Bool = false
      ) throws
        -> MTLRenderPipelineState
      {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "canvasQuadVertex")
        descriptor.fragmentFunction =
          if let constants {
            try library.makeFunction(name: fragment, constantValues: constants)
          } else {
            library.makeFunction(name: fragment)
          }
        guard descriptor.vertexFunction != nil, descriptor.fragmentFunction != nil else {
          throw VideoCompositorError.shaderCompilationFailed("\(fragment) was not found.")
        }
        guard let attachment = descriptor.colorAttachments[0] else {
          throw VideoCompositorError.invalidConfiguration
        }
        attachment.pixelFormat = .rgba16Float
        attachment.isBlendingEnabled = !overwrite
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .sourceAlpha
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        // Canvas alpha tracks the surviving Direct contribution. Only an opaque
        // Direct draw writes one; later layers attenuate it by their transparency.
        attachment.sourceAlphaBlendFactor = .zero
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try device.makeRenderPipelineState(descriptor: descriptor)
      }
      solidColorPipeline = try render("canvasSolidColorFragment")
      directScreenPipeline = try render("canvasDirectScreenFragment", overwrite: true)
      linearGradientPipeline = try render("canvasLinearGradientFragment")
      radialGradientPipeline = try render("canvasRadialGradientFragment")
      conicGradientPipeline = try render("canvasConicGradientFragment")
      testPatternPipeline = try render("canvasTestPatternFragment")
      var cameraPipelines: [CameraAlphaKind: MTLRenderPipelineState] = [:]
      for kind in CameraAlphaKind.allCases {
        let constants = MTLFunctionConstantValues()
        var value = kind.rawValue
        constants.setConstantValue(&value, type: .uint, index: 0)
        cameraPipelines[kind] = try render("canvasCameraFragment", constants: constants)
      }
      self.cameraPipelines = cameraPipelines
      func retained(hasAlpha: Bool) throws -> MTLRenderPipelineState {
        let constants = MTLFunctionConstantValues()
        var value = hasAlpha
        constants.setConstantValue(&value, type: .bool, index: 1)
        return try render("canvasRetainedTextureFragment", constants: constants)
      }
      retainedTexturePipeline = try retained(hasAlpha: false)
      retainedTextureAlphaPipeline = try retained(hasAlpha: true)
      func compute(_ name: String) throws -> MTLComputePipelineState {
        guard let function = library.makeFunction(name: name) else {
          throw VideoCompositorError.shaderCompilationFailed("\(name) was not found.")
        }
        return try device.makeComputePipelineState(function: function)
      }
      clearScreenPipeline = try compute("canvasClearScreenKernel")
      packPipeline = try compute("canvasPackNV12Kernel")
      directCameraChromaPipeline = try compute("canvasDirectCameraChromaKernel")
    } catch let error as VideoCompositorError {
      throw error
    } catch {
      throw VideoCompositorError.shaderCompilationFailed(error.localizedDescription)
    }
  }

  public func renderCommands(_ components: [MetalVideoComponentCommand]) throws -> CVPixelBuffer {
    let outputPixelBuffer = try outputCanvasResourceManager.pixelBuffer(
      for: outputPixelBufferRequest)
    try renderCommands(components, into: outputPixelBuffer, pooled: true, failureOf: Self.failure)
    return outputPixelBuffer
  }

  /// Renders into `outputPixelBuffer`, drawing the frame again when a GPU reset discarded it.
  /// A caller-supplied destination may alias a source. Read all layers before writing to it.
  public func renderCommands(
    _ components: [MetalVideoComponentCommand], into outputPixelBuffer: CVPixelBuffer
  ) throws {
    try renderCommands(components, into: outputPixelBuffer, failureOf: Self.failure)
  }

  /// `failureOf` returns why a completed command buffer failed, or `nil`; tests inject failures.
  func renderCommands(
    _ components: [MetalVideoComponentCommand], into outputPixelBuffer: CVPixelBuffer,
    pooled: Bool = false,
    failureOf: (MTLCommandBuffer) -> CommandBufferFailure?
  ) throws {
    // Keep input CV buffers and texture wrappers alive through GPU completion,
    // including the encoding-error path, which submits no work.
    defer { withExtendedLifetime((components, outputPixelBuffer)) {} }
    let outputFormat = CVPixelBufferGetPixelFormatType(outputPixelBuffer)
    guard CVPixelBufferGetWidth(outputPixelBuffer) == configuration.width,
      CVPixelBufferGetHeight(outputPixelBuffer) == configuration.height,
      Self.isSupportedOutputFormat(outputFormat)
    else {
      Self.logger.error(
        "Invalid output pixel buffer expectedWidth=\(self.configuration.width, privacy: .public) expectedHeight=\(self.configuration.height, privacy: .public) actualWidth=\(CVPixelBufferGetWidth(outputPixelBuffer), privacy: .public) actualHeight=\(CVPixelBufferGetHeight(outputPixelBuffer), privacy: .public) actualPixelFormat=\(outputFormat, privacy: .public)"
      )
      throw VideoCompositorError.invalidConfiguration
    }
    let (plan, grid) = renderOptions(for: components, pooled: pooled)
    // The chroma correction pass still reads sources after packing. Keep an
    // aliased input intact until all render attempts have finished.
    let temporary: CVPixelBuffer?
    if !pooled && Self.readsDestination(outputPixelBuffer, in: components) {
      var request = outputPixelBufferRequest
      request.pixelFormat = outputFormat
      temporary = try outputCanvasResourceManager.pixelBuffer(for: request)
    } else {
      temporary = nil
    }
    defer { withExtendedLifetime(temporary) {} }
    let destination: NV12PlaneTextures
    let output: NV12PlaneTextures
    do {
      func planes(_ buffer: CVPixelBuffer) throws -> NV12PlaneTextures {
        try NV12PlaneTextures(
          pixelBuffer: buffer, device: device, usage: [.shaderRead, .shaderWrite], normalized: true)
      }
      destination = try planes(outputPixelBuffer)
      output = try temporary.map(planes) ?? destination
    } catch {
      throw VideoCompositorError.textureCreationFailed
    }

    try lock.withLock {
      try submit(failureOf: failureOf) { commandBuffer in
        if plan != .composite {
          try encodeScreens(components, output: output, commandBuffer: commandBuffer)
        }
        if plan != .screens {
          try encodeComposition(
            components, output: output, outputFormat: outputFormat, plan: plan,
            chromaOffset: grid.offset, commandBuffer: commandBuffer)
        }
      }
      if temporary != nil {
        // Retry only the copy if it was interrupted after writing some pixels.
        try submit(failureOf: failureOf) { commandBuffer in
          guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw VideoCompositorError.commandEncoderCreationFailed
          }
          blit.copy(from: output.luma, to: destination.luma)
          blit.copy(from: output.chroma, to: destination.chroma)
          blit.endEncoding()
        }
      }
    }
    // Read every source before changing attachments on an aliased destination.
    CVBufferSetAttachments(outputPixelBuffer, Self.bt709Attachments, .shouldPropagate)
    grid.apply(to: outputPixelBuffer)
  }

  private static func readsDestination(
    _ destination: CVPixelBuffer, in components: [MetalVideoComponentCommand]
  ) -> Bool {
    guard let surface = CVPixelBufferGetIOSurface(destination)?.takeUnretainedValue() else {
      return false
    }
    let id = IOSurfaceGetID(surface)
    return components.contains { component in
      let source: MetalVideoSource
      switch component {
      case .cameraInput(let camera): source = camera.source
      case .directScreen(let screen): source = screen.source
      default: return false
      }
      guard case .nv12Textures(let buffer, _, _, _, _, _) = source,
        let input = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
      else { return false }
      return IOSurfaceGetID(input) == id
    }
  }

  enum RenderPlan: Equatable {
    case composite
    case screens
    case region(SIMD4<UInt32>)
  }

  private var canvasBounds: SIMD4<UInt32> {
    [0, 0, UInt32(configuration.width), UInt32(configuration.height)]
  }

  func renderPlan(for components: [MetalVideoComponentCommand]) -> RenderPlan {
    renderOptions(for: components, pooled: true).plan
  }

  /// Only pooled destinations are guaranteed independent of every source.
  private func pooledPlan(for components: [MetalVideoComponentCommand]) -> RenderPlan {
    guard outputPixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      configuration.width.isMultiple(of: 2), configuration.height.isMultiple(of: 2)
    else { return .composite }
    guard let first = components.first else { return .screens }
    guard case .directScreen(let bottom) = first else { return .composite }

    let bounds = canvasBounds
    var origin = bounds.highHalf
    var end = SIMD2<UInt32>.zero
    for component in components {
      let rect = component.destinationRect
      guard rect.x < rect.z, rect.y < rect.w, rect.z <= bounds.z, rect.w <= bounds.w else {
        return .composite
      }
      if case .directScreen = component { continue }
      origin = pointwiseMin(origin, rect.lowHalf)
      end = pointwiseMax(end, rect.highHalf)
    }
    guard end != .zero else { return .screens }
    // The first Direct layer supplies every pixel in the scissor, including
    // transparent gaps between overlays. Expand to complete 2x2 chroma blocks.
    guard bottom.destinationRect == bounds else { return .composite }
    origin &= SIMD2(repeating: ~UInt32(1))
    end = (end &+ 1) & SIMD2(repeating: ~UInt32(1))
    let area = Int(end.x - origin.x) * Int(end.y - origin.y)
    // Copying the planes first has a fixed cost. Keep the scissored path for
    // small overlays, where it saved time in the Release sweep in docs/testing.md.
    guard area <= configuration.width * configuration.height / 4 else { return .composite }
    return .region(SIMD4(lowHalf: origin, highHalf: end))
  }

  private func floatingPointCanvas() throws -> MTLTexture {
    if let canvas { return canvas }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba16Float, width: configuration.width, height: configuration.height,
      mipmapped: false)
    descriptor.usage = [.renderTarget, .shaderRead]
    descriptor.storageMode = .private
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw VideoCompositorError.textureCreationFailed
    }
    canvas = texture
    return texture
  }

  /// Draws the frame in a new command buffer and waits for it. Call with `lock` held.
  private func submit(
    failureOf: (MTLCommandBuffer) -> CommandBufferFailure?,
    encode: (MTLCommandBuffer) throws -> Void
  ) throws {
    do {
      let attempts = try InterruptedCommandBufferRetry.run {
        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
          throw VideoCompositorError.commandBufferCreationFailed
        }
        try encode(commandBuffer)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let failure = failureOf(commandBuffer) {
          let nsError = failure.underlyingError as NSError?
          Self.logger.error(
            "Command buffer failed status=\(commandBuffer.status.rawValue, privacy: .public) errorDomain=\(nsError?.domain ?? "nil", privacy: .private) errorCode=\(nsError?.code ?? 0, privacy: .public)"
          )
          throw failure
        }
      }
      if attempts > 1 {
        Self.logger.notice(
          "Command buffer recovered attempts=\(attempts, privacy: .public) width=\(self.configuration.width, privacy: .public) height=\(self.configuration.height, privacy: .public)"
        )
      }
    } catch is CommandBufferFailure {
      throw VideoCompositorError.renderFailed
    }
  }

  private func dispatch(
    _ size: MTLSize, pipeline: MTLComputePipelineState, encoder: MTLComputeCommandEncoder
  ) {
    let width = pipeline.threadExecutionWidth
    encoder.dispatchThreads(
      size,
      threadsPerThreadgroup: MTLSize(
        width: width, height: max(1, pipeline.maxTotalThreadsPerThreadgroup / width), depth: 1))
  }

  private func encodeScreens(
    _ components: [MetalVideoComponentCommand], output: NV12PlaneTextures,
    commandBuffer: MTLCommandBuffer
  ) throws {
    // Start at the last opaque screen that covers the output, or clear any gaps.
    let bounds = canvasBounds
    let base = components.lastIndex {
      if case .directScreen(let screen) = $0 { return screen.destinationRect == bounds }
      return false
    }
    if base == nil {
      guard let clear = commandBuffer.makeComputeCommandEncoder() else {
        throw VideoCompositorError.commandEncoderCreationFailed
      }
      clear.setComputePipelineState(clearScreenPipeline)
      clear.setTexture(output.luma, index: 0)
      clear.setTexture(output.chroma, index: 1)
      // The first blit replaces whole chroma blocks. Leave those blocks untouched,
      // particularly when a small translation only exposes a narrow border.
      var covered = components.first?.destinationRect ?? .zero
      clear.setBytes(&covered, length: MemoryLayout.size(ofValue: covered), index: 0)
      dispatch(
        MTLSize(width: output.chroma.width, height: output.chroma.height, depth: 1),
        pipeline: clearScreenPipeline, encoder: clear)
      clear.endEncoding()
    }
    guard !components.isEmpty else { return }
    guard let blit = commandBuffer.makeBlitCommandEncoder() else {
      throw VideoCompositorError.commandEncoderCreationFailed
    }
    defer { blit.endEncoding() }
    for case .directScreen(let screen) in components[(base ?? 0)...] {
      guard case .nv12Textures(_, let y, let uv, _, _, _) = screen.source else { continue }
      let rect = screen.destinationRect
      func copy(_ input: MTLTexture, _ target: MTLTexture, divisor: Int) {
        blit.copy(
          from: input, sourceSlice: 0, sourceLevel: 0,
          sourceOrigin: MTLOrigin(
            x: Int(screen.sourceOrigin.x) / divisor, y: Int(screen.sourceOrigin.y) / divisor, z: 0),
          sourceSize: MTLSize(
            width: Int(rect.z - rect.x) / divisor, height: Int(rect.w - rect.y) / divisor, depth: 1),
          to: target, destinationSlice: 0, destinationLevel: 0,
          destinationOrigin: MTLOrigin(x: Int(rect.x) / divisor, y: Int(rect.y) / divisor, z: 0))
      }
      copy(y, output.luma, divisor: 1)
      copy(uv, output.chroma, divisor: 2)
    }
  }

  private func encodeComposition(
    _ components: [MetalVideoComponentCommand], output: NV12PlaneTextures,
    outputFormat: OSType, plan: RenderPlan, chromaOffset: SIMD2<Float>,
    commandBuffer: MTLCommandBuffer
  ) throws {
    let canvas = try floatingPointCanvas()
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas
    pass.colorAttachments[0].loadAction = plan == .composite ? .clear : .dontCare
    pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
    pass.colorAttachments[0].storeAction = .store
    guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      throw VideoCompositorError.commandEncoderCreationFailed
    }
    var firstBlock = SIMD2<UInt32>.zero
    var blocks = MTLSize(width: output.chroma.width, height: output.chroma.height, depth: 1)
    if case .region(let bounds) = plan {
      // Keep the viewport and all shader coordinates in the original Canvas space.
      let width = Int(bounds.z - bounds.x)
      let height = Int(bounds.w - bounds.y)
      renderEncoder.setScissorRect(
        MTLScissorRect(x: Int(bounds.x), y: Int(bounds.y), width: width, height: height))
      firstBlock = bounds.lowHalf / 2
      blocks = MTLSize(width: width / 2, height: height / 2, depth: 1)
    }
    do {
      for component in components {
        try encode(component, into: renderEncoder, chromaOffset: chromaOffset)
      }
      renderEncoder.endEncoding()
    } catch {
      renderEncoder.endEncoding()
      throw error
    }

    guard let packEncoder = commandBuffer.makeComputeCommandEncoder() else {
      throw VideoCompositorError.commandEncoderCreationFailed
    }
    var videoRange: UInt32 =
      outputFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 1 : 0
    packEncoder.setComputePipelineState(packPipeline)
    packEncoder.setTexture(canvas, index: 0)
    packEncoder.setTexture(output.luma, index: 1)
    packEncoder.setTexture(output.chroma, index: 2)
    packEncoder.setBytes(&videoRange, length: MemoryLayout<UInt32>.stride, index: 0)
    packEncoder.setBytes(&firstBlock, length: MemoryLayout.size(ofValue: firstBlock), index: 1)
    dispatch(blocks, pipeline: packPipeline, encoder: packEncoder)
    packEncoder.endEncoding()
    try encodeDirectCameraChroma(
      components, output: output, videoRange: videoRange, chromaOffset: chromaOffset,
      commandBuffer: commandBuffer)
  }

  private static func failure(of commandBuffer: MTLCommandBuffer) -> CommandBufferFailure? {
    guard commandBuffer.status == .error else { return nil }
    return CommandBufferFailure(underlyingError: commandBuffer.error)
  }

  // MARK: Encoding

  private func encodeDirectCameraChroma(
    _ components: [MetalVideoComponentCommand], output: NV12PlaneTextures, videoRange: UInt32,
    chromaOffset: SIMD2<Float>,
    commandBuffer: MTLCommandBuffer
  ) throws {
    let candidates = components.enumerated().compactMap {
      index, command -> (Int, MTLTexture, CameraUniforms)? in
      guard
        case .cameraInput(let camera) = command,
        case .nv12Textures(let buffer, _, let chroma, nil, _, _) = camera.source,
        Self.usesCenteredChroma(buffer)
      else { return nil }
      return (
        index, chroma,
        Self.cameraUniforms(camera, buffer: buffer, outputOffset: chromaOffset)
      )
    }
    guard !candidates.isEmpty else { return }

    let rects = components.map(\.destinationRect)
    let boundsBuffer = rects.withUnsafeBytes { bytes in
      device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count)
    }
    guard let boundsBuffer else { throw VideoCompositorError.textureCreationFailed }
    guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
      throw VideoCompositorError.commandEncoderCreationFailed
    }
    encoder.setComputePipelineState(directCameraChromaPipeline)
    encoder.setTexture(output.chroma, index: 1)
    encoder.setBuffer(boundsBuffer, offset: 0, index: 1)
    let threadWidth = directCameraChromaPipeline.threadExecutionWidth
    let group = MTLSize(
      width: threadWidth,
      height: min(8, directCameraChromaPipeline.maxTotalThreadsPerThreadgroup / threadWidth),
      depth: 1)
    for (index, chroma, cameraUniforms) in candidates {
      let rect = rects[index]
      let x0 = (Int(rect.x) + 1) / 2
      let y0 = (Int(rect.y) + 1) / 2
      let x1 = min(Int(rect.z), configuration.width) / 2
      let y1 = min(Int(rect.w), configuration.height) / 2
      guard x1 > x0, y1 > y0 else { continue }
      var uniforms = DirectChromaUniforms(
        camera: cameraUniforms, firstBlock: SIMD2(UInt32(x0), UInt32(y0)),
        layerIndex: UInt32(index), layerCount: UInt32(components.count),
        outputVideoRange: videoRange)
      encoder.setTexture(chroma, index: 0)
      encoder.setBytes(&uniforms, length: MemoryLayout<DirectChromaUniforms>.stride, index: 0)
      encoder.dispatchThreads(
        MTLSize(width: x1 - x0, height: y1 - y0, depth: 1), threadsPerThreadgroup: group)
    }
    encoder.endEncoding()
  }

  // Untagged inputs follow the existing normalized texture coordinate convention.
  // Keep the blended pack result when explicit metadata describes a different grid.
  private static func usesCenteredChroma(_ buffer: CVPixelBuffer) -> Bool {
    for key in [
      kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey,
    ] {
      if let value = CVBufferCopyAttachment(buffer, key, nil),
        !CFEqual(value, kCVImageBufferChromaLocation_Center)
      {
        return false
      }
    }
    return true
  }

  private func encode(
    _ component: MetalVideoComponentCommand, into encoder: MTLRenderCommandEncoder,
    chromaOffset: SIMD2<Float>
  ) throws {
    switch component {
    case .solidColor(let component):
      var color = Self.yCbCr(component.color, alpha: component.color.w * component.opacity)
      draw(component.destinationRect, pipeline: solidColorPipeline, encoder: encoder) {
        encoder.setFragmentBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
      }
    case .linearGradient(let component):
      var uniforms = GradientUniforms(
        color0: Self.yCbCr(component.startColor, alpha: component.startColor.w),
        color1: Self.yCbCr(component.endColor, alpha: component.endColor.w),
        geometry: SIMD4<Float>(lowHalf: component.start, highHalf: component.end - component.start))
      drawGradient(component.destinationRect, linearGradientPipeline, &uniforms, encoder)
    case .radialGradient(let component):
      var uniforms = GradientUniforms(
        color0: Self.yCbCr(
          component.innerColor, alpha: component.innerColor.w * component.opacity),
        color1: Self.yCbCr(
          component.outerColor, alpha: component.outerColor.w * component.opacity),
        geometry: SIMD4<Float>(
          lowHalf: component.center,
          highHalf: SIMD2<Float>(component.innerRadius, component.outerRadius)))
      drawGradient(component.destinationRect, radialGradientPipeline, &uniforms, encoder)
    case .conicGradient(let component):
      var uniforms = GradientUniforms(
        color0: Self.yCbCr(
          component.startColor, alpha: component.startColor.w * component.opacity),
        color1: Self.yCbCr(component.endColor, alpha: component.endColor.w * component.opacity),
        geometry: SIMD4<Float>(
          lowHalf: component.center, highHalf: SIMD2<Float>(component.startAngleRadians, 0)))
      drawGradient(component.destinationRect, conicGradientPipeline, &uniforms, encoder)
    case .cameraInput(let component):
      try encodeCamera(component, into: encoder, chromaOffset: chromaOffset)
    case .directScreen(let component):
      guard case .nv12Textures(let buffer, let luma, let chroma, _, _, _) = component.source else {
        return
      }
      let rect = component.destinationRect
      var sampling = SIMD4<Float>(
        lowHalf: (chromaOffset - ChromaGrid(buffer).offset) * 0.5,
        highHalf: SIMD2<Float>(rect.highHalf &- rect.lowHalf) * 0.5)
      var origins = SIMD4<UInt32>(lowHalf: component.sourceOrigin, highHalf: rect.lowHalf)
      draw(rect, pipeline: directScreenPipeline, encoder: encoder) {
        encoder.setFragmentBytes(&origins, length: MemoryLayout<SIMD4<UInt32>>.stride, index: 0)
        encoder.setFragmentBytes(&sampling, length: MemoryLayout.size(ofValue: sampling), index: 1)
        encoder.setFragmentTexture(luma, index: 0)
        encoder.setFragmentTexture(chroma, index: 1)
      }
    case .retainedTexture(let component):
      try encodeRetainedTexture(component, into: encoder)
    case .testPattern(let component):
      var timeSeconds = component.timeSeconds
      draw(component.destinationRect, pipeline: testPatternPipeline, encoder: encoder) {
        encoder.setFragmentBytes(&timeSeconds, length: MemoryLayout<Float>.stride, index: 0)
      }
    }
  }

  private func encodeCamera(
    _ component: CameraInputComponent, into encoder: MTLRenderCommandEncoder,
    chromaOffset: SIMD2<Float>
  ) throws {
    guard
      case .nv12Textures(
        let pixelBuffer, let lumaTexture, let chromaTexture, let alphaTexture, let alphaMaskKind, _) =
        component.source
    else { return }
    let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
    guard Self.isSupportedOutputFormat(pixelFormat) else {
      throw VideoCompositorError.unsupportedPixelBufferFormat(pixelFormat)
    }
    // The source's plane views are sampled directly, so a frame drawn by several Programs is
    // viewed as textures once rather than once per compositor.
    guard lumaTexture.pixelFormat == .r8Unorm, chromaTexture.pixelFormat == .rg8Unorm else {
      Self.logger.error(
        "Camera plane textures are not normalized lumaFormat=\(lumaTexture.pixelFormat.rawValue, privacy: .public) chromaFormat=\(chromaTexture.pixelFormat.rawValue, privacy: .public)"
      )
      throw VideoCompositorError.invalidConfiguration
    }
    let alphaKind: CameraAlphaKind =
      switch (alphaTexture, alphaMaskKind) {
      case (.some, .oneComponent8): .oneComponent8
      case (.some, .foregroundShare): .foregroundShare
      default: .none
      }
    guard let pipeline = cameraPipelines[alphaKind] else {
      throw VideoCompositorError.invalidConfiguration
    }
    var uniforms = Self.cameraUniforms(component, buffer: pixelBuffer, outputOffset: chromaOffset)
    draw(component.destinationRect, pipeline: pipeline, encoder: encoder) {
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout<CameraUniforms>.stride, index: 0)
      encoder.setFragmentTexture(lumaTexture, index: 0)
      encoder.setFragmentTexture(chromaTexture, index: 1)
      switch alphaKind {
      case .none: break
      case .oneComponent8: encoder.setFragmentTexture(alphaTexture, index: 2)
      case .foregroundShare: encoder.setFragmentTexture(alphaTexture, index: 3)
      }
    }
  }

  private static func cameraUniforms(
    _ component: CameraInputComponent, buffer: CVPixelBuffer, outputOffset: SIMD2<Float>
  ) -> CameraUniforms {
    let videoRange =
      switch component.colorRangeOverride {
      case .unspecified:
        CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      case .videoRange: true
      case .fullRange: false
      }
    var uniforms = CameraUniforms(
      sourceOrigin: SIMD2<Float>(component.sourceRect.x, component.sourceRect.y),
      sourceScale: SIMD2<Float>(component.sourceRect.z, component.sourceRect.w),
      videoRange: videoRange ? 1 : 0)
    // Map half-pixel offsets through the crop and scale. Keep luma and mask
    // coordinates unchanged and preserve the coverage of every blended pixel.
    let rect = component.destinationRect
    if outputOffset != .zero, rect.z > rect.x, rect.w > rect.y {
      let extent = SIMD2(Float(rect.z - rect.x), Float(rect.w - rect.y))
      uniforms.chromaOffset = outputOffset * uniforms.sourceScale / extent
    }
    // When a Direct screen moves the output grid, a camera on that same
    // grid must cancel the offset just as a sampled screen does.
    if outputOffset != .zero || component.source.contentKind == .screenCapture {
      let size = SIMD2(Float(CVPixelBufferGetWidth(buffer)), Float(CVPixelBufferGetHeight(buffer)))
      let sourceOffset = ChromaGrid(buffer).offset
      uniforms.chromaOffset -= sourceOffset / size
      if component.source.contentKind == .screenCapture, component.sourceRect != SIMD4(0, 0, 1, 1) {
        uniforms.lumaBounds = sampleBounds(component.sourceRect, size: size, offset: .zero)
        uniforms.chromaBounds = sampleBounds(
          component.sourceRect, size: size / 2, offset: sourceOffset / 2)
      }
    }
    return uniforms
  }

  /// Keep the bilinear footprint inside the visible screen. A crop narrower
  /// than one sample can contain no center, so use its nearest texel.
  private static func sampleBounds(
    _ crop: SIMD4<Float>, size: SIMD2<Float>, offset: SIMD2<Float>
  ) -> SIMD4<Float> {
    // A mirrored layer reverses the UVs, but its sampling bounds stay ordered.
    let origin = crop.lowHalf * size - offset
    let opposite = (crop.lowHalf + crop.highHalf) * size - offset
    let start = pointwiseMin(origin, opposite)
    let end = pointwiseMax(origin, opposite)
    // The saved insets and the addition that reconstructs a flipped UV
    // endpoint can each move a boundary past a texel center. Allow two
    // units in the last place at UV 1, in this plane's texel coordinates.
    let tolerance = size * (2 * Float.ulpOfOne)
    var first = (start - 0.5 - tolerance).rounded(.up)
    var last = (end - 0.5 - tolerance).rounded(.up) - 1
    let empty = first .> last
    let nearest = ((start + end) * 0.5 + tolerance).rounded(.down)
    first.replace(with: nearest, where: empty)
    last.replace(with: nearest, where: empty)
    return SIMD4(lowHalf: (first + 0.5) / size, highHalf: (last + 0.5) / size)
  }

  private func encodeRetainedTexture(
    _ component: RetainedTextureComponent, into encoder: MTLRenderCommandEncoder
  ) throws {
    guard component.colorTexture.pixelFormat == .b5g6r5Unorm,
      component.colorTexture.textureType == .type2D,
      component.colorTexture.sampleCount == 1,
      Self.supportsShaderRead(component.colorTexture),
      component.colorTexture.device.registryID == device.registryID
    else {
      throw VideoCompositorError.invalidConfiguration
    }
    if let alphaTexture = component.alphaTexture {
      guard alphaTexture.pixelFormat == .r8Unorm,
        alphaTexture.textureType == .type2D,
        alphaTexture.sampleCount == 1,
        Self.supportsShaderRead(alphaTexture),
        alphaTexture.width == component.colorTexture.width,
        alphaTexture.height == component.colorTexture.height,
        alphaTexture.device.registryID == device.registryID
      else {
        throw VideoCompositorError.invalidConfiguration
      }
    }
    let bounds = component.destinationRect
    let source = component.sourceRect
    guard bounds.x <= bounds.z,
      bounds.y <= bounds.w,
      Int(bounds.z) <= configuration.width,
      Int(bounds.w) <= configuration.height,
      [source.x, source.y, source.z, source.w].allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 })
    else {
      throw VideoCompositorError.invalidConfiguration
    }
    var uniforms = RetainedUniforms(
      sourceOrigin: SIMD2<Float>(source.x, source.y),
      sourceScale: SIMD2<Float>(source.z - source.x, source.w - source.y))
    let pipeline =
      component.alphaTexture == nil ? retainedTexturePipeline : retainedTextureAlphaPipeline
    draw(bounds, pipeline: pipeline, encoder: encoder) {
      encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RetainedUniforms>.stride, index: 0)
      encoder.setFragmentTexture(component.colorTexture, index: 0)
      if let alphaTexture = component.alphaTexture {
        encoder.setFragmentTexture(alphaTexture, index: 1)
      }
    }
  }

  private func drawGradient(
    _ rect: SIMD4<UInt32>, _ pipeline: MTLRenderPipelineState, _ uniforms: inout GradientUniforms,
    _ encoder: MTLRenderCommandEncoder
  ) {
    withUnsafeBytes(of: &uniforms) { bytes in
      draw(rect, pipeline: pipeline, encoder: encoder) {
        encoder.setFragmentBytes(bytes.baseAddress!, length: bytes.count, index: 0)
      }
    }
  }

  /// Draws one quad over `rect`, clipped to the canvas; empty rectangles draw nothing.
  private func draw(
    _ rect: SIMD4<UInt32>, pipeline: MTLRenderPipelineState, encoder: MTLRenderCommandEncoder,
    bind: () -> Void
  ) {
    guard rect.z > rect.x, rect.w > rect.y else { return }
    var quad = QuadUniforms(
      destinationRect: SIMD4<Float>(rect),
      canvasSize: SIMD2<Float>(Float(configuration.width), Float(configuration.height)))
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBytes(&quad, length: MemoryLayout<QuadUniforms>.stride, index: 0)
    bind()
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  // MARK: Helpers

  /// Gamma-domain BT.709 Y′CbCr with Cb and Cr centered on zero.
  private static func yCbCr(_ rgba: SIMD4<Float>, alpha: Float) -> SIMD4<Float> {
    let rgb = simd_clamp(SIMD3<Float>(rgba.x, rgba.y, rgba.z), .zero, .one)
    let y = rgb.x * 0.2126 + rgb.y * 0.7152 + rgb.z * 0.0722
    return SIMD4<Float>(y, (rgb.z - y) / 1.8556, (rgb.x - y) / 1.5748, alpha)
  }

  private static var bt709Attachments: CFDictionary {
    [
      kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
      kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
      kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
    ] as CFDictionary
  }

  private static func isSupportedOutputFormat(_ format: OSType) -> Bool {
    format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
  }

  private static func supportsShaderRead(_ texture: MTLTexture) -> Bool {
    texture.usage == .unknown || texture.usage.contains(.shaderRead)
  }
}

extension MetalVideoComponentCommand {
  fileprivate var destinationRect: SIMD4<UInt32> {
    switch self {
    case .solidColor(let layer): layer.destinationRect
    case .linearGradient(let layer): layer.destinationRect
    case .radialGradient(let layer): layer.destinationRect
    case .conicGradient(let layer): layer.destinationRect
    case .cameraInput(let layer): layer.destinationRect
    case .directScreen(let layer): layer.destinationRect
    case .retainedTexture(let layer): layer.destinationRect
    case .testPattern(let layer): layer.destinationRect
    }
  }
}

private final class CanvasVideoCompositorBundleToken: NSObject {}
