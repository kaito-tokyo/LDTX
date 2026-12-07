// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidgetWire
import Metal

/// Rounded-rectangle coverage rasterized by Core Graphics, which WebKit fills a rounded box with
/// (H49).
///
/// An untransformed box is snapped to whole target pixels, so only its corners depend on the
/// radius. A mask is a small rounded rectangle with the box's radius, at most two radii and two
/// pixels wide on each axis; the box shader reads its corners at the box's corners and its middle
/// row or column along the straight edges. Masks are packed into one R8 atlas, which is replaced
/// when it fills.
final class WebWidgetCornerMasks {
  static let atlasSize = 1_024
  /// The longest side of one mask; a larger radius keeps the shader's distance field.
  static let maximumSide = 256

  struct Key: Hashable {
    /// The radius in target pixels, in 1/64 steps.
    var radius: Int32
    var width: Int32
    var height: Int32
    /// The target pixels per canvas pixel, whose transform Core Graphics fills the path under.
    var scale: Float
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

  /// The mask for a borderless rounded box without a transform, snapped as the box shader snaps
  /// it; nil for any other item.
  static func key(of item: LDTXWebWidgetItem, scale: Float) -> Key? {
    guard item.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue), item.radius > 0,
      !(item.borderWidth > 0), item.m.0 == 1, item.m.1 == 0, item.m.2 == 0, item.m.3 == 1,
      item.m.4 == 0, item.m.5 == 0, scale > 0
    else { return nil }
    let left = (item.x * scale).rounded()
    let top = (item.y * scale).rounded()
    let width = (item.x + item.w) * scale
    let height = (item.y + item.h) * scale
    guard width.rounded() - left >= 1, height.rounded() - top >= 1 else { return nil }
    let pixelWidth = width.rounded() - left
    let pixelHeight = height.rounded() - top
    // WebKit keeps a radius in layout units of 1/64 CSS pixel, and shrinks one that doesn't fit.
    let css = min((item.radius * 64).rounded(.down) / 64, item.w / 2, item.h / 2)
    let radius = min(css * scale, pixelWidth / 2, pixelHeight / 2)
    let steps = (radius * 64).rounded()
    guard steps >= 1 else { return nil }
    let side = 2 * (steps / 64).rounded(.up) + 2
    let key = Key(
      radius: Int32(steps), width: Int32(min(pixelWidth, side)),
      height: Int32(min(pixelHeight, side)), scale: scale)
    guard key.width <= Self.maximumSide, key.height <= Self.maximumSide else { return nil }
    return key
  }

  /// The atlas texels of each key's mask (x, y, width, height), all in `texture`; zero for a key
  /// that is nil or doesn't fit, whose box keeps the distance field.
  func slots(for keys: [Key?]) -> [SIMD4<Int32>] {
    var result: [SIMD4<Int32>] = []
    for attempt in 0..<2 {
      let start = generation
      result = keys.map { key in key.flatMap { slot(for: $0, replacing: attempt == 0) } ?? .zero }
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

  /// The coverage of the key's rounded rectangle, filled by Core Graphics in a top-down context
  /// scaled to target pixels as WebKit fills it, one byte per pixel from the top row.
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
      let radius = CGFloat(key.radius) / 64 / scale
      let rect = CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
      let corner = min(radius, rect.width / 2, rect.height / 2)
      context.addPath(
        CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
      context.setFillColor(CGColor(gray: 0, alpha: 1))
      context.fillPath()
      return true
    }
    return drawn ? bytes : nil
  }
}
