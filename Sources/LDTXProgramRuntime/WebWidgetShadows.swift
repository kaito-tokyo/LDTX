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
/// radius, in 8-bit fixed point. A box at least four blur edges wide and high is drawn from a
/// blurred template of its corners scaled by Core Graphics, the rest filled with the shadow's
/// color; a smaller box blurs a layer of its own shadow, which masks the color. Textures are kept
/// for the shadows drawn most recently.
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
    /// Target pixels per CSS pixel along each axis.
    var scale: SIMD2<Float>
    /// Whether the hole is a layout unit inside the box, as WebKit cuts it under an opaque
    /// background where target and CSS pixels differ.
    var inset: Bool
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

  /// The shadow's rectangle: the box grown by the spread, snapped to target pixels as WebKit
  /// snaps it, and moved by the offset.
  static func shadowRect(of item: LDTXWebWidgetItem, scale: Float) -> SIMD4<Float> {
    let spread = item.shadow.3
    let grow =
      spread < 0
      ? SIMD2(max(spread, -item.w / 2), max(spread, -item.h / 2)) : SIMD2(spread, spread)
    let low = SIMD2(item.x, item.y) - grow
    let high = SIMD2(item.x + item.w, item.y + item.h) + grow
    let snap = { (value: SIMD2<Float>) in (value * scale).rounded(.toNearestOrAwayFromZero) / scale }
    let size = snap(high) - snap(low)
    let origin = snap(low + SIMD2(item.shadow.1, item.shadow.2))
    return SIMD4(origin.x, origin.y, size.x, size.y)
  }

  /// The rectangle a shadow item can draw over, in its own CSS pixels.
  static func reach(of item: LDTXWebWidgetItem, scale: Float) -> SIMD4<Float> {
    let rect = shadowRect(of: item, scale: scale)
    let edge = edge(blur: item.shadow.0)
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
    let rect = Self.shadowRect(of: item, scale: scale)
    guard rect.z > 0, rect.w > 0 else { return nil }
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
    let key = Key(
      color: color, blur: min(item.shadow.0, 128),
      shadow: SIMD4(rect.x - base.x, rect.y - base.y, rect.z, rect.w),
      hole: SIMD4(item.x - base.x, item.y - base.y, item.w, item.h), scale: factor,
      inset: parse(list.string(item.border) ?? "").alpha >= 1 && factor != SIMD2(1, 1),
      width: Int(size.x), height: Int(size.y))
    let canvasRect = SIMD4(origin.x, origin.y, size.x, size.y) / scale
    if let texture = textures[key] {
      order.removeAll { $0 == key }
      order.append(key)
      return Drawing(texture: texture, rect: canvasRect)
    }
    guard let texture = draw(key, color: Self.cgColor(parse(color))) else { return nil }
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
  /// sums in a sliding window, edges repeated, divided in 17.15 fixed point.
  static func blur(_ alpha: inout [UInt8], width: Int, height: Int, blur: Float) {
    let lobes = lobes(blur: blur)
    var line: [Int] = []
    var next: [Int] = []
    for (count, lines, step, stride) in [(width, height, 1, width), (height, width, width, 1)] {
      line = [Int](repeating: 0, count: count)
      next = line
      for index in 0..<lines {
        let start = index * stride
        for i in 0..<count { line[i] = Int(alpha[start + i * step]) }
        for (left, right) in lobes {
          let pixels = left + 1 + right
          let inverse = ((1 << 15) + pixels - 1) / pixels
          var sum = 0
          for j in -left...right { sum += line[min(max(j, 0), count - 1)] }
          for i in 0..<count {
            next[i] = (sum * inverse) >> 15
            sum += line[min(i + right + 1, count - 1)] - line[max(i - left, 0)]
          }
          swap(&line, &next)
        }
        for i in 0..<count { alpha[start + i * step] = UInt8(line[i]) }
      }
    }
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
      context.addRect(hole)
      context.setShouldAntialias(false)
      context.clip(using: .evenOdd)
      context.setShouldAntialias(true)
      let shadow = CGRect(
        x: CGFloat(key.shadow.x), y: CGFloat(key.shadow.y), width: CGFloat(key.shadow.z),
        height: CGFloat(key.shadow.w))
      let edge = CGFloat(Self.edge(blur: key.blur))
      let side = 1 + 4 * Int(edge)
      let bounds = shadow.insetBy(dx: -edge, dy: -edge)
      if CGFloat(side) <= shadow.width, CGFloat(side) <= shadow.height,
        CGFloat(side * side) <= bounds.width * bounds.height
      {
        return Self.drawTiled(
          into: context, bounds: bounds, edge: edge, side: side, blur: key.blur, color: color)
      }
      return Self.drawLayer(
        into: context, shadow: shadow, bounds: bounds, edge: edge, blur: key.blur, color: color)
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

  /// `ShadowBlur::drawRectShadowWithTiling`: a template of a square `side` pixels wide, its
  /// shadow blurred and colored, drawn as eight pieces around a center filled with the color.
  private static func drawTiled(
    into context: CGContext, bounds: CGRect, edge: CGFloat, side: Int, blur: Float,
    color: CGColor
  ) -> Bool {
    let inset = Int(edge)
    var alpha = [UInt8](repeating: 0, count: side * side)
    for y in inset..<(side - inset) {
      for x in inset..<(side - inset) { alpha[y * side + x] = 255 }
    }
    Self.blur(&alpha, width: side, height: side, blur: blur)
    var pixels = [UInt8](repeating: 0, count: side * side * 4)
    for i in 0..<alpha.count { pixels[i * 4 + 3] = alpha[i] }
    let template = pixels.withUnsafeMutableBytes { buffer -> CGImage? in
      guard let template = Self.context(buffer.baseAddress, width: side, height: side) else {
        return nil
      }
      template.setBlendMode(.sourceIn)
      template.setFillColor(color)
      template.fill(CGRect(x: 0, y: 0, width: side, height: side))
      return template.makeImage()
    }
    guard let template else { return false }
    let slice = 2 * edge
    let size = CGFloat(side)
    let center = bounds.insetBy(dx: slice, dy: slice)
    if center.width > 0, center.height > 0 {
      context.setFillColor(color)
      context.fill(center)
    }
    let pieces: [(CGRect, CGRect)] = [
      (
        CGRect(x: slice, y: 0, width: 1, height: slice),
        CGRect(x: center.minX, y: center.minY - slice, width: center.width, height: slice)
      ),
      (
        CGRect(x: slice, y: size - slice, width: 1, height: slice),
        CGRect(x: center.minX, y: center.maxY, width: center.width, height: slice)
      ),
      (
        CGRect(x: 0, y: slice, width: slice, height: 1),
        CGRect(x: center.minX - slice, y: center.minY, width: slice, height: center.height)
      ),
      (
        CGRect(x: size - slice, y: slice, width: slice, height: 1),
        CGRect(x: center.maxX, y: center.minY, width: slice, height: center.height)
      ),
      (
        CGRect(x: 0, y: 0, width: slice, height: slice),
        CGRect(x: center.minX - slice, y: center.minY - slice, width: slice, height: slice)
      ),
      (
        CGRect(x: size - slice, y: 0, width: slice, height: slice),
        CGRect(x: center.maxX, y: center.minY - slice, width: slice, height: slice)
      ),
      (
        CGRect(x: size - slice, y: size - slice, width: slice, height: slice),
        CGRect(x: center.maxX, y: center.maxY, width: slice, height: slice)
      ),
      (
        CGRect(x: 0, y: size - slice, width: slice, height: slice),
        CGRect(x: center.minX - slice, y: center.maxY, width: slice, height: slice)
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
    into context: CGContext, shadow: CGRect, bounds: CGRect, edge: CGFloat, blur: Float,
    color: CGColor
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
      layer.fill(CGRect(x: edge, y: edge, width: shadow.width, height: shadow.height))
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
