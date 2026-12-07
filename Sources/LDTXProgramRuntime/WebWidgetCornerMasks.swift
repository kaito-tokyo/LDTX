// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidgetWire
import Metal

/// Rounded-rectangle coverage rasterized by Core Graphics, which WebKit fills rounded boxes,
/// their borders and rounded images with (H49, H50).
///
/// An untransformed box is snapped to whole target pixels, so only its corners depend on the
/// radius. A mask is a small rounded rectangle, or a border ring, with the box's radius, at most
/// two radii and two pixels wide on each axis; the shaders read its corners at the box's corners
/// and its middle row or column along the straight edges. Masks are packed into one R8 atlas,
/// which is replaced when it fills.
final class WebWidgetCornerMasks {
  static let atlasSize = 1_024
  /// The longest side of one mask; a larger radius keeps the shader's distance field.
  static let maximumSide = 256

  struct Key: Hashable {
    /// The radius in target pixels, in 1/64 steps.
    var radius: Int32
    var width: Int32
    var height: Int32
    /// For a border ring, its width in target pixels and the inner radius in 1/64 steps; 0 for
    /// a filled rounded rectangle.
    var border: Int32 = 0
    var innerRadius: Int32 = 0
    /// The target pixels per canvas pixel, whose transform Core Graphics fills the path under.
    var scale: Float
  }

  /// The masks one item reads: its fill, its border ring, and how far the fill is inset from the
  /// snapped box, in target pixels.
  struct Request: Hashable {
    var fill: Key
    var ring: Key?
    var inset: Int32
  }

  /// Mirrors WebWidgetItemMasks in the shaders: atlas texels (x, y, width, height) of the fill
  /// and ring masks, zero when absent, and the fill's inset in `inset.x`.
  struct Slots {
    var fill: SIMD4<Int32> = .zero
    var ring: SIMD4<Int32> = .zero
    var inset: SIMD4<Int32> = .zero
  }

  private let device: MTLDevice
  private(set) var texture: MTLTexture?
  private var slots: [Key: SIMD4<Int32>] = [:]
  private var x = 0
  private var y = 0
  private var shelfHeight = 0
  private(set) var generation = 0

  init(device: MTLDevice) {
    self.device = device
  }

  var count: Int { slots.count }

  /// The masks for a rounded box or image without a transform, snapped as the shaders snap it;
  /// nil for any other item, which keeps the distance field. A border must be opaque: WebKit
  /// draws a translucent one otherwise. Under an opaque border, WebKit shrinks the background by
  /// a target pixel so that its edge doesn't bleed through.
  static func request(
    of item: LDTXWebWidgetItem, borderAlpha: Float, scale: Float
  ) -> Request? {
    let box = item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
    guard box || item.kind == UInt8(LDTXWebWidgetItemKindImage.rawValue), item.radius > 0,
      item.m.0 == 1, item.m.1 == 0, item.m.2 == 0, item.m.3 == 1, item.m.4 == 0, item.m.5 == 0,
      scale > 0
    else { return nil }
    let left = (item.x * scale).rounded()
    let top = (item.y * scale).rounded()
    let width = ((item.x + item.w) * scale).rounded() - left
    let height = ((item.y + item.h) * scale).rounded() - top
    guard width >= 1, height >= 1 else { return nil }
    // WebKit keeps a radius in layout units of 1/64 CSS pixel, and shrinks one that doesn't fit.
    let css = min((item.radius * 64).rounded(.down) / 64, item.w / 2, item.h / 2)
    let radius = min(css * scale, width / 2, height / 2)
    let borderWidth = box ? max(item.borderWidth, 0) : 0
    let border = (borderWidth * scale).rounded()
    // A border thinner than half a target pixel is not modeled.
    if borderWidth > 0, border == 0 { return nil }
    guard border == 0 else {
      guard borderAlpha == 1,
        let fill = key(radius: radius, width: width - 2, height: height - 2, scale: scale)
      else { return nil }
      let inner = max(css - borderWidth, 0) * scale
      let innerWidth = width - 2 * border
      let innerHeight = height - 2 * border
      let innerRadius =
        innerWidth > 0 && innerHeight > 0
        ? min(inner, innerWidth / 2, innerHeight / 2) : 0
      guard
        let ring = key(
          radius: radius, width: width, height: height, border: border,
          innerRadius: innerRadius, scale: scale)
      else { return nil }
      return Request(fill: fill, ring: ring, inset: 1)
    }
    guard let fill = key(radius: radius, width: width, height: height, scale: scale) else {
      return nil
    }
    return Request(fill: fill, ring: nil, inset: 0)
  }

  /// The mask of a box `width` × `height` target pixels: as large as the box, or past its corners
  /// and the border's inner corners by a pixel on each side.
  private static func key(
    radius: Float, width: Float, height: Float, border: Float = 0, innerRadius: Float = 0,
    scale: Float
  ) -> Key? {
    guard width >= 1, height >= 1 else { return nil }
    let radius = min(radius, width / 2, height / 2)
    let steps = (radius * 64).rounded()
    guard steps >= 1 else { return nil }
    let side = 2 * max((steps / 64).rounded(.up), border) + 2
    let key = Key(
      radius: Int32(steps), width: Int32(min(width, side)), height: Int32(min(height, side)),
      border: Int32(border), innerRadius: Int32((innerRadius * 64).rounded()), scale: scale)
    guard key.width <= Self.maximumSide, key.height <= Self.maximumSide else { return nil }
    return key
  }

  /// The atlas slots of each request's masks, all in `texture`; zero for a request that is nil or
  /// doesn't fit, whose item keeps the distance field.
  func slots(for requests: [Request?]) -> [Slots] {
    var result: [Slots] = []
    for attempt in 0..<2 {
      let start = generation
      result = requests.map { request in
        guard let request,
          let fill = slot(for: request.fill, replacing: attempt == 0)
        else { return Slots() }
        guard let key = request.ring else {
          return Slots(fill: fill, inset: SIMD4(request.inset, 0, 0, 0))
        }
        guard let ring = slot(for: key, replacing: attempt == 0) else { return Slots() }
        return Slots(fill: fill, ring: ring, inset: SIMD4(request.inset, 0, 0, 0))
      }
      // A mask that replaced the atlas leaves the earlier slots in the old one: place them again.
      if generation == start { break }
    }
    return result
  }

  private func slot(for key: Key, replacing: Bool) -> SIMD4<Int32>? {
    if let slot = slots[key] { return slot }
    let width = Int(key.width)
    let height = Int(key.height)
    if x + width > Self.atlasSize {
      x = 0
      y += shelfHeight
      shelfHeight = 0
    }
    if texture == nil || y + height > Self.atlasSize {
      guard replacing || texture == nil else { return nil }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: Self.atlasSize, height: Self.atlasSize, mipmapped: false)
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let fresh = device.makeTexture(descriptor: descriptor) else { return nil }
      texture = fresh
      generation += 1
      slots.removeAll()
      x = 0
      y = 0
      shelfHeight = 0
    }
    guard let texture, let bytes = Self.rasterize(key) else { return nil }
    bytes.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(x, y, width, height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: width)
    }
    let slot = SIMD4(Int32(x), Int32(y), key.width, key.height)
    slots[key] = slot
    x += width
    shelfHeight = max(shelfHeight, height)
    return slot
  }

  /// The coverage of the key's rounded rectangle, or of its border ring as the even-odd fill of
  /// the outer and inner rounded rectangles, filled by Core Graphics in a top-down context scaled
  /// to target pixels as WebKit fills them, one byte per pixel from the top row.
  static func rasterize(_ key: Key) -> [UInt8]? {
    let width = Int(key.width)
    let height = Int(key.height)
    var bytes = [UInt8](repeating: 0, count: width * height)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
      else { return false }
      let scale = CGFloat(key.scale)
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: scale, y: -scale)
      func addRoundedRect(_ rect: CGRect, radius: CGFloat) {
        let corner = min(max(radius, 0), rect.width / 2, rect.height / 2)
        context.addPath(
          CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
      }
      let rect = CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
      addRoundedRect(rect, radius: CGFloat(key.radius) / 64 / scale)
      let inset = CGFloat(key.border) / scale
      if key.border > 0, rect.width > 2 * inset, rect.height > 2 * inset {
        addRoundedRect(
          rect.insetBy(dx: inset, dy: inset), radius: CGFloat(key.innerRadius) / 64 / scale)
      }
      context.setFillColor(CGColor(gray: 0, alpha: 1))
      context.fillPath(using: .evenOdd)
      return true
    }
    return drawn ? bytes : nil
  }
}
