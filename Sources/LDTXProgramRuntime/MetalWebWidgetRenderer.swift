// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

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
/// mask, and the other paintings (dashed and uneven borders, shadows, gradients, blurred fills,
/// waves and polygons) as textures that Core Graphics paints and `WebWidgetPainter` caches. A line drawn pixel for pixel is drawn glyph by glyph from the glyph atlas, one instanced
/// draw per line; other lines, and lines with color glyphs, are cached CoreText line textures.
/// An image that has not loaded yet is skipped; its fetch never holds up the frame. A list equal
/// to the last frame's returns the last output. Each output remembers the frame it holds, and a
/// list whose items differ from that frame's in places covering at most half the target draws
/// only the rectangle they covered or cover, over what the output holds. The
/// last draw of the same pass splits the canvas into straight RGB565 color and R8 alpha, so the
/// canvas stays in tile memory and is stored only for a renderer that keeps it. Output textures
/// rotate through a pool of three, and one is reused only once nothing else references it.
/// Confined to one serial queue.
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
  let painter: WebWidgetPainter
  /// Whether the canvas is stored after each frame, for tests that read it back.
  private let keepsCanvas: Bool
  /// The premultiplied RGBA8 canvas of the last frame, kept only when `keepsCanvas` is set;
  /// otherwise a memoryless render target.
  private(set) var canvas: MTLTexture?
  /// An output texture and the frame it holds, if it holds a whole frame.
  private struct Slot {
    var output: ClockOverlayTexture
    var frame: Frame?
  }
  private var outputs: [Slot] = []
  /// What a frame was drawn from, with each item's extent in target pixels.
  private struct Frame {
    var list: WebWidgetDisplayList
    var width: Int
    var height: Int
    var scale: Float
    var extents: [Extent]
  }

  /// A rectangle in target pixels, from (`minX`, `minY`) to (`maxX`, `maxY`). Empty if either
  /// side is not positive.
  struct Extent: Equatable {
    var minX: Float
    var minY: Float
    var maxX: Float
    var maxY: Float

    static let empty = Extent(minX: .infinity, minY: .infinity, maxX: -.infinity, maxY: -.infinity)

    var isEmpty: Bool { !(minX < maxX && minY < maxY) }

    func union(_ other: Extent) -> Extent {
      Extent(
        minX: min(minX, other.minX), minY: min(minY, other.minY), maxX: max(maxX, other.maxX),
        maxY: max(maxY, other.maxY))
    }

    func intersects(_ other: Extent) -> Bool {
      !isEmpty && !other.isEmpty && minX < other.maxX && other.minX < maxX && minY < other.maxY
        && other.minY < maxY
    }
  }

  /// Whether a frame that changes only part of the frame its output holds draws only that part.
  private let rendersDamage: Bool
  /// The last frame drawn and its output, kept while every image it draws was loaded.
  private var last: (frame: Frame, output: ClockOverlayTexture)?
  /// The part of the target that the last render drew, or nil if it drew all of it, for tests.
  private(set) var lastDamage: MTLScissorRect?

  init(
    device: MTLDevice, imageLimits: WebWidgetImageCache.Limits = .init(),
    usesGlyphAtlas: Bool = true, keepsCanvas: Bool = false, rendersDamage: Bool = true
  ) throws {
    self.keepsCanvas = keepsCanvas
    // A kept canvas is read whole, so a renderer that keeps it draws every frame in full.
    self.rendersDamage = rendersDamage && !keepsCanvas
    guard let commandQueue = device.makeCommandQueue() else {
      throw MetalWebWidgetRendererError.commandQueueCreationFailed
    }
    self.device = device
    self.commandQueue = commandQueue
    text = WebWidgetTextRasterizer(device: device, usesAtlas: usesGlyphAtlas)
    images = WebWidgetImageCache(device: device, limits: imageLimits)
    painter = WebWidgetPainter(device: device)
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

  /// Draws `list` for a viewport of `width` × `height` CSS pixels at `scale` target pixels per CSS
  /// pixel. Returns nil when every output texture is still referenced; the caller keeps showing
  /// the previous texture.
  func render(
    _ list: WebWidgetDisplayList, width: Int, height: Int, scale: Float
  ) throws -> ClockOverlayTexture? {
    // A frame drawn from the same list at the same size, with every image already drawn, has
    // the same pixels, so the last output is returned again. Kept outputs are never reused for
    // another frame while they are kept.
    if let last, last.frame.width == width, last.frame.height == height,
      last.frame.scale == scale, Self.isEqual(last.frame.list, list)
    {
      return last.output
    }
    last = nil
    lastDamage = nil
    let targetWidth = max(Int((Float(width) * scale).rounded()), 1)
    let targetHeight = max(Int((Float(height) * scale).rounded()), 1)
    guard let (output, held) = try reusableOutput(width: targetWidth, height: targetHeight) else {
      return nil
    }

    // The output reused holds an older frame. If the list differs from that frame's in a few
    // places, only the part of the target that those items covered or cover now is drawn, over
    // what the output holds.
    var damage: MTLScissorRect?
    var extents: [Extent] = []
    if rendersDamage, let held, held.width == width, held.height == height, held.scale == scale,
      held.list.canvasColor == list.canvasColor, held.list.items.count == list.items.count
    {
      extents = held.extents
      var changed = Extent.empty
      let limit = Float(targetWidth * targetHeight) / 2
      var small = true
      // Once the changes cover more than half the target, the frame is drawn in full.
      for index in list.items.indices where !Self.isSameItem(at: index, held.list, list) {
        changed = changed.union(extents[index])
        extents[index] = extent(of: list.items[index], in: list, scale: scale)
        changed = changed.union(extents[index])
        if (min(changed.maxX, Float(targetWidth)) - max(changed.minX, 0))
          * (min(changed.maxY, Float(targetHeight)) - max(changed.minY, 0)) > limit
        {
          small = false
          break
        }
      }
      // Clamped before the conversion: an empty extent, and the extent of an item whose
      // transform is not finite, are infinite.
      func clamped(_ value: Float, _ limit: Int) -> Float { min(max(value, 0), Float(limit)) }
      let minX = Int(clamped(changed.minX, targetWidth).rounded(.down))
      let minY = Int(clamped(changed.minY, targetHeight).rounded(.down))
      let maxX = Int(clamped(changed.maxX, targetWidth).rounded(.up))
      let maxY = Int(clamped(changed.maxY, targetHeight).rounded(.up))
      if small, changed.isEmpty || minX >= maxX || minY >= maxY {
        // Only bytes that draw nothing differ, such as a box's padding.
        let frame = Frame(
          list: list, width: width, height: height, scale: scale, extents: extents)
        hold(frame, in: output)
        last = (frame, output)
        return output
      }
      if small, (maxX - minX) * (maxY - minY) * 2 <= targetWidth * targetHeight {
        damage = MTLScissorRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
      }
    }

    let canvas = try canvasTexture(width: targetWidth, height: targetHeight)
    guard let commandBuffer = commandQueue.makeCommandBuffer() else {
      throw MetalWebWidgetRendererError.commandEncodingFailed
    }

    let background = WebWidgetColor(rgba: list.canvasColor)
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = keepsCanvas ? .store : .dontCare
    for (index, texture) in [(1, output.colorTexture), (2, output.alphaTexture)] {
      pass.colorAttachments[index].texture = texture
      pass.colorAttachments[index].loadAction = damage == nil ? .dontCare : .load
      pass.colorAttachments[index].storeAction = .store
    }
    pass.colorAttachments[0].clearColor = MTLClearColor(
      red: Double(background.red), green: Double(background.green),
      blue: Double(background.blue), alpha: Double(background.alpha))
    guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
      throw MetalWebWidgetRendererError.commandEncodingFailed
    }
    var drewEveryImage = true
    if let damage {
      encoder.setScissorRect(damage)
      let area = Extent(
        minX: Float(damage.x), minY: Float(damage.y), maxX: Float(damage.x + damage.width),
        maxY: Float(damage.y + damage.height))
      if !list.items.isEmpty {
        drewEveryImage = try encodeItems(
          list, encoder: encoder, scale: scale, targetWidth, targetHeight,
          included: extents.map { $0.intersects(area) }, extents: &extents)
      }
    } else if !list.items.isEmpty {
      extents = Array(repeating: .empty, count: list.items.count)
      drewEveryImage = try encodeItems(
        list, encoder: encoder, scale: scale, targetWidth, targetHeight, included: nil,
        extents: &extents)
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
    lastDamage = damage
    // An image that was still loading would draw differently from the same list, and the next
    // render is what asks for it again. Outside the damage, every image was drawn before.
    if drewEveryImage {
      let frame = Frame(list: list, width: width, height: height, scale: scale, extents: extents)
      hold(frame, in: output)
      last = (frame, output)
    }
    return output
  }

  /// Records that `output` holds `frame`.
  private func hold(_ frame: Frame, in output: ClockOverlayTexture) {
    if let index = outputs.firstIndex(where: { $0.output === output }) {
      outputs[index].frame = frame
    }
  }

  /// Whether item `index` draws the same in `a` as in `b`: the same bytes apart from its string
  /// and glyph indices, the same strings and the same glyphs.
  static func isSameItem(
    at index: Int, _ a: WebWidgetDisplayList, _ b: WebWidgetDisplayList
  ) -> Bool {
    var x = a.items[index]
    var y = b.items[index]
    if x.kind == UInt8(LDTXWebWidgetItemKindPaint.rawValue),
      y.kind == UInt8(LDTXWebWidgetItemKindPaint.rawValue)
    {
      guard a.paints[Int(x.source)] == b.paints[Int(y.source)] else { return false }
      x.source = 0
      y.source = 0
      return memcmp(&x, &y, MemoryLayout<LDTXWebWidgetItem>.size) == 0
    }
    guard a.string(x.source) == b.string(y.source),
      a.string(x.fontFamily) == b.string(y.fontFamily),
      x.glyphCount == y.glyphCount
    else { return false }
    let glyphsEqual = a.glyphs.withUnsafeBufferPointer { g in
      b.glyphs.withUnsafeBufferPointer { h in
        x.glyphCount == 0
          || memcmp(
            g.baseAddress! + Int(x.glyphStart), h.baseAddress! + Int(y.glyphStart),
            Int(x.glyphCount) * MemoryLayout<LDTXWebWidgetGlyph>.stride) == 0
      }
    }
    guard glyphsEqual else { return false }
    x.source = 0
    x.fontFamily = 0
    x.glyphStart = 0
    y.source = 0
    y.fontFamily = 0
    y.glyphStart = 0
    return memcmp(&x, &y, MemoryLayout<LDTXWebWidgetItem>.size) == 0
  }

  /// The target pixels that `rect`, in the item's untransformed CSS pixels, can touch, with a
  /// pixel to spare on each side.
  private static func extent(of rect: SIMD4<Float>, item: LDTXWebWidgetItem, scale: Float)
    -> Extent
  {
    var result = Extent.empty
    for (u, v) in [(Float(0), Float(0)), (1, 0), (0, 1), (1, 1)] {
      let px = rect.x + u * rect.z
      let py = rect.y + v * rect.w
      let x = (item.m.0 * px + item.m.2 * py + item.m.4) * scale
      let y = (item.m.1 * px + item.m.3 * py + item.m.5) * scale
      result = result.union(Extent(minX: x, minY: y, maxX: x, maxY: y))
    }
    guard result.minX.isFinite, result.minY.isFinite, result.maxX.isFinite, result.maxY.isFinite
    else { return Extent(minX: -.infinity, minY: -.infinity, maxX: .infinity, maxY: .infinity) }
    return Extent(
      minX: result.minX - 1, minY: result.minY - 1, maxX: result.maxX + 1, maxY: result.maxY + 1)
  }

  /// The quad the box and image shaders draw for `item`, grown as they grow it for the edge.
  private static func boxExtent(of item: LDTXWebWidgetItem, scale: Float) -> Extent {
    let pixels =
      max(
        (item.m.0 * item.m.0 + item.m.1 * item.m.1).squareRoot(),
        (item.m.2 * item.m.2 + item.m.3 * item.m.3).squareRoot()) * scale
    let margin = 1.5 / max(pixels, 1e-3)
    return extent(
      of: SIMD4(item.x - margin, item.y - margin, item.w + 2 * margin, item.h + 2 * margin),
      item: item, scale: scale)
  }

  private static func lineExtent(
    of line: WebWidgetTextRasterizer.Line, item: LDTXWebWidgetItem, scale: Float
  ) -> Extent {
    // The glyphs' bounds in the item's own pixels, transformed once.
    var low = SIMD2(line.rect.x, line.rect.y)
    var high = low + SIMD2(line.rect.z, line.rect.w)
    for glyph in line.glyphs {
      let origin = SIMD2(glyph.rect.x, glyph.rect.y)
      low = pointwiseMin(low, origin)
      high = pointwiseMax(high, origin + SIMD2(glyph.rect.z, glyph.rect.w))
    }
    let size = high - low
    return extent(of: SIMD4(low.x, low.y, size.x, size.y), item: item, scale: scale)
  }

  /// The texture of an item of kind paint and the rect it covers in the item's space. An item
  /// whose transform only translates and scales uniformly is painted on the target's pixel grid,
  /// so that its texture is drawn texel for pixel.
  private func paint(_ item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float)
    -> (texture: MTLTexture, rect: SIMD4<Float>)?
  {
    let paint = list.paints[Int(item.source)]
    let pixels = Self.pixelScale(of: item) * scale
    let paintScale = WebWidgetPainter.paintScale(for: pixels)
    var phase = SIMD2<Float>.zero
    if item.m.1 == 0, item.m.2 == 0, item.m.0 == item.m.3, item.m.0 > 0, pixels == paintScale {
      let origin = SIMD2(item.m.0 * item.x + item.m.4, item.m.3 * item.y + item.m.5) * scale
      let quantized = (origin * Float(16)).rounded(.toNearestOrAwayFromZero) / Float(16)
      phase = quantized - quantized.rounded(.down)
    }
    guard let painted = painter.painted(paint, scale: paintScale, phase: phase) else { return nil }
    let rect = painted.rect
    return (painted.texture, SIMD4(item.x + rect.x, item.y + rect.y, rect.z, rect.w))
  }

  /// The longer of the item's transformed unit axes.
  private static func pixelScale(of item: LDTXWebWidgetItem) -> Float {
    max(
      (item.m.0 * item.m.0 + item.m.1 * item.m.1).squareRoot(),
      (item.m.2 * item.m.2 + item.m.3 * item.m.3).squareRoot())
  }

  /// What an item of kind paint can draw over: its painting's bounds, with a pixel to spare.
  private static func paintExtent(
    of item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float
  ) -> Extent {
    let bounds = WebWidgetPainter.bounds(of: list.paints[Int(item.source)])
    return extent(
      of: SIMD4(
        item.x + Float(bounds.minX), item.y + Float(bounds.minY), Float(bounds.width),
        Float(bounds.height)), item: item, scale: scale)
  }

  /// What `item` can draw over, in target pixels.
  private func extent(of item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float)
    -> Extent
  {
    switch item.kind {
    case UInt8(LDTXWebWidgetItemKindBox.rawValue), UInt8(LDTXWebWidgetItemKindImage.rawValue):
      return Self.boxExtent(of: item, scale: scale)
    case UInt8(LDTXWebWidgetItemKindText.rawValue):
      guard let line = text.line(for: item, in: list, targetScale: scale) else { return .empty }
      return Self.lineExtent(of: line, item: item, scale: scale)
    case UInt8(LDTXWebWidgetItemKindPaint.rawValue):
      return Self.paintExtent(of: item, in: list, scale: scale)
    default:
      return .empty
    }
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
      && sameBytes(a.glyphs, b.glyphs) && a.strings == b.strings && a.paints == b.paints
  }

  private func encodeItems(
    _ list: WebWidgetDisplayList, encoder: MTLRenderCommandEncoder, scale: Float,
    _ targetWidth: Int, _ targetHeight: Int, included: [Bool]?, extents: inout [Extent]
  ) throws -> Bool {
    var drewEveryImage = true
    let items = list.items
    let colors = items.map { item -> ItemColors in
      if item.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) {
        let fill = WebWidgetColor(rgba: item.fill)
        return ItemColors(
          fill: SIMD4(fill.red, fill.green, fill.blue, fill.alpha), border: .zero)
      }
      guard item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) else {
        return ItemColors(fill: .zero, border: .zero)
      }
      let fill = WebWidgetColor(rgba: item.fill)
      let border = WebWidgetColor(rgba: item.border)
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
    // A frame drawn in full records each item's extent; a frame drawn in part draws only the
    // items marked included, whose extents the caller has.
    for (index, item) in items.enumerated() {
      if let included, !included[index] {
        flushBoxes(upTo: index)
        continue
      }
      switch item.kind {
      case UInt8(LDTXWebWidgetItemKindBox.rawValue):
        if boxStart == nil { boxStart = index }
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
      case UInt8(LDTXWebWidgetItemKindText.rawValue):
        flushBoxes(upTo: index)
        guard let line = text.line(for: item, in: list, targetScale: scale) else { continue }
        if included == nil { extents[index] = Self.lineExtent(of: line, item: item, scale: scale) }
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
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
        guard let source = list.string(item.source) else { continue }
        guard let texture = images.texture(for: source) else {
          drewEveryImage = false
          continue
        }
        encoder.setRenderPipelineState(imagePipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(
          type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1, baseInstance: index)
      case UInt8(LDTXWebWidgetItemKindPaint.rawValue):
        flushBoxes(upTo: index)
        if included == nil {
          extents[index] = Self.paintExtent(of: item, in: list, scale: scale)
        }
        guard let painted = paint(item, in: list, scale: scale) else { continue }
        var quad = Quad(rect: painted.rect, item: UInt32(index))
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setRenderPipelineState(texturePipeline)
        encoder.setFragmentTexture(painted.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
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

  /// An output texture of the given size that nothing outside this renderer references, and the
  /// frame it holds. The texture is marked as holding none until a render records one, so a
  /// failed render leaves no frame recorded for pixels it may have changed.
  private func reusableOutput(width: Int, height: Int) throws -> (ClockOverlayTexture, Frame?)? {
    outputs.removeAll {
      $0.output.colorTexture.width != width || $0.output.colorTexture.height != height
    }
    for index in outputs.indices where isKnownUniquelyReferenced(&outputs[index].output) {
      var slot = outputs.remove(at: index)
      let frame = slot.frame
      slot.frame = nil
      outputs.append(slot)
      return (slot.output, frame)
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
    outputs.append(Slot(output: output))
    return (output, nil)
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
