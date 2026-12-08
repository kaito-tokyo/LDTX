// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Linear gradients drawn by Core Graphics, as WebKit draws them, into textures of the target
/// pixels their boxes cover (H113). Core Graphics dithers a gradient by its position in the box
/// alone, so a box drawn on its own has the pixels WebKit gives it. Textures are kept for the
/// gradients drawn most recently.
final class WebWidgetGradients {
  /// The most gradient textures kept.
  static let capacity = 32
  /// The largest side of a gradient texture.
  static let maximumSide = 4_096

  struct Key: Hashable {
    var stops: String
    var width: Int
    var height: Int
    /// The gradient line in texture pixels.
    var line: SIMD4<Float>
    /// The item's box in texture pixels: left, top, right, bottom.
    var box: SIMD4<Float>
    /// A tiled gradient along an axis, as WebKit paints it through a pattern: whether its strip
    /// repeats down the rows (1) or across the columns (0), the tile's origin in texture pixels,
    /// and the strip's depth, one CSS pixel (H123).
    var strip: SIMD4<Int>? = nil
    /// Whether `line` is a radial gradient's center and horizontal and vertical radii (H124).
    var radial = false
    /// Whether `line` is a conic gradient's center, starting angle and the ratio of its vertical
    /// scale to its horizontal one (H125).
    var conic = false
    /// A conic gradient's texture origin among the target pixels and the target's height, where
    /// Core Graphics draws it in the target's device coordinates, as WebKit draws it in its
    /// layer's: the conic's angles depend on where it lies among them (H125).
    var origin = SIMD2<Float>.zero
    var targetHeight = 0
    /// Under a rotation or skew, the item's map into texture pixels: its linear part, scaled to
    /// device pixels, and its translation. `line` and `box` are then in the item's own
    /// coordinates (H133).
    var transform: SIMD4<Float>? = nil
    var offset = SIMD2<Float>.zero
    /// A rounded box's corner radii in the item's coordinates (top left, top right, bottom right,
    /// bottom left), and the scale from them to `box`'s units, which is 1 under a `transform`
    /// (H135).
    var corners = SIMD4<Float>.zero
    var cornerScale = SIMD2<Float>(1, 1)
    /// A box of one opaque color, its first stop's, filled once through `transform` as WebKit
    /// fills a rotated box (H170).
    var solid = false
    /// A solid box's square border: its width in the item's units, snapped to target pixels,
    /// and its straight color (H172).
    var borderWidth: Float = 0
    var borderColor = SIMD4<Float>.zero
    /// A target pixel in the item's units, by which a rounded background shrinks under an opaque
    /// border (H172).
    var pixel: Float = 0
  }

  /// A gradient's texture, and the canvas rectangle of whole target pixels it covers when it is
  /// drawn without the item's transform.
  struct Drawing {
    var texture: MTLTexture
    var rect: SIMD4<Float>?
  }

  private let device: MTLDevice
  private var textures: [Key: MTLTexture] = [:]
  private var order: [Key] = []

  init(device: MTLDevice) {
    self.device = device
  }

  var count: Int { textures.count }

  /// The texture of a gradient item. It covers the target pixels the box touches, the box drawn
  /// at its place among them, as WebKit draws it in device pixels, under a rotation or skew
  /// through the item's map (H133). Nil for stops that don't parse. A conic one is drawn where
  /// it lies in a target `targetHeight` pixels high (H125).
  func drawing(
    for item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float,
    targetHeight: Int = 0, solid: String? = nil, color: (String) -> WebWidgetColor
  ) -> Drawing? {
    guard let stops = solid.map({ "\($0) 0;\($0) 1" }) ?? list.string(item.source), item.w > 0,
      item.h > 0
    else { return nil }
    var key: Key
    var rect: SIMD4<Float>?
    if item.m.1 == 0, item.m.2 == 0, item.m.0 > 0, item.m.3 > 0 {
      let sx = item.m.0 * scale
      let sy = item.m.3 * scale
      let left = item.x * sx + item.m.4 * scale
      let top = item.y * sy + item.m.5 * scale
      let right = left + item.w * sx
      let bottom = top + item.h * sy
      guard [left, top, right, bottom].allSatisfy(\.isFinite) else { return nil }
      // Edges within a thousandth of a pixel of whole ones are taken as on them.
      let x0 = (left + 1e-3).rounded(.down)
      let y0 = (top + 1e-3).rounded(.down)
      let x1 = (right - 1e-3).rounded(.up)
      let y1 = (bottom - 1e-3).rounded(.up)
      guard x1 - x0 <= Float(Self.maximumSide), y1 - y0 <= Float(Self.maximumSide) else {
        return nil
      }
      let snap = { (value: Float) in abs(value - value.rounded()) < 1e-3 ? value.rounded() : value }
      let box = SIMD4(snap(left) - x0, snap(top) - y0, snap(right) - x0, snap(bottom) - y0)
      key = Key(
        stops: stops, width: max(Int(x1 - x0), 1), height: max(Int(y1 - y0), 1),
        line: Self.line(
          of: item,
          point: { SIMD2($0 * sx + item.m.4 * scale - x0, $1 * sy + item.m.5 * scale - y0) },
          scale: SIMD2(sx, sy)),
        box: box, radial: item.radial != 0, conic: item.conic != 0,
        origin: item.conic != 0 ? SIMD2(x0, y0) : .zero,
        targetHeight: item.conic != 0 ? max(targetHeight, Int(y1)) : 0,
        corners: Self.corners(of: item), cornerScale: SIMD2(sx, sy))
      // WebKit draws a gradient under a border through a pattern of its padding box as the tile,
      // which along an axis it fills only one CSS pixel deep, so its dither repeats (H123).
      if item.tiled != 0, item.radial == 0, item.conic == 0, box == box.rounded(.toNearestOrEven) {
        let rows = item.gradient.1 == item.gradient.3
        if rows || item.gradient.0 == item.gradient.2 {
          let depth = max(Int((rows ? sy : sx).rounded(.up)), 1)
          key.strip = SIMD4(rows ? 1 : 0, Int(box.x), Int(box.y), depth)
        }
      }
      rect = SIMD4(x0, y0, x1 - x0, y1 - y0) / scale
    } else {
      // Under a rotation or skew, the texture covers the target pixels the box touches, and the
      // gradient is drawn there through the item's map, as WebKit draws it in device pixels
      // (H133).
      let linear = SIMD4(item.m.0, item.m.1, item.m.2, item.m.3) * scale
      let shift = SIMD2(item.m.4, item.m.5) * scale
      let corners = [
        (item.x, item.y), (item.x + item.w, item.y), (item.x, item.y + item.h),
        (item.x + item.w, item.y + item.h),
      ].map {
        SIMD2(linear.x * $0.0 + linear.z * $0.1, linear.y * $0.0 + linear.w * $0.1) + shift
      }
      let low = corners.reduce(corners[0]) { pointwiseMin($0, $1) }
      let high = corners.reduce(corners[0]) { pointwiseMax($0, $1) }
      guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite,
        linear.x * linear.w - linear.y * linear.z != 0
      else { return nil }
      let x0 = low.x.rounded(.down)
      let y0 = low.y.rounded(.down)
      let x1 = high.x.rounded(.up)
      let y1 = high.y.rounded(.up)
      guard x1 - x0 <= Float(Self.maximumSide), y1 - y0 <= Float(Self.maximumSide) else {
        return nil
      }
      key = Key(
        stops: stops, width: max(Int(x1 - x0), 1), height: max(Int(y1 - y0), 1),
        line: Self.line(of: item, point: { SIMD2($0, $1) }, scale: SIMD2(1, 1)),
        box: SIMD4(item.x, item.y, item.x + item.w, item.y + item.h), radial: item.radial != 0,
        conic: item.conic != 0, origin: item.conic != 0 ? SIMD2(x0, y0) : .zero,
        targetHeight: item.conic != 0 ? max(targetHeight, Int(y1)) : 0,
        transform: linear, offset: shift - SIMD2(x0, y0), corners: Self.corners(of: item),
        solid: solid != nil)
      if solid != nil {
        // A box is filled snapped to target pixels in its own coordinates, as the box shader
        // snaps it, but for an underline part's ends at a gap (H61, H156).
        var low = (SIMD2(item.x, item.y) * scale).rounded(.toNearestOrAwayFromZero) / scale
        var high =
          (SIMD2(item.x + item.w, item.y + item.h) * scale).rounded(.toNearestOrAwayFromZero)
          / scale
        if item.skipsInk & 2 != 0 { low.x = item.x }
        if item.skipsInk & 4 != 0 { high.x = item.x + item.w }
        key.box = SIMD4(low.x, low.y, high.x, high.y)
        // A rounded one keeps its radii in 64ths of a CSS pixel, shrunk to fit, and scales them
        // with the snapped box on each axis, as the box shader does (H49, H171).
        let radii =
          Self.corners(of: item) == .zero ? SIMD4(repeating: item.radius) : Self.corners(of: item)
        key.corners = pointwiseMin(
          (pointwiseMax(radii, .zero) * 64).rounded(.down) / 64,
          SIMD4(repeating: min(item.w, item.h) / 2))
        key.cornerScale = (high - low) / SIMD2(item.w, item.h)
        // A square border, its width snapped to target pixels as the box shader snaps it (H172).
        if item.borderWidth > 0, let border = list.string(item.border) {
          let premultiplied = color(border)
          key.borderWidth =
            (item.borderWidth * scale).rounded(.toNearestOrAwayFromZero) / scale
          key.pixel = 1 / scale
          key.borderColor =
            premultiplied.alpha > 0
            ? SIMD4(
              premultiplied.red / premultiplied.alpha, premultiplied.green / premultiplied.alpha,
              premultiplied.blue / premultiplied.alpha,
              (premultiplied.alpha * 255).rounded() / 255) : .zero
        }
      }
      rect = SIMD4(x0, y0, x1 - x0, y1 - y0) / scale
    }
    if let texture = textures[key] {
      order.removeAll { $0 == key }
      order.append(key)
      return Drawing(texture: texture, rect: rect)
    }
    guard let parsed = Self.stops(stops, color: color),
      let texture = draw(key, stops: parsed)
    else { return nil }
    textures[key] = texture
    order.append(key)
    while order.count > Self.capacity { textures[order.removeFirst()] = nil }
    return Drawing(texture: texture, rect: rect)
  }

  /// A gradient item's line in texture pixels, its points mapped by `point` and its lengths
  /// scaled by `scale`: a linear one's ends, a radial one's center and radii (H124), or a conic
  /// one's center, starting angle and vertical to horizontal scale (H125).
  private static func line(
    of item: LDTXWebWidgetItem, point: (Float, Float) -> SIMD2<Float>, scale: SIMD2<Float>
  ) -> SIMD4<Float> {
    let start = point(item.gradient.0, item.gradient.1)
    if item.radial != 0 {
      return SIMD4(lowHalf: start, highHalf: SIMD2(item.gradient.2, item.gradient.3) * scale)
    }
    if item.conic != 0 {
      return SIMD4(start.x, start.y, item.gradient.2, scale.y / scale.x)
    }
    return SIMD4(lowHalf: start, highHalf: point(item.gradient.2, item.gradient.3))
  }

  /// Straight sRGB colors and their locations, or nil if a stop doesn't parse.
  static func stops(_ string: String, color: (String) -> WebWidgetColor)
    -> [(color: SIMD4<Float>, location: Float)]?
  {
    var result: [(color: SIMD4<Float>, location: Float)] = []
    for part in string.split(separator: ";") {
      guard let space = part.lastIndex(of: " "),
        let location = Float(part[part.index(after: space)...]), location.isFinite
      else { return nil }
      let premultiplied = color(String(part[..<space]))
      let alpha = premultiplied.alpha
      // WebKit keeps an rgba() color's alpha in 8 bits, so a stop at half alpha draws at 128,
      // which Core Graphics doesn't dither (H167).
      let straight =
        alpha > 0
        ? SIMD4(
          premultiplied.red / alpha, premultiplied.green / alpha, premultiplied.blue / alpha,
          (alpha * 255).rounded() / 255)
        : .zero
      result.append((straight, location))
    }
    return result.count >= 2 ? result : nil
  }

  private func draw(_ key: Key, stops: [(color: SIMD4<Float>, location: Float)]) -> MTLTexture? {
    let width = key.width
    let height = key.height
    guard let pixels = pixels(key, stops: stops) else { return nil }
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

  /// A tiled gradient's pixels: its strip filled at the tile's origin, then repeated over the
  /// box (H123).
  private func tiledPixels(
    _ key: Key, strip: SIMD4<Int>, stops: [(color: SIMD4<Float>, location: Float)]
  )
    -> [UInt8]?
  {
    let rows = strip.x == 1
    let (left, top, depth) = (strip.y, strip.z, strip.w)
    let right = Int(key.box.z)
    let bottom = Int(key.box.w)
    let tileWidth = rows ? right - left : depth
    let tileHeight = rows ? depth : bottom - top
    guard tileWidth > 0, tileHeight > 0 else { return nil }
    let origin = SIMD4(Float(left), Float(top), Float(left), Float(top))
    let tile = Key(
      stops: key.stops, width: tileWidth, height: tileHeight, line: key.line - origin,
      box: SIMD4(0, 0, Float(tileWidth), Float(tileHeight)))
    guard let source = pixels(tile, stops: stops) else { return nil }
    var pixels = [UInt8](repeating: 0, count: key.width * key.height * 4)
    for y in top..<bottom {
      let sy = rows ? (y - top) % depth : y - top
      for x in left..<right {
        let sx = rows ? x - left : (x - left) % depth
        let from = (sy * tileWidth + sx) * 4
        let to = (y * key.width + x) * 4
        pixels[to..<to + 4] = source[from..<from + 4]
      }
    }
    return pixels
  }

  /// A conic gradient's pixels, drawn in a context whose device pixels are the target's from its
  /// left edge to its bottom, Core Graphics' device origin, and cut out at the texture (H125).
  private func conicPixels(_ key: Key, stops: [(color: SIMD4<Float>, location: Float)]) -> [UInt8]?
  {
    guard key.targetHeight - Int(key.origin.y) >= key.height, key.line.w > 0,
      stops.allSatisfy({ $0.color.w >= 1 }),
      let gradient = Self.gradient(
        stops, locations: stops.map { min(max($0.location, 0), 1) }, space: Self.space)
    else { return nil }
    return conicPixels(key, gradient: gradient)
  }

  /// A conic gradient of translucent stops drawn as two of opaque stops, of the stops'
  /// premultiplied colors and of their alpha, whose pixels make the premultiplied ones:
  /// interpolating them interpolates the stops premultiplied, as WebKit's private option does
  /// (H130), wherever `draw` draws them (H131).
  private static func twoPasses(
    _ stops: [(color: SIMD4<Float>, location: Float)],
    draw: ([(color: SIMD4<Float>, location: Float)]) -> [UInt8]?
  ) -> [UInt8]? {
    guard
      let colors = draw(
        stops.map {
          (SIMD4(SIMD3($0.color.x, $0.color.y, $0.color.z) * $0.color.w, 1), $0.location)
        }),
      let alphas = draw(stops.map { (SIMD4(SIMD3(repeating: $0.color.w), 1), $0.location) })
    else { return nil }
    var pixels = colors
    for index in stride(from: 0, to: pixels.count, by: 4) {
      let alpha = alphas[index + 3] == 0 ? 0 : alphas[index]
      for channel in 0..<3 { pixels[index + channel] = min(colors[index + channel], alpha) }
      pixels[index + 3] = alpha
    }
    return pixels
  }

  /// The pixels of `gradient` drawn as a conic one for `key`.
  private func conicPixels(_ key: Key, gradient: CGGradient) -> [UInt8]? {
    let left = Int(key.origin.x)
    let top = Int(key.origin.y)
    let width = left + key.width
    let height = key.targetHeight - top
    var frame = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = frame.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: Self.space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      Self.place(context, key, left: CGFloat(left))
      // A quarter turn back about the center, as WebKit draws it, in the context scaled to the
      // box's aspect.
      let shift = key.transform == nil ? CGFloat(left) : 0
      let center = CGPoint(x: CGFloat(key.line.x) + shift, y: CGFloat(key.line.y))
      context.translateBy(x: center.x, y: center.y)
      context.scaleBy(x: 1, y: CGFloat(key.line.w))
      context.rotate(by: -.pi / 2)
      context.translateBy(x: -center.x, y: -center.y)
      // Swift imports it under its C name.
      CGContextDrawConicGradient(context, gradient, center, CGFloat(key.line.z))
      return true
    }
    guard drawn else { return nil }
    var pixels = [UInt8](repeating: 0, count: key.width * key.height * 4)
    for row in 0..<key.height {
      let from = (row * width + left) * 4
      pixels.replaceSubrange(
        row * key.width * 4..<(row + 1) * key.width * 4, with: frame[from..<from + key.width * 4])
    }
    return pixels
  }

  private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

  /// A gradient item's corner radii, zero for square corners.
  private static func corners(of item: LDTXWebWidgetItem) -> SIMD4<Float> {
    SIMD4(item.radii.0, item.radii.1, item.radii.2, item.radii.3)
  }

  /// Maps a flipped context, `left` pixels from the texture, into the item's coordinates under a
  /// rotation or skew and clips it to the box. WebKit clips to the background's box and then
  /// fills the box through a second clip, so its edges are covered twice (H132, H133). Without a
  /// transform it clips to the box once, `left` pixels in, when the box doesn't fill the texture.
  private static func place(_ context: CGContext, _ key: Key, left: CGFloat = 0) {
    let box = key.box
    let rect = CGRect(
      x: CGFloat(box.x), y: CGFloat(box.y), width: CGFloat(box.z - box.x),
      height: CGFloat(box.w - box.y))
    // A rounded box: WebKit clips to its rounded path, then fills its rectangle through a clip of
    // its own (H135). The path is made in the item's units and scaled to the box's.
    if key.corners != .zero {
      if let m = key.transform {
        context.concatenate(
          CGAffineTransform(
            a: CGFloat(m.x), b: CGFloat(m.y), c: CGFloat(m.z), d: CGFloat(m.w),
            tx: CGFloat(key.offset.x) + left, ty: CGFloat(key.offset.y)))
      }
      let shift = key.transform == nil ? left : 0
      let scale = CGAffineTransform(
        a: CGFloat(key.cornerScale.x), b: 0, c: 0, d: CGFloat(key.cornerScale.y),
        tx: rect.minX + shift, ty: rect.minY)
      let local = CGRect(
        x: 0, y: 0, width: rect.width / CGFloat(key.cornerScale.x),
        height: rect.height / CGFloat(key.cornerScale.y))
      var path = WebWidgetShadows.roundedPath(local, radii: key.corners)
      if let scaled = path.copy(using: [scale]) { path = scaled }
      context.clip(to: rect.offsetBy(dx: shift, dy: 0))
      context.addPath(path)
      context.clip()
      context.clip(to: rect.offsetBy(dx: shift, dy: 0))
      return
    }
    if let m = key.transform {
      context.concatenate(
        CGAffineTransform(
          a: CGFloat(m.x), b: CGFloat(m.y), c: CGFloat(m.z), d: CGFloat(m.w),
          tx: CGFloat(key.offset.x) + left, ty: CGFloat(key.offset.y)))
      context.clip(to: rect)
      context.clip(to: rect)
    } else if left != 0 || box != SIMD4(0, 0, Float(key.width), Float(key.height)) {
      context.clip(to: rect.offsetBy(dx: left, dy: 0))
    }
  }

  private func pixels(_ key: Key, stops: [(color: SIMD4<Float>, location: Float)]) -> [UInt8]? {
    if key.solid { return solidPixels(key, color: stops[0].color) }
    if key.conic, !stops.allSatisfy({ $0.color.w >= 1 }) {
      return Self.twoPasses(stops) { pixels(key, stops: $0) }
    }
    if let strip = key.strip { return tiledPixels(key, strip: strip, stops: stops) }
    if key.targetHeight > 0 { return conicPixels(key, stops: stops) }
    let width = key.width
    let height = key.height
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      Self.place(context, key)
      // A conic gradient off whole target pixels is drawn as WebKit draws it, a quarter turn
      // back about its center, in the context scaled to its box's aspect (H125). Translucent
      // stops come here as two passes of opaque ones (H131).
      if key.conic {
        let center = CGPoint(x: CGFloat(key.line.x), y: CGFloat(key.line.y))
        guard key.line.w > 0, stops.allSatisfy({ $0.color.w >= 1 }),
          let gradient = Self.gradient(
            stops, locations: stops.map { min(max($0.location, 0), 1) }, space: space)
        else { return false }
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: CGFloat(key.line.w))
        context.rotate(by: -.pi / 2)
        context.translateBy(x: -center.x, y: -center.y)
        // Swift imports it under its C name.
        CGContextDrawConicGradient(context, gradient, center, CGFloat(key.line.z))
        return true
      }
      // A radial gradient is drawn as WebKit draws it: a circle of the horizontal radius from
      // the center, the context scaled about the center to the vertical radius (H124). The
      // capture sends its locations from 0 to 1.
      if key.radial {
        let center = CGPoint(x: CGFloat(key.line.x), y: CGFloat(key.line.y))
        let radius = CGFloat(key.line.z)
        guard radius > 0, key.line.w > 0 else { return false }
        context.translateBy(x: center.x, y: center.y)
        context.scaleBy(x: 1, y: CGFloat(key.line.w) / radius)
        context.translateBy(x: -center.x, y: -center.y)
        let locations = stops.map { min(max($0.location, 0), 1) }
        if stops.allSatisfy({ $0.color.w >= 1 }) {
          guard let gradient = Self.gradient(stops, locations: locations, space: space) else {
            return false
          }
          context.drawRadialGradient(
            gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        } else {
          guard
            let shading = Ramp(premultiplying: stops, locations: locations).radialShading(
              space: space, center: center, radius: radius)
          else { return false }
          context.drawShading(shading)
        }
        return true
      }
      // Core Graphics takes locations from 0 to 1, so a line whose stops lie beyond its ends
      // is lengthened to them.
      let low = min(stops.first!.location, 0)
      let high = max(stops.last!.location, 1)
      let span = high - low
      guard span > 0 else { return false }
      let head = SIMD2(key.line.x, key.line.y)
      let tail = SIMD2(key.line.z, key.line.w)
      let from = head + (tail - head) * low
      let to = head + (tail - head) * high
      let start = CGPoint(x: CGFloat(from.x), y: CGFloat(from.y))
      let end = CGPoint(x: CGFloat(to.x), y: CGFloat(to.y))
      let locations = stops.map { ($0.location - low) / span }
      if stops.allSatisfy({ $0.color.w >= 1 }) {
        guard let gradient = Self.gradient(stops, locations: locations, space: space) else {
          return false
        }
        context.drawLinearGradient(
          gradient, start: start, end: end,
          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
      } else {
        // WebKit interpolates translucent stops premultiplied; a Core Graphics gradient
        // interpolates them straight. A shading whose function interpolates premultiplied and
        // returns straight colors gives WebKit's pixels.
        let ramp = Ramp(premultiplying: stops, locations: locations)
        guard let shading = ramp.shading(space: space, start: start, end: end) else {
          return false
        }
        context.drawShading(shading)
      }
      return true
    }
    return drawn ? pixels : nil
  }

  /// A rotated or skewed box of one opaque color, filled once through its map as WebKit fills it,
  /// whose edges Core Graphics covers otherwise than by their exact area (H170).
  private func solidPixels(_ key: Key, color: SIMD4<Float>) -> [UInt8]? {
    guard let m = key.transform else { return nil }
    let width = key.width
    let height = key.height
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.concatenate(
        CGAffineTransform(
          a: CGFloat(m.x), b: CGFloat(m.y), c: CGFloat(m.z), d: CGFloat(m.w),
          tx: CGFloat(key.offset.x), ty: CGFloat(key.offset.y)))
      context.setFillColor(
        CGColor(
          srgbRed: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1))
      let rect = CGRect(
        x: CGFloat(key.box.x), y: CGFloat(key.box.y), width: CGFloat(key.box.z - key.box.x),
        height: CGFloat(key.box.w - key.box.y))
      if key.corners == .zero {
        if color.w > 0 { context.fill(rect) }
        // A square border over the background: an opaque one as four sides overlapping at the
        // corners, a translucent one as the ring between its edges (H63, H64, H172).
        let width = CGFloat(key.borderWidth)
        if width > 0, key.borderColor.w > 0 {
          let border = key.borderColor
          context.setFillColor(
            CGColor(
              srgbRed: CGFloat(border.x), green: CGFloat(border.y), blue: CGFloat(border.z),
              alpha: CGFloat(border.w)))
          let inner = rect.insetBy(dx: width, dy: width)
          if border.w >= 1 {
            // Each side in a fill of its own, so their overlapping edges are covered again.
            for side in [
              CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: width),
              CGRect(x: rect.maxX - width, y: rect.minY, width: width, height: rect.height),
              CGRect(x: rect.minX, y: rect.maxY - width, width: rect.width, height: width),
              CGRect(x: rect.minX, y: rect.minY, width: width, height: rect.height),
            ] {
              context.fill(side)
            }
          } else {
            context.addRect(rect)
            if inner.width > 0, inner.height > 0 { context.addRect(inner) }
            context.fillPath(using: .evenOdd)
          }
        }
        return true
      }
      // A rounded box's path, made in the item's units and scaled to the snapped box (H171).
      let scale = CGAffineTransform(
        a: CGFloat(key.cornerScale.x), b: 0, c: 0, d: CGFloat(key.cornerScale.y),
        tx: rect.minX, ty: rect.minY)
      let local = CGRect(
        x: 0, y: 0, width: rect.width / CGFloat(key.cornerScale.x),
        height: rect.height / CGFloat(key.cornerScale.y))
      func rounded(_ inset: SIMD2<Float>, keepingRadii: Bool = false) -> CGPath {
        let path = WebWidgetShadows.roundedPath(
          local.insetBy(dx: CGFloat(inset.x), dy: CGFloat(inset.y)),
          radii: keepingRadii ? key.corners : pointwiseMax(key.corners - inset.x, .zero))
        return path.copy(using: [scale]) ?? path
      }
      let width = key.borderWidth / key.cornerScale
      let border = key.borderColor
      guard key.borderWidth > 0, border.w > 0 else {
        if color.w > 0 {
          context.addPath(rounded(.zero))
          context.fillPath()
        }
        return true
      }
      let borderColor = CGColor(
        srgbRed: CGFloat(border.x), green: CGFloat(border.y), blue: CGFloat(border.z),
        alpha: CGFloat(border.w))
      func ring() {
        context.setFillColor(borderColor)
        context.addPath(rounded(.zero))
        context.addPath(rounded(width))
        context.fillPath(using: .evenOdd)
      }
      if border.w >= 1 {
        // Under an opaque border WebKit shrinks the background by a device pixel, keeping its
        // radii, and fills the ring over it (H50, H66, H172).
        if color.w > 0 {
          context.addPath(
            rounded(SIMD2(repeating: key.pixel) / key.cornerScale, keepingRadii: true))
          context.fillPath()
        }
        ring()
      } else {
        // A translucent border is painted with its unclipped background into a layer clipped
        // to the rounded box (H53, H66, H172).
        context.addPath(rounded(.zero))
        context.clip()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        if color.w > 0 { context.fill(rect) }
        ring()
        context.endTransparencyLayer()
      }
      return true
    }
    return drawn ? pixels : nil
  }

  /// A Core Graphics gradient of opaque stops at `locations`.
  private static func gradient(
    _ stops: [(color: SIMD4<Float>, location: Float)], locations: [Float], space: CGColorSpace
  ) -> CGGradient? {
    let colors = stops.map {
      CGColor(
        srgbRed: CGFloat($0.color.x), green: CGFloat($0.color.y), blue: CGFloat($0.color.z),
        alpha: CGFloat($0.color.w))
    }
    return CGGradient(
      colorsSpace: space, colors: colors as CFArray, locations: locations.map { CGFloat($0) })
  }
}

/// Premultiplied stops evaluated by a Core Graphics shading function.
private final class Ramp {
  let colors: [SIMD4<Float>]
  let locations: [Float]

  init(colors: [SIMD4<Float>], locations: [Float]) {
    self.colors = colors
    self.locations = locations
  }

  /// Straight stops premultiplied, at `locations`.
  convenience init(
    premultiplying stops: [(color: SIMD4<Float>, location: Float)], locations: [Float]
  ) {
    self.init(
      colors: stops.map {
        let color = $0.color
        return SIMD4(color.x * color.w, color.y * color.w, color.z * color.w, color.w)
      },
      locations: locations)
  }

  /// The straight color at a location from 0 to 1.
  func color(at t: Float) -> SIMD4<Float> {
    var premultiplied = colors[colors.count - 1]
    if t <= locations[0] {
      premultiplied = colors[0]
    } else if let index = locations.firstIndex(where: { $0 >= t }), index > 0 {
      let low = locations[index - 1]
      let high = locations[index]
      let u = high > low ? (t - low) / (high - low) : 1
      premultiplied = colors[index - 1] + (colors[index] - colors[index - 1]) * u
    }
    let alpha = premultiplied.w
    guard alpha > 0 else { return .zero }
    return SIMD4(premultiplied.x / alpha, premultiplied.y / alpha, premultiplied.z / alpha, alpha)
  }

  func shading(space: CGColorSpace, start: CGPoint, end: CGPoint) -> CGShading? {
    guard let function = function() else { return nil }
    return CGShading(
      axialSpace: space, start: start, end: end, function: function, extendStart: true,
      extendEnd: true)
  }

  /// A radial shading from the center out to `radius`, as WebKit's radial gradients (H124).
  func radialShading(space: CGColorSpace, center: CGPoint, radius: CGFloat) -> CGShading? {
    guard let function = function() else { return nil }
    return CGShading(
      radialSpace: space, start: center, startRadius: 0, end: center, endRadius: radius,
      function: function, extendStart: true, extendEnd: true)
  }

  private func function() -> CGFunction? {
    var callbacks = CGFunctionCallbacks(
      version: 0,
      evaluate: { info, input, output in
        let ramp = Unmanaged<Ramp>.fromOpaque(info!).takeUnretainedValue()
        let color = ramp.color(at: Float(input[0]))
        for k in 0..<4 { output[k] = CGFloat(color[k]) }
      },
      releaseInfo: { info in Unmanaged<Ramp>.fromOpaque(info!).release() })
    let info = Unmanaged.passRetained(self).toOpaque()
    guard
      let function = CGFunction(
        info: info, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
        range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks)
    else {
      Unmanaged<Ramp>.fromOpaque(info).release()
      return nil
    }
    return function
  }
}
