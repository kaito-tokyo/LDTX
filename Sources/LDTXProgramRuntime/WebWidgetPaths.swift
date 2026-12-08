// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Polygons filled by Core Graphics, as WebKit fills a box clipped to a `polygon()` clip path,
/// into textures of the target pixels their boxes cover (H207). Textures are kept for the
/// polygons drawn most recently.
final class WebWidgetPaths {
  /// The most path textures kept.
  static let capacity = 32
  /// The largest side of a path texture.
  static let maximumSide = 4_096

  struct Key: Hashable {
    var points: String
    var color: SIMD4<Float>
    var scale: Float
    var origin: SIMD2<Float>
    var width: Int
    var height: Int
  }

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

  /// `item`'s polygon filled with its color in the target pixels its untransformed box covers,
  /// and that rect in canvas pixels; nil for a transformed item or one that can't be drawn.
  func drawing(
    for item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, scale: Float,
    color: (String) -> WebWidgetColor
  ) -> Drawing? {
    guard item.m == (1, 0, 0, 1, 0, 0), scale > 0, let points = list.string(item.source),
      let fill = list.string(item.fill)
    else { return nil }
    let values = points.split(separator: " ").compactMap { Float($0) }
    guard values.count >= 6, values.count % 2 == 0, values.allSatisfy(\.isFinite) else {
      return nil
    }
    let premultiplied = color(fill)
    guard premultiplied.alpha > 0 else { return nil }
    let origin = (SIMD2(item.x, item.y) * scale + 1e-3).rounded(.down)
    let end = (SIMD2(item.x + item.w, item.y + item.h) * scale - 1e-3).rounded(.up)
    let size = end - origin
    guard size.x >= 1, size.y >= 1, size.x <= Float(Self.maximumSide),
      size.y <= Float(Self.maximumSide)
    else { return nil }
    let key = Key(
      points: points,
      color: SIMD4(premultiplied.red, premultiplied.green, premultiplied.blue, premultiplied.alpha),
      scale: scale, origin: origin, width: Int(size.x), height: Int(size.y))
    let rect = SIMD4(origin.x, origin.y, size.x, size.y) / scale
    if let texture = textures[key] {
      order.removeAll { $0 == key }
      order.append(key)
      return Drawing(texture: texture, rect: rect)
    }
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
      // Canvas pixels, y down, from the texture's top left.
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.translateBy(x: CGFloat(-origin.x), y: CGFloat(-origin.y))
      context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
      let a = key.color.w
      context.setFillColor(
        CGColor(
          srgbRed: CGFloat(key.color.x / a), green: CGFloat(key.color.y / a),
          blue: CGFloat(key.color.z / a), alpha: CGFloat(a)))
      context.move(to: CGPoint(x: CGFloat(values[0]), y: CGFloat(values[1])))
      for i in stride(from: 2, to: values.count, by: 2) {
        context.addLine(to: CGPoint(x: CGFloat(values[i]), y: CGFloat(values[i + 1])))
      }
      context.closePath()
      context.fillPath(using: .winding)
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
    if order.count >= Self.capacity {
      textures[order.removeFirst()] = nil
    }
    textures[key] = texture
    order.append(key)
    return Drawing(texture: texture, rect: rect)
  }
}
