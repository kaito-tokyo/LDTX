// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Blurred outer box shadows drawn as WebKit's `ShadowBlur` draws them in its unaccelerated
/// contexts (H114), into textures of the target pixels they cover. The blur runs in CSS pixels,
/// whatever the scale: three box blurs per axis approximating a Gaussian of half the blur
/// radius, in 8-bit fixed point. A box large enough is drawn from a blurred template of its
/// corners scaled by Core Graphics, the rest filled with the shadow's color; a smaller box blurs a
/// layer of its own shadow, which masks the color. Rounded corners grow by the spread and widen
/// the template's slices (H118). A box under a blur filter is drawn the same way, blurred by a
/// Gaussian in target pixels instead (H145). Textures are kept for the shadows drawn most
/// recently.
final class WebWidgetShadows {
  /// The most shadow textures kept.
  static let capacity = 32
  /// The largest side of a shadow texture or layer.
  static let maximumSide = 4_096

  struct Key: Hashable {
    var color: String
    var blur: Float
    /// The shadow's rectangle, moved by its offset, in CSS pixels from the texture's origin.
    var shadow: SIMD4<Float>
    /// The box no shadow is drawn in, in CSS pixels from the texture's origin.
    var hole: SIMD4<Float>
    /// The shadow's corner radii (top left, top right, bottom right, bottom left), the box's grown
    /// by the spread, in CSS pixels.
    var radii: SIMD4<Float>
    /// The box's corner radii in CSS pixels.
    var holeRadii: SIMD4<Float>
    /// Elliptical corners' vertical radius over their horizontal one, which `radii` and
    /// `holeRadii` give; 1 for circular corners (H212).
    var ellipse: Float = 1
    /// Target pixels per CSS pixel along each axis.
    var scale: SIMD2<Float>
    /// Whether the hole is a layout unit inside the box, as WebKit cuts it under an opaque
    /// background where target and CSS pixels differ.
    var inset: Bool
    /// Whether the box is under a blur filter, blurred by a Gaussian of `blur` CSS pixels and
    /// drawn without a hole (H145).
    var filter = false
    /// Whether the shadow is inset: drawn inside `hole`, the padding box, around `shadow`, its
    /// hole (H152).
    var inner = false
    /// Whether it is a wavy underline (H155): `blur` holds its step, `shadow` its box and
    /// `hole.x` its control points' distance.
    var wave = false
    var width: Int
    var height: Int
  }

  /// A shadow's texture and the canvas rectangle of whole target pixels it covers, drawn
  /// without the item's transform.
  struct Drawing {
    var texture: MTLTexture
    var rect: SIMD4<Float>
  }

  private let device: MTLDevice
  private var textures: [Key: MTLTexture] = [:]
  private var order: [Key] = []

  init(device: MTLDevice) {
    self.device = device
  }

  var count: Int { textures.count }

  /// How far WebKit's blur reaches past the shadow's rectangle, in CSS pixels.
  static func edge(blur: Float) -> Float {
    let edge = min(blur, 128).rounded(.up)
    return edge == 1 ? 2 : edge
  }

  /// How far WebKit's blur filter reaches past the box, in target pixels: twice its deviation
  /// there, where it cuts the Gaussian off (H145).
  static func filterReach(deviation: Float) -> Float {
    (2 * min(deviation, 512) - 1e-3).rounded(.up)
  }

  /// The shadow's rectangle: the box grown by the spread, snapped to target pixels as WebKit
  /// snaps it, and moved by the offset.
  static func shadowRect(of item: LDTXWebWidgetItem, scale: Float) -> SIMD4<Float> {
    // An inset shadow's hole is the box shrunk by the spread (H152).
    let spread = item.inner == 1 ? -item.shadow.3 : item.shadow.3
    let grow =
      spread < 0
      ? SIMD2(max(spread, -item.w / 2), max(spread, -item.h / 2)) : SIMD2(spread, spread)
    let low = SIMD2(item.x, item.y) - grow
    let high = SIMD2(item.x + item.w, item.y + item.h) + grow
    let snap = { (value: SIMD2<Float>) in (value * scale).rounded(.toNearestOrAwayFromZero) / scale
    }
    let size = snap(high) - snap(low)
    let origin = snap(low + SIMD2(item.shadow.1, item.shadow.2))
    return SIMD4(origin.x, origin.y, size.x, size.y)
  }

  /// The shadow's corner radii: each of the box's that is rounded grows by the spread, at least
  /// to 0, as `LayoutRoundedRect::Radii::expand` grows it; nil where the spread is cut
  /// differently on each axis.
  static func shadowRadii(of item: LDTXWebWidgetItem) -> SIMD4<Float>? {
    let radii = SIMD4(item.radii.0, item.radii.1, item.radii.2, item.radii.3)
    guard radii != .zero else { return .zero }
    // An inset shadow's hole shrinks by the spread (H216).
    let spread = item.inner == 1 ? -item.shadow.3 : item.shadow.3
    let grow =
      spread < 0 ? SIMD2(max(spread, -item.w / 2), max(spread, -item.h / 2)) : SIMD2(spread, spread)
    guard grow.x == grow.y else { return nil }
    return radii.replacing(with: pointwiseMax(radii + grow.x, .zero), where: radii .> 0)
  }

  /// WebKit's template slices for a blur edge and corner radii: twice the edge plus the larger
  /// radius on each side, in whole pixels (left, right, top, bottom).
  static func slices(edge: Int, radii: SIMD4<Float>, ellipse: Float = 1) -> SIMD4<Int> {
    let twice = Float(2 * edge)
    // The top and bottom slices take the corners' vertical radii (H212).
    let vertical = radii * ellipse
    return SIMD4(
      Int(twice + max(radii.x, radii.w)), Int(twice + max(radii.y, radii.z)),
      Int(twice + max(vertical.x, vertical.y)), Int(twice + max(vertical.w, vertical.z)))
  }

  /// The rectangle a shadow item can draw over, in its own CSS pixels.
  static func reach(of item: LDTXWebWidgetItem, scale: Float) -> SIMD4<Float> {
    // A wave is clipped to its box grown by its control points' distance (H155).
    if item.kind == UInt8(LDTXWebWidgetItemKindWave.rawValue) {
      let amplitude = item.shadow.1
      return SIMD4(item.x, item.y - amplitude, item.w, item.h + 2 * amplitude)
    }
    // An inset shadow is drawn only inside its box (H152).
    if item.inner == 1 { return SIMD4(item.x, item.y, item.w, item.h) }
    let rect = shadowRect(of: item, scale: scale)
    let edge =
      item.kind == UInt8(LDTXWebWidgetItemKindBlur.rawValue)
      ? filterReach(deviation: item.shadow.0 * scale) / scale : edge(blur: item.shadow.0)
    return SIMD4(rect.x - edge, rect.y - edge, rect.z + 2 * edge, rect.w + 2 * edge)
  }

  /// The texture of a shadow item under a translation and scale, or nil under other transforms
  /// or when it is too large.
  func drawing(
    for item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float,
    color parse: (String) -> WebWidgetColor
  ) -> Drawing? {
    guard let color = list.string(item.fill), item.shadow.0 > 0, item.w > 0, item.h > 0,
      item.m.1 == 0, item.m.2 == 0, item.m.0 > 0, item.m.3 > 0
    else { return nil }
    if item.kind == UInt8(LDTXWebWidgetItemKindWave.rawValue) {
      return waveDrawing(for: item, color: color, scale: scale)
    }
    let rect = Self.shadowRect(of: item, scale: scale)
    let inner = item.inner == 1
    guard inner || (rect.z > 0 && rect.w > 0), let radii = Self.shadowRadii(of: item) else {
      return nil
    }
    // A rounded inset shadow's corners alike and circular (H216).
    guard !inner || radii == .zero || item.radiusY == 0 else { return nil }
    let reach = Self.reach(of: item, scale: scale)
    let factor = SIMD2(item.m.0, item.m.3) * scale
    let translation = SIMD2(item.m.4, item.m.5) * scale
    let low = SIMD2(reach.x, reach.y) * factor + translation
    let high = SIMD2(reach.x + reach.z, reach.y + reach.w) * factor + translation
    guard all(low .== low), all(high .== high), low.x.isFinite, low.y.isFinite, high.x.isFinite,
      high.y.isFinite
    else { return nil }
    let origin = (low + 1e-3).rounded(.down)
    let end = (high - 1e-3).rounded(.up)
    let size = end - origin
    guard size.x >= 1, size.y >= 1, size.x <= Float(Self.maximumSide),
      size.y <= Float(Self.maximumSide),
      reach.z <= Float(Self.maximumSide), reach.w <= Float(Self.maximumSide)
    else { return nil }
    // The texture's origin in the item's CSS pixels.
    let base = (origin - translation) / factor
    let filter = item.kind == UInt8(LDTXWebWidgetItemKindBlur.rawValue)
    var key = Key(
      color: color, blur: min(item.shadow.0, 128),
      shadow: SIMD4(rect.x - base.x, rect.y - base.y, rect.z, rect.w),
      hole: SIMD4(item.x - base.x, item.y - base.y, item.w, item.h), radii: radii,
      holeRadii: SIMD4(item.radii.0, item.radii.1, item.radii.2, item.radii.3), scale: factor,
      inset: parse(list.string(item.border) ?? "").alpha >= 1 && factor != SIMD2(1, 1),
      width: Int(size.x), height: Int(size.y))
    // Corners alike and elliptical, under a shadow without spread (H212).
    if item.radiusY > 0, radii.x > 0, radii == SIMD4(repeating: radii.x), item.shadow.3 == 0 {
      key.ellipse = item.radiusY / radii.x
    }
    if filter {
      key.blur = min(item.shadow.0, 512)
      key.hole = .zero
      key.holeRadii = .zero
      key.inset = false
      key.filter = true
    } else if inner {
      key.inset = false
      key.inner = true
    }
    let canvasRect = SIMD4(origin.x, origin.y, size.x, size.y) / scale
    if let texture = textures[key] {
      order.removeAll { $0 == key }
      order.append(key)
      return Drawing(texture: texture, rect: canvasRect)
    }
    guard
      let texture = filter
        ? drawFiltered(key, color: parse(color))
        : inner
          ? drawInner(key)
          : draw(key, color: Self.cgColor(parse(color)))
    else { return nil }
    textures[key] = texture
    order.append(key)
    while order.count > Self.capacity { textures[order.removeFirst()] = nil }
    return Drawing(texture: texture, rect: canvasRect)
  }

  private static func cgColor(_ color: WebWidgetColor) -> CGColor {
    let alpha = color.alpha
    guard alpha > 0 else { return CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0) }
    return CGColor(
      srgbRed: CGFloat(color.red / alpha), green: CGFloat(color.green / alpha),
      blue: CGFloat(color.blue / alpha), alpha: CGFloat(alpha))
  }

  /// WebKit's three box blurs for a blur radius: each as the pixels it reaches to the left and
  /// to the right.
  static func lobes(blur: Float) -> [(left: Int, right: Int)] {
    let deviation = blur / 2
    let factor: Float = 3 / 4 * (2 * Float.pi).squareRoot()
    let diameter = max(2, Int((deviation * factor * 0.88 + 0.5).rounded(.down)))
    if diameter & 1 == 1 {
      let lobe = (diameter - 1) / 2
      return [(lobe, lobe), (lobe, lobe), (lobe, lobe)]
    }
    let lobe = diameter / 2
    return [(lobe, lobe - 1), (lobe - 1, lobe), (lobe, lobe)]
  }

  /// Blurs an 8-bit alpha image in place along both axes, as `ShadowBlur::blurLayerImage` does:
  /// sums in a sliding window, edges repeated, divided in 17.15 fixed point. Each box hops the
  /// alpha through the color channels of an RGBA buffer, and a step writes a pixel only while a
  /// whole stride remains past it: the vertical pass never writes the last row, which keeps its
  /// horizontal blur, and the last row's intermediate values stand in past the bottom (H227).
  static func blur(_ alpha: inout [UInt8], width: Int, height: Int, blur: Float) {
    guard width > 0, height > 0, blur > 0 else { return }
    let lobes = lobes(blur: blur)
    var data = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<alpha.count { data[i * 4 + 3] = alpha[i] }
    let total = data.count
    let channels = [3, 0, 1, 3]
    // The size of the span from an offset to the buffer's end, as WebKit's spans measure it.
    func size(_ offset: Int) -> Int { max(total - offset, 0) }
    for pass in 0..<2 {
      let stride = pass == 0 ? 4 : width * 4
      let delta = pass == 0 ? width * 4 : 4
      let lines = pass == 0 ? height : width
      let dim = pass == 0 ? width : height
      var base = 0
      for _ in 0..<lines {
        for step in 0..<3 {
          let (side1, side2) = lobes[step]
          let pixels = side1 + 1 + side2
          let inverse = ((1 << 15) + pixels - 1) / pixels
          var ofs = 1 + side2
          let alpha1 = Int(data[base + channels[step]])
          let alpha2 = Int(data[base + (dim - 1) * stride + channels[step]])
          var ptr = base + channels[step + 1]
          var prev =
            stride + channels[step] < size(base) ? base + stride + channels[step] : total
          var next =
            ofs * stride + channels[step] < size(base)
            ? base + ofs * stride + channels[step] : total
          var sum = side1 * alpha1 + alpha1
          var limit = min(dim, side2 + 1)
          var i = 1
          while i < limit, size(prev) >= stride {
            sum += Int(data[prev])
            prev += stride
            i += 1
          }
          if limit <= side2 { sum += (side2 - limit + 1) * alpha2 }
          limit = min(side1, dim)
          i = 0
          while i < limit, size(ptr) >= stride, size(next) >= stride {
            data[ptr] = UInt8(truncatingIfNeeded: (sum * inverse) >> 15)
            sum += (ofs < dim ? Int(data[next]) : alpha2) - alpha1
            ptr += stride
            next += stride
            i += 1
            ofs += 1
          }
          prev = base + channels[step]
          while ofs < dim, size(ptr) >= stride, size(prev) >= stride, size(next) >= stride {
            data[ptr] = UInt8(truncatingIfNeeded: (sum * inverse) >> 15)
            sum += Int(data[next]) - Int(data[prev])
            ptr += stride
            prev += stride
            next += stride
            i += 1
            ofs += 1
          }
          while i < dim, size(ptr) >= stride, size(prev) >= stride {
            data[ptr] = UInt8(truncatingIfNeeded: (sum * inverse) >> 15)
            sum += alpha2 - Int(data[prev])
            ptr += stride
            prev += stride
            i += 1
          }
        }
        base += delta
      }
    }
    for i in 0..<alpha.count { alpha[i] = data[i * 4 + 3] }
  }

  /// A bitmap context of premultiplied sRGB RGBA8 over `pixels`.
  private static func context(_ pixels: UnsafeMutableRawPointer?, width: Int, height: Int)
    -> CGContext?
  {
    CGContext(
      data: pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        | CGBitmapInfo.byteOrder32Big.rawValue)
  }

  /// An image of black of the given alpha.
  private static func image(alpha: [UInt8], width: Int, height: Int) -> CGImage? {
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<alpha.count { pixels[i * 4 + 3] = alpha[i] }
    return pixels.withUnsafeMutableBytes {
      context($0.baseAddress, width: width, height: height)?.makeImage()
    }
  }

  /// Draws `image` upright into `rect` of a context whose y axis points down.
  private static func drawUpright(_ image: CGImage, in rect: CGRect, of context: CGContext) {
    context.saveGState()
    context.translateBy(x: rect.minX, y: rect.maxY)
    context.scaleBy(x: 1, y: -1)
    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    context.restoreGState()
  }

  private func draw(_ key: Key, color: CGColor) -> MTLTexture? {
    let width = key.width
    let height = key.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = Self.context(buffer.baseAddress, width: width, height: height) else {
        return false
      }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.scaleBy(x: CGFloat(key.scale.x), y: CGFloat(key.scale.y))
      context.interpolationQuality = .default
      // No outer shadow is painted inside the box. WebKit clips it out without antialiasing,
      // a layout unit inside the box under an opaque background where target and CSS pixels
      // differ.
      let inset: CGFloat = key.inset ? 1 / 64 : 0
      let hole = CGRect(
        x: CGFloat(key.hole.x), y: CGFloat(key.hole.y), width: CGFloat(key.hole.z),
        height: CGFloat(key.hole.w)
      ).insetBy(dx: inset, dy: inset)
      context.addRect(hole.insetBy(dx: -1e6, dy: -1e6))
      // A rounded box is clipped out as a path, antialiased unless the hole is inset, where
      // WebKit's clip measured as aliased as a square box's (H118).
      let rounded = key.holeRadii != .zero
      if rounded {
        context.addPath(
          Self.roundedPath(
            hole,
            radii: key.holeRadii.replacing(
              with: pointwiseMax(key.holeRadii - Float(inset), .zero), where: key.holeRadii .> 0),
            ellipse: key.ellipse))
      } else {
        context.addRect(hole)
      }
      context.setShouldAntialias(rounded && !key.inset)
      context.clip(using: .evenOdd)
      context.setShouldAntialias(true)
      let shadow = CGRect(
        x: CGFloat(key.shadow.x), y: CGFloat(key.shadow.y), width: CGFloat(key.shadow.z),
        height: CGFloat(key.shadow.w))
      let edge = CGFloat(Self.edge(blur: key.blur))
      let slices = Self.slices(edge: Int(edge), radii: key.radii, ellipse: key.ellipse)
      let size = SIMD2(1 + slices.x + slices.y, 1 + slices.z + slices.w)
      let bounds = shadow.insetBy(dx: -edge, dy: -edge)
      if CGFloat(size.x) <= shadow.width, CGFloat(size.y) <= shadow.height,
        CGFloat(size.x * size.y) <= bounds.width * bounds.height
      {
        return Self.drawTiled(
          into: context, bounds: bounds, edge: Int(edge), slices: slices, radii: key.radii,
          ellipse: key.ellipse, blur: key.blur, color: color)
      }
      return Self.drawLayer(
        into: context, shadow: shadow, bounds: bounds, edge: edge, radii: key.radii,
        ellipse: key.ellipse, blur: key.blur, color: color)
    }
    guard drawn else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    pixels.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: width * 4)
    }
    return texture
  }

  /// An inset shadow's mask as `ShadowBlur::drawInsetShadowWithoutTiling` draws it (H152): inside
  /// the padding box, full, but for a layer around the hole in CSS pixels, filled except in the
  /// hole and blurred. The renderer fills the shadow's color through it, as Core Graphics fills
  /// the color through the layer over the background.
  private func drawInner(_ key: Key) -> MTLTexture? {
    let color = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    let width = key.width
    let height = key.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = Self.context(buffer.baseAddress, width: width, height: height) else {
        return false
      }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.scaleBy(x: CGFloat(key.scale.x), y: CGFloat(key.scale.y))
      let box = CGRect(
        x: CGFloat(key.hole.x), y: CGFloat(key.hole.y), width: CGFloat(key.hole.z),
        height: CGFloat(key.hole.w))
      let hole = CGRect(
        x: CGFloat(key.shadow.x), y: CGFloat(key.shadow.y), width: CGFloat(max(key.shadow.z, 0)),
        height: CGFloat(max(key.shadow.w, 0)))
      // Clipped to the padding box, rounded as the inner border shape (H216).
      if key.holeRadii == .zero {
        context.clip(to: box)
      } else {
        context.addPath(Self.roundedPath(box, radii: key.holeRadii))
        context.clip()
      }
      context.setFillColor(color)
      let edge = CGFloat(Self.edge(blur: key.blur))
      guard hole.width > 0, hole.height > 0 else {
        context.fill(box)
        return true
      }
      let bounds = hole.insetBy(dx: -edge, dy: -edge)
      context.addRect(box.union(bounds))
      context.addRect(bounds)
      context.fillPath(using: .evenOdd)
      // WebKit tiles a template of the hole's edges where it fits in the hole, as
      // `ShadowBlur::drawInsetShadowWithTiling`.
      let slices = Self.slices(edge: Int(edge), radii: key.radii)
      let size = SIMD2(1 + slices.x + slices.y, 1 + slices.z + slices.w)
      if CGFloat(size.x) <= hole.width, CGFloat(size.y) <= hole.height,
        CGFloat(size.x * size.y) <= hole.width * hole.height
      {
        return Self.drawTiled(
          into: context, bounds: bounds, edge: Int(edge), slices: slices, radii: key.radii,
          blur: key.blur, color: color, inner: true)
      }
      let layerWidth = Int(bounds.width.rounded(.up))
      let layerHeight = Int(bounds.height.rounded(.up))
      var layerPixels = [UInt8](repeating: 0, count: layerWidth * layerHeight * 4)
      let filled = layerPixels.withUnsafeMutableBytes { layerBuffer -> Bool in
        guard
          let layer = Self.context(
            layerBuffer.baseAddress, width: layerWidth, height: layerHeight)
        else { return false }
        layer.translateBy(x: 0, y: CGFloat(layerHeight))
        layer.scaleBy(x: 1, y: -1)
        layer.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        layer.fill(CGRect(x: 0, y: 0, width: layerWidth, height: layerHeight))
        layer.setBlendMode(.clear)
        layer.addPath(
          Self.roundedPath(
            CGRect(x: edge, y: edge, width: hole.width, height: hole.height), radii: key.radii))
        layer.fillPath()
        return true
      }
      guard filled else { return false }
      var alpha = (0..<(layerWidth * layerHeight)).map { layerPixels[$0 * 4 + 3] }
      Self.blur(&alpha, width: layerWidth, height: layerHeight, blur: key.blur)
      guard let mask = Self.image(alpha: alpha, width: layerWidth, height: layerHeight) else {
        return false
      }
      context.clip(to: bounds)
      context.translateBy(x: bounds.minX, y: bounds.minY + CGFloat(layerHeight))
      context.scaleBy(x: 1, y: -1)
      context.clip(to: CGRect(x: 0, y: 0, width: layerWidth, height: layerHeight), mask: mask)
      context.scaleBy(x: 1, y: -1)
      context.translateBy(x: -bounds.minX, y: -bounds.minY - CGFloat(layerHeight))
      context.fill(bounds)
      return true
    }
    guard drawn else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    pixels.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: width * 4)
    }
    return texture
  }

  /// A wavy underline's mask as WebKit's `strokeWavyTextDecoration` strokes it (H155): from two
  /// steps before the box to two after, a cubic Bézier per two steps whose control points lie
  /// the amplitude below and above the line, on the box's top moved half a pixel down for an
  /// odd thickness, stroked as thick as the box, clipped to the box grown by the amplitude above
  /// and below, its ends on target pixels. The renderer fills the color through it.
  private func waveDrawing(for item: LDTXWebWidgetItem, color: String, scale: Float) -> Drawing? {
    let reach = Self.reach(of: item, scale: scale)
    let factor = SIMD2(item.m.0, item.m.3) * scale
    let translation = SIMD2(item.m.4, item.m.5) * scale
    let low = SIMD2(reach.x, reach.y) * factor + translation
    let high = SIMD2(reach.x + reach.z, reach.y + reach.w) * factor + translation
    guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite else { return nil }
    let origin = (low + 1e-3).rounded(.down)
    let end = (high - 1e-3).rounded(.up)
    let size = end - origin
    guard size.x >= 1, size.y >= 1, size.x <= Float(Self.maximumSide),
      size.y <= Float(Self.maximumSide)
    else { return nil }
    let base = (origin - translation) / factor
    let key = Key(
      color: color, blur: item.shadow.0,
      shadow: SIMD4(item.x - base.x, item.y - base.y, item.w, item.h),
      hole: SIMD4(item.shadow.1, 0, 0, 0), radii: .zero, holeRadii: .zero, scale: factor,
      inset: false, wave: true, width: Int(size.x), height: Int(size.y))
    let canvasRect = SIMD4(origin.x, origin.y, size.x, size.y) / scale
    if let texture = textures[key] {
      order.removeAll { $0 == key }
      order.append(key)
      return Drawing(texture: texture, rect: canvasRect)
    }
    let width = key.width
    let height = key.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let context = Self.context(buffer.baseAddress, width: width, height: height) else {
        return false
      }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.scaleBy(x: CGFloat(key.scale.x), y: CGFloat(key.scale.y))
      let box = key.shadow
      let step = CGFloat(key.blur)
      let amplitude = CGFloat(key.hole.x)
      let thickness = CGFloat(box.w)
      // The clip's ends fall on the nearest target pixels.
      let left = CGFloat((box.x * key.scale.x).rounded() / key.scale.x)
      let right = CGFloat(((box.x + box.z) * key.scale.x).rounded() / key.scale.x)
      context.clip(
        to: CGRect(
          x: left, y: CGFloat(box.y) - amplitude, width: right - left,
          height: thickness + 2 * amplitude))
      var y = CGFloat(box.y)
      if Int(thickness) % 2 == 1 { y += 0.5 }
      var x = CGFloat(box.x) - 2 * step
      let last = CGFloat(box.x + box.z) + 2 * step
      context.move(to: CGPoint(x: x, y: y))
      while x + 2 * step <= last {
        context.addCurve(
          to: CGPoint(x: x + 2 * step, y: y), control1: CGPoint(x: x + step, y: y + amplitude),
          control2: CGPoint(x: x + step, y: y - amplitude))
        x += 2 * step
      }
      context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
      context.setLineWidth(thickness)
      context.strokePath()
      return true
    }
    guard drawn else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    pixels.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: width * 4)
    }
    textures[key] = texture
    order.append(key)
    while order.count > Self.capacity { textures[order.removeFirst()] = nil }
    return Drawing(texture: texture, rect: canvasRect)
  }

  /// A box under a blur filter as WebKit's filter blurs it (H145): the box's coverage on each
  /// axis convolved with a Gaussian of the deviation in target pixels, cut off at twice it and
  /// normalized, their product coloring the texture.
  private func drawFiltered(_ key: Key, color: WebWidgetColor) -> MTLTexture? {
    let width = key.width
    let height = key.height
    func axis(count: Int, low: Float, length: Float, deviation: Float) -> [Float] {
      let first = Int((low).rounded())
      let last = Int((low + length).rounded())
      let reach = Int(Self.filterReach(deviation: deviation))
      let weights = (-reach...reach).map { exp(-Float($0 * $0) / (2 * deviation * deviation)) }
      let total = weights.reduce(0, +)
      return (0..<count).map { i in
        var sum: Float = 0
        for (k, weight) in zip(-reach...reach, weights) where (first..<last).contains(i - k) {
          sum += weight
        }
        return sum / total
      }
    }
    let xs = axis(
      count: width, low: key.shadow.x * key.scale.x, length: key.shadow.z * key.scale.x,
      deviation: key.blur * key.scale.x)
    let ys = axis(
      count: height, low: key.shadow.y * key.scale.y, length: key.shadow.w * key.scale.y,
      deviation: key.blur * key.scale.y)
    let components = [color.red, color.green, color.blue, color.alpha]
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for y in 0..<height {
      for x in 0..<width {
        // The horizontal pass is kept in 8 bits before the vertical one.
        for c in 0..<4 {
          let across = (components[c] * xs[x] * 255).rounded()
          pixels[(y * width + x) * 4 + c] = UInt8((across * ys[y]).rounded())
        }
      }
    }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    pixels.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: width * 4)
    }
    return texture
  }

  /// A rounded rectangle as WebKit's path adds it: Core Graphics' own when its radii are equal,
  /// Bézier corners otherwise.
  static func roundedPath(_ rect: CGRect, radii: SIMD4<Float>, ellipse: Float = 1) -> CGPath {
    if radii == SIMD4(repeating: radii.x), ellipse != 1, radii.x > 0 {
      // Elliptical corners, both radii shrunk by one factor where they overlap (H212).
      let (width, height) = (CGFloat(radii.x), CGFloat(radii.x * ellipse))
      let factor = min(1, rect.width / 2 / width, rect.height / 2 / height)
      return CGPath(
        roundedRect: rect, cornerWidth: width * factor, cornerHeight: height * factor,
        transform: nil)
    }
    if radii == SIMD4(repeating: radii.x) {
      let radius = min(CGFloat(radii.x), rect.width / 2, rect.height / 2)
      return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
    return WebWidgetCornerMasks.roundedRect(rect, radii: radii)
  }

  /// `ShadowBlur::drawRectShadowWithTiling`: a template of the shadow's corners with sides
  /// `slices` wide around a pixel, its shape filled, blurred and colored, drawn as eight pieces
  /// around a center filled with the color.
  private static func drawTiled(
    into context: CGContext, bounds: CGRect, edge: Int, slices: SIMD4<Int>, radii: SIMD4<Float>,
    ellipse: Float = 1, blur: Float, color: CGColor, inner: Bool = false
  ) -> Bool {
    let width = 1 + slices.x + slices.y
    let height = 1 + slices.z + slices.w
    // An inset shadow's template is filled but for its hole, and its center isn't drawn (H152).
    var alpha = [UInt8](repeating: inner ? 255 : 0, count: width * height)
    if radii == .zero {
      for y in edge..<(height - edge) {
        for x in edge..<(width - edge) { alpha[y * width + x] = inner ? 0 : 255 }
      }
    } else {
      var pixels = [UInt8](repeating: 0, count: width * height * 4)
      let filled = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let template = Self.context(buffer.baseAddress, width: width, height: height) else {
          return false
        }
        template.translateBy(x: 0, y: CGFloat(height))
        template.scaleBy(x: 1, y: -1)
        template.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        // An inset shadow's template is filled but for its rounded hole (H216).
        if inner { template.addRect(CGRect(x: 0, y: 0, width: width, height: height)) }
        template.addPath(
          roundedPath(
            CGRect(
              x: edge, y: edge, width: width - 2 * edge, height: height - 2 * edge), radii: radii,
            ellipse: ellipse))
        template.fillPath(using: .evenOdd)
        return true
      }
      guard filled else { return false }
      alpha = (0..<(width * height)).map { pixels[$0 * 4 + 3] }
    }
    Self.blur(&alpha, width: width, height: height, blur: blur)
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    for i in 0..<alpha.count { pixels[i * 4 + 3] = alpha[i] }
    let template = pixels.withUnsafeMutableBytes { buffer -> CGImage? in
      guard let template = Self.context(buffer.baseAddress, width: width, height: height) else {
        return nil
      }
      template.setBlendMode(.sourceIn)
      template.setFillColor(color)
      template.fill(CGRect(x: 0, y: 0, width: width, height: height))
      return template.makeImage()
    }
    guard let template else { return false }
    let (left, right, top, bottom) = (
      CGFloat(slices.x), CGFloat(slices.y), CGFloat(slices.z), CGFloat(slices.w)
    )
    let (w, h) = (CGFloat(width), CGFloat(height))
    // WebKit's center spans whole pixels: the bounds less the slices, truncated.
    let center = CGRect(
      x: bounds.minX + left, y: bounds.minY + top,
      width: CGFloat(Int(bounds.width - left - right)),
      height: CGFloat(Int(bounds.height - top - bottom)))
    if !inner, center.width > 0, center.height > 0 {
      context.setFillColor(color)
      context.fill(center)
    }
    let pieces: [(CGRect, CGRect)] = [
      (
        CGRect(x: left, y: 0, width: 1, height: top),
        CGRect(x: center.minX, y: center.minY - top, width: center.width, height: top)
      ),
      (
        CGRect(x: left, y: h - bottom, width: 1, height: bottom),
        CGRect(x: center.minX, y: center.maxY, width: center.width, height: bottom)
      ),
      (
        CGRect(x: 0, y: top, width: left, height: 1),
        CGRect(x: center.minX - left, y: center.minY, width: left, height: center.height)
      ),
      (
        CGRect(x: w - right, y: top, width: right, height: 1),
        CGRect(x: center.maxX, y: center.minY, width: right, height: center.height)
      ),
      (
        CGRect(x: 0, y: 0, width: left, height: top),
        CGRect(x: center.minX - left, y: center.minY - top, width: left, height: top)
      ),
      (
        CGRect(x: w - right, y: 0, width: right, height: top),
        CGRect(x: center.maxX, y: center.minY - top, width: right, height: top)
      ),
      (
        CGRect(x: w - right, y: h - bottom, width: right, height: bottom),
        CGRect(x: center.maxX, y: center.maxY, width: right, height: bottom)
      ),
      (
        CGRect(x: 0, y: h - bottom, width: left, height: bottom),
        CGRect(x: center.minX - left, y: center.maxY, width: left, height: bottom)
      ),
    ]
    for (source, destination) in pieces {
      guard destination.width > 0, destination.height > 0,
        let piece = template.cropping(to: source)
      else { continue }
      drawUpright(piece, in: destination, of: context)
    }
    return true
  }

  /// `ShadowBlur::drawRectShadowWithoutTiling`: a layer of the shadow's bounds in CSS pixels,
  /// the rectangle filled black and blurred, masking the color.
  private static func drawLayer(
    into context: CGContext, shadow: CGRect, bounds: CGRect, edge: CGFloat, radii: SIMD4<Float>,
    ellipse: Float = 1, blur: Float, color: CGColor
  ) -> Bool {
    let width = Int(bounds.width.rounded(.up))
    let height = Int(bounds.height.rounded(.up))
    guard width > 0, height > 0 else { return false }
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let filled = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard let layer = Self.context(buffer.baseAddress, width: width, height: height) else {
        return false
      }
      layer.translateBy(x: 0, y: CGFloat(height))
      layer.scaleBy(x: 1, y: -1)
      layer.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
      let rect = CGRect(x: edge, y: edge, width: shadow.width, height: shadow.height)
      if radii == .zero {
        layer.fill(rect)
      } else {
        layer.addPath(roundedPath(rect, radii: radii, ellipse: ellipse))
        layer.fillPath()
      }
      return true
    }
    guard filled else { return false }
    var alpha = (0..<(width * height)).map { pixels[$0 * 4 + 3] }
    Self.blur(&alpha, width: width, height: height, blur: blur)
    guard let mask = image(alpha: alpha, width: width, height: height) else { return false }
    context.saveGState()
    if CGFloat(width) != bounds.width || CGFloat(height) != bounds.height {
      context.clip(to: bounds)
    }
    // Core Graphics masks y up; the layer's top row lands at the bounds' top.
    context.translateBy(x: bounds.minX, y: bounds.minY + CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.clip(to: CGRect(x: 0, y: 0, width: width, height: height), mask: mask)
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: -bounds.minX, y: -bounds.minY - CGFloat(height))
    context.setFillColor(color)
    context.fill(bounds)
    context.restoreGState()
    return true
  }
}
