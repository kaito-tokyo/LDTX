// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidgetWire
import Metal
import simd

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
    /// The horizontal and vertical radii in target pixels.
    var radius: SIMD2<Float>
    var width: Int32
    var height: Int32
    /// For a border ring, its width in target pixels and the inner radii; 0 for a filled rounded
    /// rectangle.
    var border: Int32 = 0
    var innerRadius: SIMD2<Float> = .zero
    /// The target pixels per canvas pixel, whose transform Core Graphics fills the path under.
    var scale: Float
    /// Under a translation or scale (H58): the item's scale on each axis, and where the box lies
    /// in the mask, in target pixels; the box fills the mask otherwise.
    var stretch = SIMD2<Float>(1, 1)
    var origin = SIMD2<Float>.zero
    var size = SIMD2<Float>.zero
    /// How far the filled box is inset in the mask, in the item's local target pixels: a
    /// background shrunk under an opaque border (H59).
    var shrink: Float = 0
    /// For a clip with corners of different radii, each corner's radius in target pixels (top
    /// left, top right, bottom right, bottom left), which replace `radius`; zero otherwise.
    var corners = SIMD4<Float>.zero
  }

  /// The masks one item reads: its fill, its border ring, how far the fill is inset from the
  /// snapped box, in target pixels, and whether the box is drawn as a layer clipped by the fill.
  struct Request: Hashable {
    var fill: Key
    var ring: Key?
    var inset: Int32
    var layer = false
  }

  /// Mirrors WebWidgetItemMasks in the shaders: atlas texels (x, y, width, height) of the fill
  /// and ring masks, zero when absent, the fill's inset in `inset.x`, and 1 in `inset.y` for a
  /// box drawn as a layer; and the atlas texels of a rounded clip's mask with the clip's box in
  /// target pixels (left, top, right, bottom).
  struct Slots {
    var fill: SIMD4<Int32> = .zero
    var ring: SIMD4<Int32> = .zero
    var inset: SIMD4<Int32> = .zero
    var clip: SIMD4<Int32> = .zero
    var clipBox: SIMD4<Int32> = .zero
  }

  /// A rounded clip's mask: the clip's box in target pixels, rounded to whole pixels, filled with
  /// its radii by Core Graphics as WebKit clips to it (H110). Nil for a clip without corners or
  /// too large a mask, which the shaders cover by sampling.
  struct Clip: Hashable {
    var key: Key
    var box: SIMD4<Int32>
  }

  static func clip(of item: LDTXWebWidgetItem, scale: Float) -> Clip? {
    let radii = SIMD4(item.clipRadii.0, item.clipRadii.1, item.clipRadii.2, item.clipRadii.3)
    guard item.hasClip != 0, radii.max() > 0, scale > 0 else { return nil }
    let left = (item.clip.0 * scale).rounded()
    let top = (item.clip.1 * scale).rounded()
    let right = ((item.clip.0 + item.clip.2) * scale).rounded()
    let bottom = ((item.clip.1 + item.clip.3) * scale).rounded()
    guard abs(left) < 1e7, abs(top) < 1e7, abs(right) < 1e7, abs(bottom) < 1e7,
      var key = key(
        radius: SIMD2(repeating: radii.max() * scale), width: right - left,
        height: bottom - top, scale: scale)
    else { return nil }
    if radii.min() != radii.max() {
      // Radii that overlap shrink by one factor, as CSS shrinks them.
      let width = right - left
      let height = bottom - top
      var factor: Float = 1
      for (a, b, side) in [
        (radii.x, radii.y, width), (radii.w, radii.z, width),
        (radii.x, radii.w, height), (radii.y, radii.z, height),
      ] where a + b > 0 {
        factor = min(factor, side / ((a + b) * scale))
      }
      key.radius = SIMD2(repeating: radii.max() * scale * factor)
      key.corners = radii * scale * factor
    }
    return Clip(key: key, box: SIMD4(Int32(left), Int32(top), Int32(right), Int32(bottom)))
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
  /// nil for any other item, which keeps the distance field. Under an opaque border, WebKit
  /// shrinks the background by a target pixel so that its edge doesn't bleed through. Under a
  /// translucent one over a background, it paints both into a layer clipped by the box's path,
  /// which the shader models from the unshrunk fill mask (H53).
  ///
  /// WebKit scales a box's radii on each axis by how much snapping resized the box (H52).
  static func request(
    of item: LDTXWebWidgetItem, fillAlpha: Float = 0, borderAlpha: Float, scale: Float
  ) -> Request? {
    let box = item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
    guard box || item.kind == UInt8(LDTXWebWidgetItemKindImage.rawValue), item.radius > 0,
      item.m.1 == 0, item.m.2 == 0, item.m.0 > 0, item.m.3 > 0, scale > 0
    else { return nil }
    let identity = item.m.0 == 1 && item.m.3 == 1 && item.m.4 == 0 && item.m.5 == 0
    let left = (item.x * scale).rounded()
    let top = (item.y * scale).rounded()
    let width = ((item.x + item.w) * scale).rounded() - left
    let height = ((item.y + item.h) * scale).rounded() - top
    guard width >= 1, height >= 1 else { return nil }
    // WebKit keeps a radius in layout units of 1/64 CSS pixel, and shrinks one that doesn't fit.
    // Elliptical corners shrink both radii by one factor, as CSS scales overlapping ones (H206).
    var css = SIMD2(repeating: min((item.radius * 64).rounded(.down) / 64, item.w / 2, item.h / 2))
    if box, item.radiusY > 0 {
      let layout = (SIMD2(item.radius, item.radiusY) * 64).rounded(.down) / 64
      css = layout * min(1, item.w / 2 / layout.x, item.h / 2 / layout.y)
    }
    // Target pixels per CSS pixel of the box on each axis, once snapped.
    let stretch = SIMD2(width / item.w, height / item.h)
    let radius = css * stretch
    let borderWidth = box ? max(item.borderWidth, 0) : 0
    let border = (borderWidth * scale).rounded()
    // A border thinner than half a target pixel is not modeled.
    if borderWidth > 0, border == 0 { return nil }
    guard identity else {
      // Corners of different radii under a transform keep the distance field.
      guard border == 0 || borderAlpha > 0,
        item.radii.0 + item.radii.1 + item.radii.2 + item.radii.3 == 0
      else { return nil }
      return aligned(
        item, left: left, top: top, width: width, height: height, radius: radius, border: border,
        layer: border > 0 && borderAlpha < 1 && fillAlpha > 0, scale: scale)
    }
    guard border == 0 else {
      // Without a background there is nothing to bleed, and the ring is filled on its own. Over
      // a background sent apart, WebKit's layer covers the outer edge pixels twice (H121).
      let layer = borderAlpha < 1 && (fillAlpha > 0 || item.layered != 0)
      let inset: Float = layer ? 0 : 1
      guard borderAlpha > 0,
        let fill = key(
          radius: radius, width: width - 2 * inset, height: height - 2 * inset, scale: scale)
      else { return nil }
      // The inner radii are the scaled outer radii less the border width (H53).
      let inner = simd_max(radius - border, .zero)
      let innerWidth = width - 2 * border
      let innerHeight = height - 2 * border
      let innerRadius =
        innerWidth > 0 && innerHeight > 0 ? fit(inner, innerWidth, innerHeight) : .zero
      guard
        let ring = key(
          radius: radius, width: width, height: height, border: border,
          innerRadius: innerRadius, scale: scale)
      else { return nil }
      return Request(fill: fill, ring: ring, inset: Int32(inset), layer: layer)
    }
    guard var fill = key(radius: radius, width: width, height: height, scale: scale) else {
      return nil
    }
    // Corners of different radii, each kept in layout units and shrunk by one factor where they
    // overlap, filled with WebKit's Bézier corners (H112).
    let radii = SIMD4(item.radii.0, item.radii.1, item.radii.2, item.radii.3)
    if radii.max() > 0, box {
      let css = (radii * 64).rounded(.down) / 64
      var factor: Float = 1
      for (a, b, side) in [
        (css.x, css.y, item.w), (css.w, css.z, item.w), (css.x, css.w, item.h),
        (css.y, css.z, item.h),
      ] where a + b > 0 {
        factor = min(factor, side / (a + b))
      }
      fill.corners = css * factor * stretch.x
      fill.radius = SIMD2(repeating: fill.corners.max())
    }
    return Request(fill: fill, ring: nil, inset: 0)
  }

  /// The masks of a box under a translation or scale without rotation, whose snapped local box
  /// is `left`, `top`, `width` × `height` target pixels. WebKit fills its rounded path under the
  /// item's transform, so its edges and corners lie between pixels. A mask holds the box at its
  /// offset within its first pixel, shortened by whole pixels in the middle, so that its far edges
  /// lie at the same offsets within their pixels as the box's (H58). A border's ring and the
  /// background shrunk under it are filled in masks of the same frame, the background shrunk in
  /// the item's local target pixels (H59).
  private static func aligned(
    _ item: LDTXWebWidgetItem, left: Float, top: Float, width: Float, height: Float,
    radius: SIMD2<Float>, border: Float, layer: Bool, scale: Float
  ) -> Request? {
    let stretch = SIMD2(item.m.0, item.m.3)
    let low = SIMD2(left, top) * stretch + SIMD2(item.m.4, item.m.5) * scale
    let size = SIMD2(width, height) * stretch
    guard size.min() >= 1, low.x.isFinite, low.y.isFinite else { return nil }
    let local = fit(radius, width, height)
    let outer = local * stretch
    guard outer.min() >= 1.0 / 64 else { return nil }
    let origin = low - low.rounded(.down)
    let side = 2 * simd_max(outer.rounded(.up), (border * stretch).rounded(.up)) + 3
    let cut = simd_max(size - side, .zero).rounded(.down)
    let drawn = size - cut
    let pixels = (origin + drawn).rounded(.up)
    guard pixels.max() <= Float(Self.maximumSide) else { return nil }
    let fill = Key(
      radius: outer, width: Int32(pixels.x), height: Int32(pixels.y), scale: scale,
      stretch: stretch, origin: origin, size: drawn, shrink: border > 0 && !layer ? 1 : 0)
    guard border > 0 else { return Request(fill: fill, ring: nil, inset: 0) }
    // The inner radii are the outer radii less the border width (H53), in local pixels.
    let innerWidth = width - 2 * border
    let innerHeight = height - 2 * border
    let inner =
      innerWidth > 0 && innerHeight > 0
      ? fit(simd_max(local - border, .zero), innerWidth, innerHeight) * stretch : .zero
    var ring = fill
    ring.shrink = 0
    ring.border = Int32(border)
    ring.innerRadius = inner
    return Request(fill: fill, ring: ring, inset: 0, layer: layer)
  }

  /// The mask of a box `width` × `height` target pixels: as large as the box, or past its corners
  /// and the border's inner corners by a pixel on each side.
  private static func key(
    radius: SIMD2<Float>, width: Float, height: Float, border: Float = 0,
    innerRadius: SIMD2<Float> = .zero, scale: Float
  ) -> Key? {
    guard width >= 1, height >= 1 else { return nil }
    let radius = fit(radius, width, height)
    guard radius.min() >= 1.0 / 64 else { return nil }
    let side = 2 * simd_max(radius.rounded(.up), SIMD2(repeating: border)) + 2
    let key = Key(
      radius: radius, width: Int32(min(width, side.x)), height: Int32(min(height, side.y)),
      border: Int32(border), innerRadius: innerRadius, scale: scale)
    guard key.width <= Self.maximumSide, key.height <= Self.maximumSide else { return nil }
    return key
  }

  /// `radius` shrunk by one factor until it fits a box `width` × `height`, as CSS and WebKit
  /// shrink radii that overlap.
  private static func fit(_ radius: SIMD2<Float>, _ width: Float, _ height: Float) -> SIMD2<Float> {
    var factor: Float = 1
    if radius.x > 0 { factor = min(factor, width / 2 / radius.x) }
    if radius.y > 0 { factor = min(factor, height / 2 / radius.y) }
    return radius * factor
  }

  /// The atlas slots of each request's masks, all in `texture`; zero for a request that is nil or
  /// doesn't fit, whose item keeps the distance field.
  func slots(for requests: [Request?], clips: [Clip?] = []) -> [Slots] {
    var result: [Slots] = []
    for attempt in 0..<2 {
      let start = generation
      result = requests.enumerated().map { index, request in
        var slots = Slots()
        if index < clips.count, let clip = clips[index],
          let mask = slot(for: clip.key, replacing: attempt == 0)
        {
          slots.clip = mask
          slots.clipBox = clip.box
        }
        guard let request,
          let fill = slot(for: request.fill, replacing: attempt == 0)
        else { return slots }
        slots.inset = SIMD4(request.inset, request.layer ? 1 : 0, 0, 0)
        slots.fill = fill
        guard let key = request.ring else { return slots }
        guard let ring = slot(for: key, replacing: attempt == 0) else {
          slots.fill = .zero
          slots.inset = .zero
          return slots
        }
        slots.ring = ring
        return slots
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

  /// A rectangle with a radius per corner (top left, top right, bottom right, bottom left), with
  /// WebKit's Bézier corners: control points 0.447715 of the radius from each corner's ends.
  static func roundedRect(_ rect: CGRect, radii: SIMD4<Float>) -> CGPath {
    let k: CGFloat = 0.447715
    let (tl, tr, br, bl) = (CGFloat(radii.x), CGFloat(radii.y), CGFloat(radii.z), CGFloat(radii.w))
    let path = CGMutablePath()
    path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
    if tr > 0 {
      path.addCurve(
        to: CGPoint(x: rect.maxX, y: rect.minY + tr),
        control1: CGPoint(x: rect.maxX - tr * k, y: rect.minY),
        control2: CGPoint(x: rect.maxX, y: rect.minY + tr * k))
    }
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
    if br > 0 {
      path.addCurve(
        to: CGPoint(x: rect.maxX - br, y: rect.maxY),
        control1: CGPoint(x: rect.maxX, y: rect.maxY - br * k),
        control2: CGPoint(x: rect.maxX - br * k, y: rect.maxY))
    }
    path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
    if bl > 0 {
      path.addCurve(
        to: CGPoint(x: rect.minX, y: rect.maxY - bl),
        control1: CGPoint(x: rect.minX + bl * k, y: rect.maxY),
        control2: CGPoint(x: rect.minX, y: rect.maxY - bl * k))
    }
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
    if tl > 0 {
      path.addCurve(
        to: CGPoint(x: rect.minX + tl, y: rect.minY),
        control1: CGPoint(x: rect.minX, y: rect.minY + tl * k),
        control2: CGPoint(x: rect.minX + tl * k, y: rect.minY))
    }
    path.closeSubpath()
    return path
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
      // The path is in the item's local canvas pixels, under its scale, as WebKit fills it.
      let scale = CGFloat(key.scale)
      let sx = scale * CGFloat(key.stretch.x)
      let sy = scale * CGFloat(key.stretch.y)
      context.translateBy(x: CGFloat(key.origin.x), y: CGFloat(height) - CGFloat(key.origin.y))
      context.scaleBy(x: sx, y: -sy)
      // Radii already fit their rectangle; the clamp only guards Core Graphics' precondition.
      func addRoundedRect(_ rect: CGRect, radius: SIMD2<Float>) {
        let width = min(max(CGFloat(radius.x) / sx, 0), rect.width / 2)
        let height = min(max(CGFloat(radius.y) / sy, 0), rect.height / 2)
        context.addPath(
          CGPath(roundedRect: rect, cornerWidth: width, cornerHeight: height, transform: nil))
      }
      let drawn = key.size == .zero ? SIMD2(Float(width), Float(height)) : key.size
      let shrink = CGFloat(key.shrink) / scale
      let rect = CGRect(x: 0, y: 0, width: CGFloat(drawn.x) / sx, height: CGFloat(drawn.y) / sy)
        .insetBy(dx: shrink, dy: shrink)
      if key.corners != .zero {
        context.addPath(Self.roundedRect(rect, radii: key.corners / Float(sx)))
      } else {
        addRoundedRect(rect, radius: key.radius)
      }
      let inset = CGFloat(key.border) / scale
      if key.border > 0, rect.width > 2 * inset, rect.height > 2 * inset {
        addRoundedRect(rect.insetBy(dx: inset, dy: inset), radius: key.innerRadius)
      }
      context.setFillColor(CGColor(gray: 0, alpha: 1))
      context.fillPath(using: .evenOdd)
      return true
    }
    return drawn ? bytes : nil
  }
}
