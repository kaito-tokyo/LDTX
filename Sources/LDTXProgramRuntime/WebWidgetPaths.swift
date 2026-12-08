// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Polygons filled by Core Graphics, as WebKit fills a box clipped to a `polygon()` clip path
/// (H207), and rounded dashed borders stroked as WebKit strokes them (H208), into textures of the
/// target pixels their boxes cover. Textures are kept for the paths drawn most recently.
final class WebWidgetPaths {
  /// The most path textures kept.
  static let capacity = 32
  /// The largest side of a path texture.
  static let maximumSide = 4_096

  struct Key: Hashable {
    /// A polygon's vertices, or for a dashed border its box, radius and width.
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
    guard item.m == (1, 0, 0, 1, 0, 0), scale > 0, let fill = list.string(item.fill) else {
      return nil
    }
    let dashed = item.kind == UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue)
    // A dashed border's background, opaque, or none (H209).
    let background = dashed ? list.string(item.border).map(color) : nil
    guard
      let points = dashed
        ? "\(item.x) \(item.y) \(item.w) \(item.h) \(item.radius) \(item.borderWidth) \(item.dotted)"
          + " \(list.string(item.border) ?? "none")"
        : list.string(item.source)
    else { return nil }
    let values = points.split(separator: " ").compactMap { Float($0) }
    guard dashed || (values.count >= 6 && values.count % 2 == 0), values.allSatisfy(\.isFinite)
    else {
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
      let color = CGColor(
        srgbRed: CGFloat(key.color.x / a), green: CGFloat(key.color.y / a),
        blue: CGFloat(key.color.z / a), alpha: CGFloat(a))
      if dashed {
        Self.strokeDashedBorder(
          context,
          box: CGRect(
            x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h)),
          radius: CGFloat(item.radius), width: CGFloat(item.borderWidth), dotted: item.dotted != 0,
          color: color,
          background: background.flatMap {
            $0.alpha > 0
              ? CGColor(
                srgbRed: CGFloat($0.red / $0.alpha), green: CGFloat($0.green / $0.alpha),
                blue: CGFloat($0.blue / $0.alpha), alpha: CGFloat($0.alpha)) : nil
          })
        return true
      }
      context.setFillColor(color)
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

  /// A rounded dashed border as WebKit strokes it (H208): clipped to the ring between the outer
  /// rounded rectangle and the inner one, whose radius is less by the width, each side strokes
  /// the outer path twice the width and a tenth wide, dashed three widths long, within an
  /// unantialiased quad from the outer box's corners to where the diagonals through the inner
  /// box's corners cross. Where the path holds an odd, fractional number of dashes, each gap
  /// grows by a dash over half that number; under four dashes it is solid.
  private static func strokeDashedBorder(
    _ context: CGContext, box: CGRect, radius: CGFloat, width: CGFloat, dotted: Bool,
    color: CGColor, background: CGColor?
  ) {
    let inner = box.insetBy(dx: width, dy: width)
    guard inner.width > 0, inner.height > 0 else { return }
    let outerPath = CGPath(
      roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
    let innerPath = CGPath(
      roundedRect: inner, cornerWidth: radius - width, cornerHeight: radius - width, transform: nil)
    context.addPath(outerPath)
    context.clip()
    // A background, with the border, in a layer clipped to the rounded box, as WebKit avoids
    // its bleeding past a border that doesn't hide its edge (H209).
    if let background {
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.setFillColor(background)
      context.fill(box)
    }
    defer { if background != nil { context.endTransparencyLayer() } }
    context.addRect(box.insetBy(dx: -1, dy: -1))
    context.addPath(innerPath)
    context.clip(using: .evenOdd)
    // A dotted border's dashes are one width long, still butt-capped (H209).
    let dash = width * (dotted ? 1 : 3)
    var gap = dash
    let count = length(of: outerPath) / dash
    if count >= 4, Int(count) % 2 != 0, count != count.rounded(.down) { gap += dash / (count / 2) }
    func crossing(_ a: CGPoint, _ b: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGPoint {
      let d = (a.x - b.x) * (p.y - q.y) - (a.y - b.y) * (p.x - q.x)
      guard d != 0 else { return b }
      let t = ((a.x - p.x) * (p.y - q.y) - (a.y - p.y) * (p.x - q.x)) / d
      return CGPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
    }
    let (o, i) = (box, inner)
    let outerCorners = [
      CGPoint(x: o.minX, y: o.minY), CGPoint(x: o.maxX, y: o.minY), CGPoint(x: o.maxX, y: o.maxY),
      CGPoint(x: o.minX, y: o.maxY),
    ]
    let innerCorners = [
      CGPoint(x: i.minX, y: i.minY), CGPoint(x: i.maxX, y: i.minY), CGPoint(x: i.maxX, y: i.maxY),
      CGPoint(x: i.minX, y: i.maxY),
    ]
    // Each inner corner moved along its diagonal to the other diagonal of the inner box.
    let corners = (0..<4).map {
      crossing(
        outerCorners[$0], innerCorners[$0], innerCorners[($0 + 3) % 4], innerCorners[($0 + 1) % 4])
    }
    // Top, bottom, left and right, in WebKit's order.
    for (first, second) in [(0, 1), (3, 2), (0, 3), (1, 2)] {
      context.saveGState()
      context.setShouldAntialias(false)
      context.addLines(between: [
        outerCorners[first], corners[first], corners[second], outerCorners[second],
      ])
      context.closePath()
      context.clip()
      context.setShouldAntialias(true)
      context.setStrokeColor(color)
      context.setLineWidth(width * 2 * 1.1)
      if count >= 4 { context.setLineDash(phase: dash, lengths: [dash, gap]) }
      context.addPath(outerPath)
      context.strokePath()
      context.restoreGState()
    }
  }

  /// A path's length, its curves measured along a thousand chords each.
  private static func length(of path: CGPath) -> CGFloat {
    var total: CGFloat = 0
    var current = CGPoint.zero
    var start = CGPoint.zero
    path.applyWithBlock { pointer in
      let element = pointer.pointee
      switch element.type {
      case .moveToPoint:
        current = element.points[0]
        start = current
      case .addLineToPoint:
        total += hypot(element.points[0].x - current.x, element.points[0].y - current.y)
        current = element.points[0]
      case .addQuadCurveToPoint:
        let (p0, p1, p2) = (current, element.points[0], element.points[1])
        var previous = p0
        for step in 1...1000 {
          let t = CGFloat(step) / 1000
          let u = 1 - t
          let point = CGPoint(
            x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x,
            y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y)
          total += hypot(point.x - previous.x, point.y - previous.y)
          previous = point
        }
        current = p2
      case .addCurveToPoint:
        let (p0, p1, p2, p3) = (current, element.points[0], element.points[1], element.points[2])
        var previous = p0
        for step in 1...1000 {
          let t = CGFloat(step) / 1000
          let u = 1 - t
          let point = CGPoint(
            x: u * u * u * p0.x + 3 * u * u * t * p1.x + 3 * u * t * t * p2.x + t * t * t * p3.x,
            y: u * u * u * p0.y + 3 * u * u * t * p1.y + 3 * u * t * t * p2.y + t * t * t * p3.y)
          total += hypot(point.x - previous.x, point.y - previous.y)
          previous = point
        }
        current = p3
      case .closeSubpath:
        total += hypot(start.x - current.x, start.y - current.y)
        current = start
      @unknown default:
        break
      }
    }
    return total
  }
}
