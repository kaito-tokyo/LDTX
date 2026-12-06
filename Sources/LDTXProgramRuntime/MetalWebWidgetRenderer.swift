// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal
import OSLog

enum MetalWebWidgetRendererError: Error, Equatable {
  case commandQueueCreationFailed
  case shaderLibraryUnavailable
  case shaderFunctionUnavailable
  case textureCreationFailed
  case bufferCreationFailed
  case commandEncodingFailed
  case renderFailed
}

/// Draws a captured display list with Metal and converts it to the overlay boundary.
///
/// Items are drawn in paint order into a premultiplied RGBA8 canvas of the viewport size times
/// the raster scale: boxes as rounded-rectangle distance fields, text composited as Core
/// Graphics composites text over the page, images as cached decoded textures under a rounded
/// mask. A line drawn pixel for pixel is drawn glyph by glyph from the glyph atlas, one instanced
/// draw per line; other lines, and lines with color glyphs, are cached CoreText line textures.
/// An image that has not loaded yet is skipped; its fetch never holds up the frame. The last draw
/// of the same pass splits the canvas into straight RGB565 color and R8 alpha, so the canvas
/// stays in tile memory and is stored only for a renderer that keeps it. Output textures rotate
/// through a pool of three, and one is reused only once nothing else references it. Confined to
/// one serial queue.
// @unchecked Sendable: Only `WebWidgetRenderWorker` uses a renderer, and only on its serial queue.
final class MetalWebWidgetRenderer: @unchecked Sendable {
  private struct Uniforms {
    var scale: Float
    var targetSize: SIMD2<Float>
  }

  private struct ItemColors {
    var fill: SIMD4<Float>
    var border: SIMD4<Float>
  }

  private struct Quad {
    var rect: SIMD4<Float>
    var item: UInt32
  }

  private struct Glyph {
    var rect: SIMD4<Float>
    var texels: SIMD4<Float>
    var item: UInt32
  }

  static let outputPoolSize = 3

  private let device: MTLDevice
  private let commandQueue: MTLCommandQueue
  private let boxPipeline: MTLRenderPipelineState
  private let texturePipeline: MTLRenderPipelineState
  private let textPipeline: MTLRenderPipelineState
  private let glyphPipeline: MTLRenderPipelineState
  private let imagePipeline: MTLRenderPipelineState
  private let splitPipeline: MTLRenderPipelineState
  let text: WebWidgetTextRasterizer
  let images: WebWidgetImageCache
  /// Whether the canvas is stored after each frame, for tests that read it back.
  private let keepsCanvas: Bool
  /// The premultiplied RGBA8 canvas of the last frame, kept only when `keepsCanvas` is set;
  /// otherwise a memoryless render target.
  private(set) var canvas: MTLTexture?
  private var outputs: [ClockOverlayTexture] = []
  /// The last frame drawn and what it was drawn from, kept while every image it draws was loaded.
  private var last:
    (
      list: WebWidgetDisplayList, width: Int, height: Int, scale: Float, output: ClockOverlayTexture
    )?
  private var colorCache: [String: WebWidgetColor] = [:]
  private var unsupportedColorLogged = false

  init(
    device: MTLDevice, imageLimits: WebWidgetImageCache.Limits = .init(),
    usesGlyphAtlas: Bool = true, keepsCanvas: Bool = false
  ) throws {
    self.keepsCanvas = keepsCanvas
    guard let commandQueue = device.makeCommandQueue() else {
      throw MetalWebWidgetRendererError.commandQueueCreationFailed
    }
    self.device = device
    self.commandQueue = commandQueue
    text = WebWidgetTextRasterizer(device: device, usesAtlas: usesGlyphAtlas)
    images = WebWidgetImageCache(device: device, limits: imageLimits)
    let library = try Self.makeShaderLibrary(device: device)
    func function(_ name: String) throws -> MTLFunction {
      guard let function = library.makeFunction(name: name) else {
        throw MetalWebWidgetRendererError.shaderFunctionUnavailable
      }
      return function
    }
    func canvasPipeline(vertex: String, fragment: String) throws -> MTLRenderPipelineState {
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = try function(vertex)
      descriptor.fragmentFunction = try function(fragment)
      Self.addOutputAttachments(to: descriptor)
      let attachment = descriptor.colorAttachments[0]!
      attachment.pixelFormat = .rgba8Unorm
      attachment.isBlendingEnabled = true
      attachment.rgbBlendOperation = .add
      attachment.alphaBlendOperation = .add
      attachment.sourceRGBBlendFactor = .one
      attachment.sourceAlphaBlendFactor = .one
      attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
      attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
      return try device.makeRenderPipelineState(descriptor: descriptor)
    }
    boxPipeline = try canvasPipeline(vertex: "webWidgetBoxVertex", fragment: "webWidgetBoxFragment")
    texturePipeline = try canvasPipeline(
      vertex: "webWidgetQuadVertex", fragment: "webWidgetTextureFragment")
    imagePipeline = try canvasPipeline(
      vertex: "webWidgetBoxVertex", fragment: "webWidgetImageFragment")
    // Text reads the canvas pixel under it and blends in the shader, so blending is off.
    let text = MTLRenderPipelineDescriptor()
    text.vertexFunction = try function("webWidgetQuadVertex")
    text.fragmentFunction = try function("webWidgetTextFragment")
    text.colorAttachments[0].pixelFormat = .rgba8Unorm
    Self.addOutputAttachments(to: text)
    textPipeline = try device.makeRenderPipelineState(descriptor: text)
    text.vertexFunction = try function("webWidgetGlyphVertex")
    text.fragmentFunction = try function("webWidgetGlyphFragment")
    glyphPipeline = try device.makeRenderPipelineState(descriptor: text)
    let split = MTLRenderPipelineDescriptor()
    split.vertexFunction = try function("webWidgetFullScreenVertex")
    split.fragmentFunction = try function("webWidgetSplitFragment")
    split.colorAttachments[0].pixelFormat = .rgba8Unorm
    split.colorAttachments[0].writeMask = []
    split.colorAttachments[1].pixelFormat = .b5g6r5Unorm
    split.colorAttachments[2].pixelFormat = .r8Unorm
    splitPipeline = try device.makeRenderPipelineState(descriptor: split)
  }

  /// Declares the output color and alpha attachments, which share the canvas pass, unwritten.
  private static func addOutputAttachments(to descriptor: MTLRenderPipelineDescriptor) {
    descriptor.colorAttachments[1].pixelFormat = .b5g6r5Unorm
    descriptor.colorAttachments[1].writeMask = []
    descriptor.colorAttachments[2].pixelFormat = .r8Unorm
    descriptor.colorAttachments[2].writeMask = []
  }

  /// The premultiplied color of a CSS color string. Unsupported syntax is transparent and is
  /// logged once per renderer.
  func color(_ css: String?) -> WebWidgetColor {
    guard let css else { return .transparent }
    if let color = colorCache[css] { return color }
    let color: WebWidgetColor
    if let parsed = WebWidgetColor(css: css) {
      color = parsed
    } else {
      color = .transparent
      if !unsupportedColorLogged {
        unsupportedColorLogged = true
        Logger(subsystem: "tokyo.kaito.ldtx", category: "web-widget").info(
          "Web widget color syntax is unsupported and drawn transparent: \(css, privacy: .private)")
      }
    }
    if colorCache.count > 4_096 { colorCache.removeAll() }
    colorCache[css] = color
    return color
  }

  /// Draws `list` for a viewport of `width` × `height` CSS pixels at `scale` target pixels per CSS
  /// pixel. Returns nil when every output texture is still referenced; the caller keeps showing
  /// the previous texture.
  func render(
    _ list: WebWidgetDisplayList, width: Int, height: Int, scale: Float
  ) throws -> ClockOverlayTexture? {
    // A frame drawn from the same list at the same size, with every image already drawn, has
    // the same pixels, so the last output is returned again. Kept outputs are never reused for
    // another frame while they are kept.
    if let last, last.width == width, last.height == height, last.scale == scale,
      Self.isEqual(last.list, list)
    {
      return last.output
    }
    self.last = nil
    let targetWidth = max(Int((Float(width) * scale).rounded()), 1)
    let targetHeight = max(Int((Float(height) * scale).rounded()), 1)
    guard let output = try reusableOutput(width: targetWidth, height: targetHeight) else {
      return nil
    }
    let canvas = try canvasTexture(width: targetWidth, height: targetHeight)
    guard let commandBuffer = commandQueue.makeCommandBuffer() else {
      throw MetalWebWidgetRendererError.commandEncodingFailed
    }

    let background = color(list.canvasColor)
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = keepsCanvas ? .store : .dontCare
    for (index, texture) in [(1, output.colorTexture), (2, output.alphaTexture)] {
      pass.colorAttachments[index].texture = texture
      pass.colorAttachments[index].loadAction = .dontCare
      pass.colorAttachments[index].storeAction = .store
    }
    pass.colorAttachments[0].clearColor = MTLClearColor(
      red: Double(background.red), green: Double(background.green),
      blue: Double(background.blue), alpha: Double(background.alpha))
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      throw MetalWebWidgetRendererError.commandEncodingFailed
    }
    var drewEveryImage = true
    if !list.items.isEmpty {
      drewEveryImage = try encodeItems(
        list, encoder: encoder, scale: scale, targetWidth, targetHeight)
    }
    // The split reads each canvas pixel from the tile, after every item drawn over it.
    encoder.setRenderPipelineState(splitPipeline)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    guard commandBuffer.status == .completed else {
      throw MetalWebWidgetRendererError.renderFailed
    }
    // An image that was still loading would draw differently from the same list, and the next
    // render is what asks for it again.
    if drewEveryImage { last = (list, width, height, scale, output) }
    return output
  }

  /// Whether `a` and `b` draw the same frame: the same bytes of items and glyphs, the same strings
  /// and the same canvas color. Unequal padding or a negative zero only costs a render.
  static func isEqual(_ a: WebWidgetDisplayList, _ b: WebWidgetDisplayList) -> Bool {
    func sameBytes<T>(_ x: [T], _ y: [T]) -> Bool {
      x.count == y.count
        && x.withUnsafeBytes { x in
          y.withUnsafeBytes { y in
            x.count == 0 || memcmp(x.baseAddress!, y.baseAddress!, x.count) == 0
          }
        }
    }
    return a.canvasColor == b.canvasColor && sameBytes(a.items, b.items)
      && sameBytes(a.glyphs, b.glyphs) && a.strings == b.strings
  }

  private func encodeItems(
    _ list: WebWidgetDisplayList, encoder: MTLRenderCommandEncoder, scale: Float,
    _ targetWidth: Int, _ targetHeight: Int
  ) throws -> Bool {
    var drewEveryImage = true
    let items = list.items
    let colors = items.map { item -> ItemColors in
      if item.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) {
        let fill = color(list.string(item.fill))
        return ItemColors(
          fill: SIMD4(fill.red, fill.green, fill.blue, fill.alpha), border: .zero)
      }
      guard item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) else {
        return ItemColors(fill: .zero, border: .zero)
      }
      let fill = color(list.string(item.fill))
      let border = color(list.string(item.border))
      return ItemColors(
        fill: SIMD4(fill.red, fill.green, fill.blue, fill.alpha),
        border: SIMD4(border.red, border.green, border.blue, border.alpha))
    }
    guard
      let itemBuffer = items.withUnsafeBytes({
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
      }),
      let colorBuffer = colors.withUnsafeBytes({
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
      })
    else { throw MetalWebWidgetRendererError.bufferCreationFailed }
    var uniforms = Uniforms(
      scale: scale, targetSize: SIMD2(Float(targetWidth), Float(targetHeight)))
    encoder.setVertexBuffer(itemBuffer, offset: 0, index: 0)
    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
    encoder.setFragmentBuffer(itemBuffer, offset: 0, index: 0)
    encoder.setFragmentBuffer(colorBuffer, offset: 0, index: 1)

    // Consecutive boxes are one instanced draw; each text line is its own draw. Paint order is
    // kept because draws in one pass blend in submission order.
    var boxStart: Int?
    func flushBoxes(upTo end: Int) {
      guard let start = boxStart else { return }
      encoder.setRenderPipelineState(boxPipeline)
      encoder.drawPrimitives(
        type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: end - start,
        baseInstance: start)
      boxStart = nil
    }
    for (index, item) in items.enumerated() {
      switch item.kind {
      case UInt8(LDTXWebWidgetItemKindBox.rawValue):
        if boxStart == nil { boxStart = index }
      case UInt8(LDTXWebWidgetItemKindText.rawValue):
        flushBoxes(upTo: index)
        guard let line = text.line(for: item, in: list, targetScale: scale) else { continue }
        if let atlas = line.atlas, !line.glyphs.isEmpty {
          let glyphs = line.glyphs.map {
            Glyph(rect: $0.rect, texels: $0.texels, item: UInt32(index))
          }
          let length = glyphs.count * MemoryLayout<Glyph>.stride
          if length <= 4_096 {
            glyphs.withUnsafeBytes {
              encoder.setVertexBytes($0.baseAddress!, length: length, index: 2)
            }
          } else {
            guard
              let buffer = glyphs.withUnsafeBytes({
                device.makeBuffer(
                  bytes: $0.baseAddress!, length: length, options: .storageModeShared)
              })
            else { throw MetalWebWidgetRendererError.bufferCreationFailed }
            encoder.setVertexBuffer(buffer, offset: 0, index: 2)
          }
          encoder.setRenderPipelineState(glyphPipeline)
          encoder.setFragmentTexture(atlas, index: 0)
          encoder.drawPrimitives(
            type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: glyphs.count)
          continue
        }
        var quad = Quad(rect: line.rect, item: UInt32(index))
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        for (texture, pipeline) in [(line.color, texturePipeline), (line.coverage, textPipeline)] {
          guard let texture else { continue }
          encoder.setRenderPipelineState(pipeline)
          encoder.setFragmentTexture(texture, index: 0)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
      case UInt8(LDTXWebWidgetItemKindImage.rawValue):
        flushBoxes(upTo: index)
        guard let source = list.string(item.source) else { continue }
        guard let texture = images.texture(for: source) else {
          drewEveryImage = false
          continue
        }
        encoder.setRenderPipelineState(imagePipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(
          type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1, baseInstance: index)
      default:
        flushBoxes(upTo: index)
      }
    }
    flushBoxes(upTo: items.count)
    return drewEveryImage
  }

  private func canvasTexture(width: Int, height: Int) throws -> MTLTexture {
    if let canvas, canvas.width == width, canvas.height == height { return canvas }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = keepsCanvas ? [.renderTarget, .shaderRead] : .renderTarget
    descriptor.storageMode = keepsCanvas ? .private : .memoryless
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw MetalWebWidgetRendererError.textureCreationFailed
    }
    canvas = texture
    return texture
  }

  /// An output texture of the given size that nothing outside this renderer references.
  private func reusableOutput(width: Int, height: Int) throws -> ClockOverlayTexture? {
    outputs.removeAll { $0.colorTexture.width != width || $0.colorTexture.height != height }
    for index in outputs.indices where isKnownUniquelyReferenced(&outputs[index]) {
      let output = outputs.remove(at: index)
      outputs.append(output)
      return output
    }
    guard outputs.count < Self.outputPoolSize else { return nil }
    func texture(_ format: MTLPixelFormat) throws -> MTLTexture {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: format, width: width, height: height, mipmapped: false)
      descriptor.usage = [.renderTarget, .shaderRead]
      descriptor.storageMode = .private
      guard let texture = device.makeTexture(descriptor: descriptor) else {
        throw MetalWebWidgetRendererError.textureCreationFailed
      }
      return texture
    }
    let output = try ClockOverlayTexture(
      colorTexture: texture(.b5g6r5Unorm), alphaTexture: texture(.r8Unorm))
    outputs.append(output)
    return output
  }

  private static func makeShaderLibrary(device: MTLDevice) throws -> MTLLibrary {
    if let library = try? device.makeDefaultLibrary(bundle: ldtxProgramRuntimeBundle),
      library.functionNames.contains("webWidgetBoxVertex")
    {
      return library
    }
    guard
      let sourceURL = ldtxProgramRuntimeBundle.url(
        forResource: "WebWidgetShaders", withExtension: "metal"),
      let source = try? String(contentsOf: sourceURL, encoding: .utf8)
    else { throw MetalWebWidgetRendererError.shaderLibraryUnavailable }
    return try device.makeLibrary(source: source, options: nil)
  }
}
