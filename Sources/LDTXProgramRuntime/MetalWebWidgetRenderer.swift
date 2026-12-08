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
/// An image that has not loaded yet is skipped; its fetch never holds up the frame. A list equal
/// to the last frame's returns the last output. Each output remembers the frame it holds, and a
/// list whose items differ from that frame's in places covering at most half the target draws
/// only the rectangle they covered or cover, over what the output holds. The items of an
/// outermost group are drawn into a layer attachment of the same pass, which is composited over
/// the canvas at the group's opacity after its last item; a nested group's opacity is multiplied
/// into its items. The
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
    /// The top side's border color, and the right, bottom and left sides' (H140).
    var border: SIMD4<Float>
    var right: SIMD4<Float> = .zero
    var bottom: SIMD4<Float> = .zero
    var left: SIMD4<Float> = .zero
  }

  private struct Quad {
    var rect: SIMD4<Float>
    var item: UInt32
    /// 1 when `rect` is in canvas pixels, drawn without the item's transform.
    var untransformed: UInt32 = 0
  }

  private struct Glyph {
    var rect: SIMD4<Float>
    var texels: SIMD4<Float>
    var item: UInt32
  }

  static let outputPoolSize = 3

  private let device: MTLDevice
  private let commandQueue: MTLCommandQueue
  private let boxPipeline: Pipelines
  private let texturePipeline: Pipelines
  private let maskPipeline: Pipelines
  private let textPipeline: Pipelines
  private let glyphPipeline: Pipelines
  private let colorGlyphPipeline: Pipelines
  private let imagePipeline: Pipelines
  private let splitPipeline: MTLRenderPipelineState
  private let groupPipeline: MTLRenderPipelineState
  /// A gradient composited source in, into the group layer (H196).
  private let sourceInPipeline: MTLRenderPipelineState
  /// A gradient composited destination in, its alpha multiplying the group layer (H199).
  private let destinationInPipeline: MTLRenderPipelineState
  /// A pipeline drawing into the canvas, and its variant drawing into the group layer.
  private struct Pipelines {
    var canvas: MTLRenderPipelineState
    var layer: MTLRenderPipelineState
    subscript(_ layered: Bool) -> MTLRenderPipelineState { layered ? layer : canvas }
  }
  /// The transparent layer that an outermost group's items are drawn into (H109).
  private var groupLayer: MTLTexture?
  let text: WebWidgetTextRasterizer
  let images: WebWidgetImageCache
  private let resampler: WebWidgetImageResampler
  let gradients: WebWidgetGradients
  let shadows: WebWidgetShadows
  let paths: WebWidgetPaths
  let cornerMasks: WebWidgetCornerMasks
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
  private var colorCache: [String: WebWidgetColor] = [:]
  private var unsupportedColorLogged = false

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
    resampler = WebWidgetImageResampler(device: device)
    gradients = WebWidgetGradients(device: device)
    shadows = WebWidgetShadows(device: device)
    paths = WebWidgetPaths(device: device)
    cornerMasks = WebWidgetCornerMasks(device: device)
    let library = try Self.makeShaderLibrary(device: device)
    func function(_ name: String, layered: Bool = false) throws -> MTLFunction {
      let constants = MTLFunctionConstantValues()
      var layered = layered
      constants.setConstantValue(&layered, type: .bool, index: 0)
      guard let function = try? library.makeFunction(name: name, constantValues: constants) else {
        throw MetalWebWidgetRendererError.shaderFunctionUnavailable
      }
      return function
    }
    // Each item pipeline writes the canvas or, as its layered variant, only the group layer.
    func pipelines(_ descriptor: MTLRenderPipelineDescriptor, fragment: String) throws
      -> Pipelines
    {
      descriptor.fragmentFunction = try function(fragment)
      let canvas = try device.makeRenderPipelineState(descriptor: descriptor)
      descriptor.fragmentFunction = try function(fragment, layered: true)
      let layer = descriptor.colorAttachments[3]!
      let attachment = descriptor.colorAttachments[0]!
      layer.writeMask = .all
      layer.isBlendingEnabled = attachment.isBlendingEnabled
      layer.rgbBlendOperation = attachment.rgbBlendOperation
      layer.alphaBlendOperation = attachment.alphaBlendOperation
      layer.sourceRGBBlendFactor = attachment.sourceRGBBlendFactor
      layer.sourceAlphaBlendFactor = attachment.sourceAlphaBlendFactor
      layer.destinationRGBBlendFactor = attachment.destinationRGBBlendFactor
      layer.destinationAlphaBlendFactor = attachment.destinationAlphaBlendFactor
      attachment.writeMask = []
      let layered = try device.makeRenderPipelineState(descriptor: descriptor)
      attachment.writeMask = .all
      layer.writeMask = []
      layer.isBlendingEnabled = false
      return Pipelines(canvas: canvas, layer: layered)
    }
    func canvasPipeline(vertex: String, fragment: String) throws -> Pipelines {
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
      return try pipelines(descriptor, fragment: fragment)
    }
    texturePipeline = try canvasPipeline(
      vertex: "webWidgetQuadVertex", fragment: "webWidgetTextureFragment")
    colorGlyphPipeline = try canvasPipeline(
      vertex: "webWidgetGlyphVertex", fragment: "webWidgetColorGlyphFragment")
    // Text reads the canvas pixel under it and blends in the shader, so blending is off.
    let text = MTLRenderPipelineDescriptor()
    text.vertexFunction = try function("webWidgetQuadVertex")
    text.colorAttachments[0].pixelFormat = .rgba8Unorm
    Self.addOutputAttachments(to: text)
    textPipeline = try pipelines(text, fragment: "webWidgetTextFragment")
    // Boxes read the canvas pixel under them too, to composite rounded boxes in 8-bit steps.
    text.vertexFunction = try function("webWidgetBoxVertex")
    boxPipeline = try pipelines(text, fragment: "webWidgetBoxFragment")
    // Images too, to composite them under opacity as layers.
    imagePipeline = try pipelines(text, fragment: "webWidgetImageFragment")
    // An inset shadow's mask fills its color over the canvas pixel under it (H152).
    text.vertexFunction = try function("webWidgetQuadVertex")
    maskPipeline = try pipelines(text, fragment: "webWidgetMaskFragment")
    text.vertexFunction = try function("webWidgetGlyphVertex")
    glyphPipeline = try pipelines(text, fragment: "webWidgetGlyphFragment")
    // A group's layer is composited over the canvas and cleared, wherever it was drawn.
    text.vertexFunction = try function("webWidgetFullScreenVertex")
    text.fragmentFunction = try function("webWidgetGroupFragment")
    text.colorAttachments[3].writeMask = .all
    groupPipeline = try device.makeRenderPipelineState(descriptor: text)
    // A background clipped to text is composited into the layer the text was drawn into, as
    // WebKit composites it source in (H196).
    let sourceIn = MTLRenderPipelineDescriptor()
    sourceIn.vertexFunction = try function("webWidgetQuadVertex")
    sourceIn.fragmentFunction = try function("webWidgetTextureFragment", layered: true)
    Self.addOutputAttachments(to: sourceIn)
    sourceIn.colorAttachments[0].pixelFormat = .rgba8Unorm
    sourceIn.colorAttachments[0].writeMask = []
    let layer = sourceIn.colorAttachments[3]!
    layer.writeMask = .all
    layer.isBlendingEnabled = true
    layer.rgbBlendOperation = .add
    layer.alphaBlendOperation = .add
    layer.sourceRGBBlendFactor = .destinationAlpha
    layer.sourceAlphaBlendFactor = .destinationAlpha
    layer.destinationRGBBlendFactor = .zero
    layer.destinationAlphaBlendFactor = .zero
    sourceInPipeline = try device.makeRenderPipelineState(descriptor: sourceIn)
    // A mask is composited into the layer its element was drawn into destination in, as WebKit
    // applies a mask (H199).
    layer.sourceRGBBlendFactor = .zero
    layer.sourceAlphaBlendFactor = .zero
    layer.destinationRGBBlendFactor = .sourceAlpha
    layer.destinationAlphaBlendFactor = .sourceAlpha
    destinationInPipeline = try device.makeRenderPipelineState(descriptor: sourceIn)
    let split = MTLRenderPipelineDescriptor()
    split.vertexFunction = try function("webWidgetFullScreenVertex")
    split.fragmentFunction = try function("webWidgetSplitFragment")
    split.colorAttachments[0].pixelFormat = .rgba8Unorm
    split.colorAttachments[0].writeMask = []
    split.colorAttachments[1].pixelFormat = .b5g6r5Unorm
    split.colorAttachments[2].pixelFormat = .r8Unorm
    split.colorAttachments[3].pixelFormat = .rgba8Unorm
    split.colorAttachments[3].writeMask = []
    splitPipeline = try device.makeRenderPipelineState(descriptor: split)
  }

  /// Declares the output color and alpha attachments and the group layer, which share the
  /// canvas pass, unwritten.
  private static func addOutputAttachments(to descriptor: MTLRenderPipelineDescriptor) {
    descriptor.colorAttachments[1].pixelFormat = .b5g6r5Unorm
    descriptor.colorAttachments[1].writeMask = []
    descriptor.colorAttachments[2].pixelFormat = .r8Unorm
    descriptor.colorAttachments[2].writeMask = []
    descriptor.colorAttachments[3].pixelFormat = .rgba8Unorm
    descriptor.colorAttachments[3].writeMask = []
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
    let list = skippingInk(of: Self.snappingTextTranslations(of: list, scale: scale), scale: scale)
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
        // A group's change covers its items, whose extents it doesn't keep.
        if list.items[index].kind == UInt8(LDTXWebWidgetItemKindGroup.rawValue) {
          changed = Extent(
            minX: 0, minY: 0, maxX: Float(targetWidth), maxY: Float(targetHeight))
          small = false
          break
        }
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
      let minX = max(Int(changed.minX.rounded(.down)), 0)
      let minY = max(Int(changed.minY.rounded(.down)), 0)
      let maxX = min(Int(changed.maxX.rounded(.up)), targetWidth)
      let maxY = min(Int(changed.maxY.rounded(.up)), targetHeight)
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

    let background = color(list.canvasColor)
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = canvas
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = keepsCanvas ? .store : .dontCare
    for (index, texture) in [(1, output.colorTexture), (2, output.alphaTexture)] {
      pass.colorAttachments[index].texture = texture
      pass.colorAttachments[index].loadAction = damage == nil ? .dontCare : .load
      pass.colorAttachments[index].storeAction = .store
    }
    pass.colorAttachments[3].texture = try groupLayerTexture(
      width: targetWidth, height: targetHeight)
    pass.colorAttachments[3].loadAction = .clear
    pass.colorAttachments[3].storeAction = .dontCare
    pass.colorAttachments[3].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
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
          included: zip(list.items, extents).map {
            $0.kind == UInt8(LDTXWebWidgetItemKindGroup.rawValue) || $1.intersects(area)
          }, extents: &extents)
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
    guard a.string(x.fill) == b.string(y.fill), a.string(x.border) == b.string(y.border),
      a.string(x.source) == b.string(y.source), a.string(x.fontFamily) == b.string(y.fontFamily),
      x.glyphCount == y.glyphCount
    else { return false }
    let glyphsEqual =
      x.kind != UInt8(LDTXWebWidgetItemKindText.rawValue)
      || x.kind != y.kind
      || glyphsMatch(x, y, a, b)
    guard glyphsEqual else { return false }
    x.fill = 0
    x.border = 0
    x.source = 0
    x.fontFamily = 0
    x.glyphStart = 0
    y.fill = 0
    y.border = 0
    y.source = 0
    y.fontFamily = 0
    y.glyphStart = 0
    return memcmp(&x, &y, MemoryLayout<LDTXWebWidgetItem>.size) == 0
  }

  /// Whether text items `x` of `a` and `y` of `b`, with as many glyphs, have the same glyphs. A
  /// group's glyph count is its item count.
  private static func glyphsMatch(
    _ x: LDTXWebWidgetItem, _ y: LDTXWebWidgetItem, _ a: WebWidgetDisplayList,
    _ b: WebWidgetDisplayList
  ) -> Bool {
    a.glyphs.withUnsafeBufferPointer { g in
      b.glyphs.withUnsafeBufferPointer { h in
        x.glyphCount == 0
          || memcmp(
            g.baseAddress! + Int(x.glyphStart), h.baseAddress! + Int(y.glyphStart),
            Int(x.glyphCount) * MemoryLayout<LDTXWebWidgetGlyph>.stride) == 0
      }
    }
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
  /// Whether a box is a plain fill under a rotation or skew, square or rounded, with or without
  /// a border of one color: no clip, opacity or blending, which Core Graphics fills as WebKit
  /// does (H170, H171, H172).
  static func isSolidRotatedBox(_ item: LDTXWebWidgetItem) -> Bool {
    item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) && (item.m.1 != 0 || item.m.2 != 0)
      && (item.borderWidth == 0 || item.mitered == 0)
      && item.opacity >= 1 && item.hasClip == 0 && item.blend == 0
      && item.layered == 0 && item.w > 0 && item.h > 0
  }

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

  private static func shadowExtent(of item: LDTXWebWidgetItem, scale: Float) -> Extent {
    var reach = item
    let rect = WebWidgetShadows.reach(of: item, scale: scale)
    (reach.x, reach.y, reach.w, reach.h) = (rect.x, rect.y, rect.z, rect.w)
    return boxExtent(of: reach, scale: scale)
  }

  private static func lineExtent(
    of line: WebWidgetTextRasterizer.Line, item: LDTXWebWidgetItem, scale: Float
  ) -> Extent {
    // The glyphs' bounds in the item's own pixels, transformed once.
    var low = SIMD2(line.rect.x, line.rect.y)
    var high = low + SIMD2(line.rect.z, line.rect.w)
    for glyph in line.glyphs + line.colorGlyphs {
      let origin = SIMD2(glyph.rect.x, glyph.rect.y)
      low = pointwiseMin(low, origin)
      high = pointwiseMax(high, origin + SIMD2(glyph.rect.z, glyph.rect.w))
    }
    let size = high - low
    // A line rasterized under its transform is already in canvas pixels (H71).
    var drawn = item
    if line.untransformed { drawn.m = (1, 0, 0, 1, 0, 0) }
    return extent(of: SIMD4(low.x, low.y, size.x, size.y), item: drawn, scale: scale)
  }

  /// What `item` can draw over, in target pixels.
  private func extent(of item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float)
    -> Extent
  {
    switch item.kind {
    case UInt8(LDTXWebWidgetItemKindBox.rawValue), UInt8(LDTXWebWidgetItemKindImage.rawValue),
      UInt8(LDTXWebWidgetItemKindGradient.rawValue), UInt8(LDTXWebWidgetItemKindPath.rawValue),
      UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue), UInt8(LDTXWebWidgetItemKindRing.rawValue):
      return Self.boxExtent(of: item, scale: scale)
    case UInt8(LDTXWebWidgetItemKindShadow.rawValue), UInt8(LDTXWebWidgetItemKindBlur.rawValue),
      UInt8(LDTXWebWidgetItemKindWave.rawValue):
      return Self.shadowExtent(of: item, scale: scale)
    case UInt8(LDTXWebWidgetItemKindText.rawValue):
      guard let line = text.line(for: item, in: list, targetScale: scale) else { return .empty }
      return Self.lineExtent(of: line, item: item, scale: scale)
    default:
      return .empty
    }
  }

  /// `list` with each box marked to skip ink cut where the next text item's glyph outlines cross
  /// it, each crossing widened as WebKit skips ink under an underline (H156, H158). The second
  /// line of a double underline, a marked box of the same size right after the first, is cut
  /// where the first is, as WebKit cuts both by the first's crossings (H159).
  func skippingInk(of list: WebWidgetDisplayList, scale: Float) -> WebWidgetDisplayList {
    guard list.items.contains(where: { $0.skipsInk != 0 }) else { return list }
    var items: [LDTXWebWidgetItem] = []
    items.reserveCapacity(list.items.count)
    var index = list.items.startIndex
    while index < list.items.endIndex {
      let item = list.items[index]
      index += 1
      guard item.skipsInk != 0 else {
        items.append(item)
        continue
      }
      var boxes = [item]
      if index < list.items.endIndex {
        let next = list.items[index]
        if next.skipsInk != 0, next.x == item.x, next.w == item.w, next.h == item.h,
          next.m == item.m, next.y > item.y
        {
          boxes.append(next)
          index += 1
        }
      }
      // The dashes of a dotted or dashed underline: marked boxes of one row and height, each
      // starting past the last (H160). The line runs from the first's start to the last's end,
      // which the capture sends at the line's, its dash as long as the first.
      var dash: Float?
      var end = item.x + item.w
      if boxes.count == 1 {
        while index < list.items.endIndex {
          let next = list.items[index]
          guard next.skipsInk != 0, next.y == item.y, next.h == item.h, next.m == item.m,
            next.x > end - 1e-3
          else { break }
          dash = item.w
          end = next.x + next.w
          index += 1
        }
      }
      let width = end - item.x
      let following = list.items[index...]
      // Without a text item or its ink, the line is drawn whole.
      var parts: [(x: Float, w: Float, skipsInk: UInt8)] = [(0, width, 0)]
      if let line = following.first(where: { $0.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) }
      ),
        let ink = text.inkRanges(
          for: line, in: list, top: item.m.5 + item.y, bottom: item.m.5 + item.y + item.h,
          targetScale: scale)
      {
        let start = item.m.4 + item.x
        // WebKit dilates each range by the line's height, up to a fifth of the font's height.
        let dilation = min(item.h, ink.fontHeight / 5)
        var gaps = ink.ranges.map {
          ($0.lowerBound - dilation - start, $0.upperBound + dilation - start)
        }
        gaps.sort { $0.0 < $1.0 }
        // The parts between the gaps, as WebKit's `differenceWithDilation` keeps them: those no
        // longer than the dilation are dropped. Each part's ends at gaps are marked to stay
        // unsnapped: bit 1 its left, bit 2 its right.
        parts = []
        var previous: Float = 0
        var leftAtGap = false
        for (low, high) in gaps where previous < width && low < width {
          if low - previous > dilation {
            parts.append((previous, low - previous, (leftAtGap ? 2 : 0) | 4))
          }
          previous = max(previous, high)
          leftAtGap = true
        }
        if width - previous > dilation {
          parts.append((previous, width - previous, leftAtGap ? 2 : 0))
        }
      }
      if let dash {
        parts = Self.dashes(in: parts, dash: dash)
      }
      for box in boxes {
        for (x, w, skipsInk) in parts {
          var part = box
          part.x = box.x + x
          part.w = w
          part.skipsInk = skipsInk
          items.append(part)
        }
      }
    }
    return WebWidgetDisplayList(
      items: items, glyphs: list.glyphs, strings: list.strings, canvasColor: list.canvasColor)
  }

  /// The dashes WebKit's `computeRectsAndStrokeColorForLinesForText` fills in each part of a
  /// dotted or dashed line, on a grid of twice `dash` from the line's start: each part's dashes
  /// from the grid's, its first cut by the part's offset into a period when shorter than a dash,
  /// and its last cut at the part's end. An end the part cuts stays unsnapped (H160).
  static func dashes(in parts: [(x: Float, w: Float, skipsInk: UInt8)], dash: Float)
    -> [(x: Float, w: Float, skipsInk: UInt8)]
  {
    let period = 2 * dash
    var dashes: [(x: Float, w: Float, skipsInk: UInt8)] = []
    for part in parts {
      let left = part.x
      let startOffset = left - Float(Int32(left / period)) * period
      let first = Int(((left + startOffset) / period).rounded(.down))
      let last = Int(((left + part.w) / period).rounded(.up))
      guard first < last else { continue }
      for j in first..<last {
        var width = dash
        var start = Float(j) * period
        var marks: UInt8 = 0
        if j == first, startOffset > 0, startOffset < dash {
          width -= startOffset
          start += startOffset
          marks |= part.skipsInk & 2
        }
        if j == last - 1 {
          let remaining = left + part.w - Float(j) * period
          if remaining < dash {
            width = remaining
            marks |= part.skipsInk & 4
          }
        }
        dashes.append((start, width, marks))
      }
    }
    return dashes
  }

  /// `list` with each text item under a pure translation moved vertically by whole target
  /// pixels. WebKit keeps such a line's horizontal fraction as a subpixel phase, which the line's
  /// phase models, but lands its baseline on whole device pixels after the translation (H70).
  static func snappingTextTranslations(of list: WebWidgetDisplayList, scale: Float)
    -> WebWidgetDisplayList
  {
    func snaps(_ item: LDTXWebWidgetItem) -> Bool {
      item.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) && item.m.0 == 1 && item.m.1 == 0
        && item.m.2 == 0 && item.m.3 == 1
        && (item.m.5 * scale).rounded() != item.m.5 * scale
    }
    guard list.items.contains(where: snaps) else { return list }
    let items = list.items.map { item in
      guard snaps(item) else { return item }
      var snapped = item
      snapped.m.5 = (item.m.5 * scale).rounded() / scale
      return snapped
    }
    return WebWidgetDisplayList(
      items: items, glyphs: list.glyphs, strings: list.strings, canvasColor: list.canvasColor)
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
    _ targetWidth: Int, _ targetHeight: Int, included: [Bool]?, extents: inout [Extent]
  ) throws -> Bool {
    var drewEveryImage = true
    let (items, groupEnds) = Self.flatteningNestedGroups(list.items)
    let colors = items.map { item -> ItemColors in
      if item.kind == UInt8(LDTXWebWidgetItemKindText.rawValue)
        || (item.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue) && item.inner == 1)
        || item.kind == UInt8(LDTXWebWidgetItemKindWave.rawValue)
      {
        let fill = color(list.string(item.fill))
        return ItemColors(
          fill: SIMD4(fill.red, fill.green, fill.blue, fill.alpha), border: .zero)
      }
      guard item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue) else {
        return ItemColors(fill: .zero, border: .zero)
      }
      let fill = color(list.string(item.fill))
      func vector(_ string: UInt32) -> SIMD4<Float> {
        let color = color(list.string(string))
        return SIMD4(color.red, color.green, color.blue, color.alpha)
      }
      let border = vector(item.border)
      // A mitered border's sides may each have their own color.
      func side(_ string: UInt32) -> SIMD4<Float> {
        item.mitered != 0 && string != LDTX_WEB_WIDGET_NO_STRING ? vector(string) : border
      }
      return ItemColors(
        fill: SIMD4(fill.red, fill.green, fill.blue, fill.alpha), border: border,
        right: side(item.sideColors.0), bottom: side(item.sideColors.1),
        left: side(item.sideColors.2))
    }
    // Rounded boxes and images that are drawn read their coverage from Core Graphics masks (H49,
    // H50, H53).
    let masks = cornerMasks.slots(
      for: items.indices.map { index in
        if let included, !included[index] { return nil }
        return WebWidgetCornerMasks.request(
          of: items[index], fillAlpha: colors[index].fill.w, borderAlpha: colors[index].border.w,
          scale: scale)
      },
      clips: items.indices.map { index in
        if let included, !included[index] { return nil }
        return WebWidgetCornerMasks.clip(of: items[index], scale: scale)
      })
    guard
      let itemBuffer = items.withUnsafeBytes({
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
      }),
      let colorBuffer = colors.withUnsafeBytes({
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
      }),
      let maskBuffer = masks.withUnsafeBytes({
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
      })
    else { throw MetalWebWidgetRendererError.bufferCreationFailed }
    var uniforms = Uniforms(
      scale: scale, targetSize: SIMD2(Float(targetWidth), Float(targetHeight)))
    encoder.setVertexBuffer(itemBuffer, offset: 0, index: 0)
    encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
    encoder.setFragmentBuffer(itemBuffer, offset: 0, index: 0)
    encoder.setFragmentBuffer(colorBuffer, offset: 0, index: 1)
    encoder.setFragmentBuffer(maskBuffer, offset: 0, index: 3)
    // Every fragment shader reads a rounded clip's mask from the atlas here (H110).
    encoder.setFragmentTexture(cornerMasks.texture, index: 7)

    // Consecutive boxes are one instanced draw; each text line is its own draw. Paint order is
    // kept because draws in one pass blend in submission order.
    var boxStart: Int?
    // The end of the outermost group being drawn into the layer, and its opacity.
    var group: (end: Int, opacity: Float)?
    var layered: Bool { group != nil }
    func flushBoxes(upTo end: Int) {
      guard let start = boxStart else { return }
      encoder.setRenderPipelineState(boxPipeline[layered])
      encoder.setFragmentTexture(cornerMasks.texture, index: 0)
      encoder.drawPrimitives(
        type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: end - start,
        baseInstance: start)
      boxStart = nil
    }
    // A frame drawn in full records each item's extent; a frame drawn in part draws only the
    // items marked included, whose extents the caller has.
    func compositeGroup() {
      guard var opacity = group?.opacity else { return }
      encoder.setRenderPipelineState(groupPipeline)
      encoder.setFragmentBytes(&opacity, length: MemoryLayout<Float>.stride, index: 4)
      encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
      group = nil
    }
    for (index, item) in items.enumerated() {
      if let end = group?.end, index == end {
        flushBoxes(upTo: index)
        compositeGroup()
      }
      if let included, !included[index] {
        flushBoxes(upTo: index)
        continue
      }
      switch item.kind {
      case UInt8(LDTXWebWidgetItemKindGroup.rawValue):
        flushBoxes(upTo: index)
        if let end = groupEnds[index] { group = (end, item.opacity) }
      case UInt8(LDTXWebWidgetItemKindBox.rawValue)
      where Self.isSolidRotatedBox(item)
        && (self.color(list.string(item.fill) ?? "").alpha >= 1
          || (item.borderWidth > 0 && self.color(list.string(item.fill) ?? "").alpha == 0)):
        // A rotated or skewed plain box, filled by Core Graphics as WebKit fills it (H170).
        flushBoxes(upTo: index)
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
        guard let fill = list.string(item.fill),
          let drawing = gradients.drawing(
            for: item, in: list, scale: scale, solid: fill, color: { self.color($0) }),
          let rect = drawing.rect
        else { continue }
        // Drawn on whole target pixels, without the item's transform.
        var quad = Quad(rect: rect, item: UInt32(index), untransformed: 1)
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setRenderPipelineState(texturePipeline[layered])
        encoder.setFragmentTexture(drawing.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
      case UInt8(LDTXWebWidgetItemKindBox.rawValue):
        if boxStart == nil { boxStart = index }
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
      case UInt8(LDTXWebWidgetItemKindText.rawValue):
        flushBoxes(upTo: index)
        guard let line = text.line(for: item, in: list, targetScale: scale) else { continue }
        if included == nil { extents[index] = Self.lineExtent(of: line, item: item, scale: scale) }
        if line.atlas != nil, !line.glyphs.isEmpty || !line.colorGlyphs.isEmpty {
          // Color glyphs first, as a line's color layer is drawn before its coverage.
          for (quads, atlas, pipeline) in [
            (line.colorGlyphs, line.colorAtlas, colorGlyphPipeline[layered]),
            (line.glyphs, line.atlas, glyphPipeline[layered]),
          ] {
            guard let atlas, !quads.isEmpty else { continue }
            let glyphs = quads.map { Glyph(rect: $0.rect, texels: $0.texels, item: UInt32(index)) }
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
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(atlas, index: 0)
            encoder.drawPrimitives(
              type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: glyphs.count)
          }
          continue
        }
        for (texture, rect, pipeline) in [
          (line.color, line.colorRect, texturePipeline[layered]),
          (line.coverage, line.coverageRect, textPipeline[layered]),
        ] {
          guard let texture else { continue }
          var quad = Quad(
            rect: rect, item: UInt32(index), untransformed: line.untransformed ? 1 : 0)
          encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setRenderPipelineState(pipeline)
          encoder.setFragmentTexture(texture, index: 0)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
      case UInt8(LDTXWebWidgetItemKindGradient.rawValue):
        // A gradient drawn by Core Graphics is drawn as an image of its box (H113).
        flushBoxes(upTo: index)
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
        guard
          let drawing = gradients.drawing(
            for: item, in: list, scale: scale, targetHeight: targetHeight,
            color: { self.color($0) })
        else { continue }
        if let rect = drawing.rect {
          // Drawn on whole target pixels, without the item's transform.
          var quad = Quad(rect: rect, item: UInt32(index), untransformed: 1)
          encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setRenderPipelineState(
            !layered
              ? texturePipeline[layered]
              : item.blend == 3
                ? sourceInPipeline
                : item.blend == 4 ? destinationInPipeline : texturePipeline[layered])
          encoder.setFragmentTexture(drawing.texture, index: 0)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
          continue
        }
        encoder.setRenderPipelineState(imagePipeline[layered])
        encoder.setFragmentTexture(drawing.texture, index: 0)
        encoder.setFragmentTexture(cornerMasks.texture, index: 1)
        encoder.drawPrimitives(
          type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1, baseInstance: index)
      case UInt8(LDTXWebWidgetItemKindShadow.rawValue), UInt8(LDTXWebWidgetItemKindBlur.rawValue),
        UInt8(LDTXWebWidgetItemKindWave.rawValue):
        // A wavy underline's mask too (H155). A blurred shadow drawn by Core Graphics as WebKit draws it, on whole target pixels
        // without the item's transform (H114), and a box under a blur filter (H145).
        flushBoxes(upTo: index)
        if included == nil { extents[index] = Self.shadowExtent(of: item, scale: scale) }
        guard
          let drawing = shadows.drawing(
            for: item, in: list, scale: scale, color: { self.color($0) })
        else { continue }
        var quad = Quad(rect: drawing.rect, item: UInt32(index), untransformed: 1)
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setRenderPipelineState(
          item.inner == 1 || item.kind == UInt8(LDTXWebWidgetItemKindWave.rawValue)
            ? maskPipeline[layered] : texturePipeline[layered])
        encoder.setFragmentTexture(drawing.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
      case UInt8(LDTXWebWidgetItemKindPath.rawValue),
        UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue),
        UInt8(LDTXWebWidgetItemKindRing.rawValue):
        // A polygon filled by Core Graphics, as WebKit fills a box under a polygon clip path
        // (H207), or a rounded dashed border stroked as WebKit strokes it (H208), on whole
        // target pixels without the item's transform.
        flushBoxes(upTo: index)
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
        guard
          let drawing = paths.drawing(for: item, in: list, scale: scale, color: { self.color($0) })
        else { continue }
        var quad = Quad(rect: drawing.rect, item: UInt32(index), untransformed: 1)
        encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
        encoder.setRenderPipelineState(texturePipeline[layered])
        encoder.setFragmentTexture(drawing.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
      case UInt8(LDTXWebWidgetItemKindImage.rawValue):
        flushBoxes(upTo: index)
        if included == nil { extents[index] = Self.boxExtent(of: item, scale: scale) }
        guard let source = list.string(item.source) else { continue }
        guard var texture = images.texture(for: source) else {
          drewEveryImage = false
          continue
        }
        // A tiled background image filled by Core Graphics's tiling, as WebKit fills it (H200).
        if item.tiled != 0 {
          guard let drawn = resampler.tiledTexture(texture, item: item, scale: scale) else {
            continue
          }
          var quad = Quad(rect: drawn.rect, item: UInt32(index), untransformed: 1)
          encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setRenderPipelineState(texturePipeline[layered])
          encoder.setFragmentTexture(drawn.texture, index: 0)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
          continue
        }
        // An image under a rotation or skew, square or rounded, without a border, clip, opacity
        // or blending, is drawn by Core Graphics through its map as WebKit draws it (H173).
        if item.m.1 != 0 || item.m.2 != 0, item.opacity >= 1, item.hasClip == 0,
          item.borderWidth == 0, item.blend == 0, item.radii == (0, 0, 0, 0),
          let drawn = resampler.rotatedTexture(texture, item: item, scale: scale)
        {
          var quad = Quad(rect: drawn.rect, item: UInt32(index), untransformed: 1)
          encoder.setVertexBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setFragmentBytes(&quad, length: MemoryLayout<Quad>.stride, index: 2)
          encoder.setRenderPipelineState(texturePipeline[layered])
          encoder.setFragmentTexture(drawn.texture, index: 0)
          encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
          continue
        }
        // An image upright on whole device pixels is drawn from a copy resampled to them, as
        // WebKit draws it; others sample the decoded image (H47).
        if let pixels = WebWidgetImageResampler.devicePixels(of: item, scale: scale),
          let resampled = resampler.texture(texture, width: pixels.width, height: pixels.height)
        {
          texture = resampled
        }
        encoder.setRenderPipelineState(imagePipeline[layered])
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentTexture(cornerMasks.texture, index: 1)
        encoder.drawPrimitives(
          type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1, baseInstance: index)
      default:
        flushBoxes(upTo: index)
      }
    }
    flushBoxes(upTo: items.count)
    compositeGroup()
    return drewEveryImage
  }

  /// `items` with each nested group's opacity multiplied into its items, and where each
  /// outermost group's items end, by the group's index. Only an outermost group is drawn as a
  /// layer; a group within it draws its items into the same layer (H109).
  static func flatteningNestedGroups(_ items: [LDTXWebWidgetItem])
    -> ([LDTXWebWidgetItem], [Int: Int])
  {
    let group = UInt8(LDTXWebWidgetItemKindGroup.rawValue)
    guard items.contains(where: { $0.kind == group }) else { return (items, [:]) }
    var items = items
    var ends: [Int: Int] = [:]
    // Open nested groups' ends and opacities, innermost last.
    var nested: [(end: Int, opacity: Float)] = []
    var outerEnd = 0
    for index in items.indices {
      while let last = nested.last, last.end <= index { nested.removeLast() }
      // The innermost open group's opacity already holds those around it.
      let opacity = nested.last?.opacity ?? 1
      let end = index + 1 + Int(items[index].glyphCount)
      if index >= outerEnd {
        if items[index].kind == group {
          ends[index] = end
          outerEnd = end
        }
        continue
      }
      items[index].opacity *= opacity
      if items[index].kind == group {
        nested.append((end, items[index].opacity))
        items[index].opacity = 1
      }
    }
    return (items, ends)
  }

  private func groupLayerTexture(width: Int, height: Int) throws -> MTLTexture {
    if let groupLayer, groupLayer.width == width, groupLayer.height == height { return groupLayer }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .renderTarget
    descriptor.storageMode = .memoryless
    guard let texture = device.makeTexture(descriptor: descriptor) else {
      throw MetalWebWidgetRendererError.textureCreationFailed
    }
    groupLayer = texture
    return texture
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
