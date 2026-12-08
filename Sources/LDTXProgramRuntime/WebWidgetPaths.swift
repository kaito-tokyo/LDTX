// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Polygons filled by Core Graphics, as WebKit fills a box clipped to a `polygon()` clip path
/// (H207), rounded dashed borders stroked as WebKit strokes them (H208), and rounded borders of
/// uneven sides filled as WebKit fills them (H217), into textures of the target pixels their boxes
/// cover. Textures are kept for the paths drawn most recently.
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
    let ring = item.kind == UInt8(LDTXWebWidgetItemKindRing.rawValue)
    let radii = SIMD4(item.radii.0, item.radii.1, item.radii.2, item.radii.3)
    let widths = SIMD4(item.shadow.0, item.shadow.1, item.shadow.2, item.shadow.3)
    // A dashed border's or a ring's background, opaque, or none (H209, H217).
    let background = dashed || ring ? list.string(item.border).map(color) : nil
    guard
      let points = ring
        ? "ring \(item.x) \(item.y) \(item.w) \(item.h) \(radii) \(widths)"
          + " \(list.string(item.border) ?? "none")"
        : dashed
          ? "\(item.x) \(item.y) \(item.w) \(item.h) \(item.radius) \(item.borderWidth) \(item.dotted)"
            + " \(list.string(item.border) ?? "none")"
          : list.string(item.source)
    else { return nil }
    let values = points.split(separator: " ").compactMap { Float($0) }
    guard dashed || ring || (values.count >= 6 && values.count % 2 == 0),
      values.allSatisfy(\.isFinite)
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
      if ring {
        Self.fillRing(
          context,
          box: CGRect(
            x: CGFloat(item.x), y: CGFloat(item.y), width: CGFloat(item.w), height: CGFloat(item.h)),
          radii: radii, widths: widths, color: color,
          background: background.flatMap {
            $0.alpha > 0
              ? CGColor(
                srgbRed: CGFloat($0.red / $0.alpha), green: CGFloat($0.green / $0.alpha),
                blue: CGFloat($0.blue / $0.alpha), alpha: CGFloat($0.alpha)) : nil
          })
        return true
      }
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

  /// A rounded solid border of one color as WebKit paints its sides (H217): clipped to the outer
  /// rounded box and out of the inner one, whose corners' radii are the outer ones less the
  /// adjacent widths, at least 0. With every side visible the ring is filled at once; otherwise
  /// each visible side fills the box within its quad, from the outer box's corners to the inner
  /// box's, moved where an inner corner is rounded to where its diagonal crosses the inner box's
  /// other one, the quad antialiased toward a side that doesn't match it and aliased toward one
  /// that does.
  private static func fillRing(
    _ context: CGContext, box: CGRect, radii: SIMD4<Float>, widths: SIMD4<Float>, color: CGColor,
    background: CGColor?
  ) {
    let (top, right, bottom, left) = (
      CGFloat(widths.x), CGFloat(widths.y), CGFloat(widths.z), CGFloat(widths.w)
    )
    let inner = CGRect(
      x: box.minX + left, y: box.minY + top, width: box.width - left - right,
      height: box.height - top - bottom)
    guard inner.width >= 0, inner.height >= 0 else { return }
    let r = (0..<4).map { CGFloat(radii[$0]) }
    // Inner radii (horizontal, vertical) of the top left, top right, bottom right and bottom left
    // corners.
    let innerRadii = [
      CGSize(width: max(0, r[0] - left), height: max(0, r[0] - top)),
      CGSize(width: max(0, r[1] - right), height: max(0, r[1] - top)),
      CGSize(width: max(0, r[2] - right), height: max(0, r[2] - bottom)),
      CGSize(width: max(0, r[3] - left), height: max(0, r[3] - bottom)),
    ]
    context.addPath(WebWidgetShadows.roundedPath(box, radii: radii))
    context.clip()
    // A background, with the border, in a layer clipped to the rounded box, as WebKit avoids
    // its bleeding past a border that doesn't hide its edge.
    if let background {
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.setFillColor(background)
      context.fill(box)
    }
    defer { if background != nil { context.endTransparencyLayer() } }
    context.addRect(box.insetBy(dx: -1, dy: -1))
    context.addPath(roundedRect(inner, radii: innerRadii))
    context.clip(using: .evenOdd)
    context.setFillColor(color)
    let visible = [top > 0, right > 0, bottom > 0, left > 0]
    guard visible.contains(false) else {
      context.fill(box)
      return
    }
    func crossing(_ a: CGPoint, _ b: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGPoint? {
      let d = (a.x - b.x) * (p.y - q.y) - (a.y - b.y) * (p.x - q.x)
      guard d != 0 else { return nil }
      let t = ((a.x - p.x) * (p.y - q.y) - (a.y - p.y) * (p.x - q.x)) / d
      return CGPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
    }
    let (o, i) = (box, inner)
    let oTL = CGPoint(x: o.minX, y: o.minY)
    let oTR = CGPoint(x: o.maxX, y: o.minY)
    let oBR = CGPoint(x: o.maxX, y: o.maxY)
    let oBL = CGPoint(x: o.minX, y: o.maxY)
    let iTL = CGPoint(x: i.minX, y: i.minY)
    let iTR = CGPoint(x: i.maxX, y: i.minY)
    let iBR = CGPoint(x: i.maxX, y: i.maxY)
    let iBL = CGPoint(x: i.minX, y: i.maxY)
    let rounded = innerRadii.map { $0.width > 0 || $0.height > 0 }
    // Top, bottom, left and right, in WebKit's order: (side, quad, horizontal, adjacent sides).
    let sides: [(Int, [CGPoint], Bool, (Int, Int))] = [
      (
        0,
        [
          oTL, rounded[0] ? crossing(oTL, iTL, iBL, iTR) ?? iTL : iTL,
          rounded[1] ? crossing(oTR, iTR, iTL, iBR) ?? iTR : iTR, oTR,
        ], true, (3, 1)
      ),
      (
        2,
        [
          oBL, rounded[3] ? crossing(oBL, iBL, iTL, iBR) ?? iBL : iBL,
          rounded[2] ? crossing(oBR, iBR, iTR, iBL) ?? iBR : iBR, oBR,
        ], true, (3, 1)
      ),
      (
        3,
        [
          oTL, rounded[0] ? crossing(oTL, iTL, iBL, iTR) ?? iTL : iTL,
          rounded[3] ? crossing(oBL, iBL, iTL, iBR) ?? iBL : iBL, oBL,
        ], false, (0, 2)
      ),
      (
        1,
        [
          oTR, rounded[1] ? crossing(oTR, iTR, iTL, iBR) ?? iTR : iTR,
          rounded[2] ? crossing(oBR, iBR, iTR, iBL) ?? iBR : iBR, oBR,
        ], false, (0, 2)
      ),
    ]
    for (side, q, horizontal, adjacent) in sides where visible[side] {
      // A neighbor matches when it is visible too, of the one color.
      let (first, second) = (visible[adjacent.0], visible[adjacent.1])
      context.saveGState()
      if first == second {
        context.setShouldAntialias(!first)
        context.addLines(between: q)
        context.closePath()
        context.clip()
      } else {
        context.setShouldAntialias(!first)
        context.addLines(between: [
          q[0], q[1], q[2],
          horizontal ? CGPoint(x: q[3].x, y: q[2].y) : CGPoint(x: q[2].x, y: q[3].y), q[3],
        ])
        context.closePath()
        context.clip()
        context.setShouldAntialias(!second)
        context.addLines(between: [
          q[0], horizontal ? CGPoint(x: q[0].x, y: q[1].y) : CGPoint(x: q[1].x, y: q[0].y), q[1],
          q[2], q[3],
        ])
        context.closePath()
        context.clip()
      }
      context.setShouldAntialias(true)
      context.fill(box)
      context.restoreGState()
    }
  }

  /// A rectangle with a horizontal and a vertical radius per corner (top left, top right, bottom
  /// right and bottom left): Core Graphics' own when they're all one circular radius, WebKit's
  /// Bézier corners otherwise, their control points 0.447715 of each radius from the corner's
  /// ends.
  private static func roundedRect(_ rect: CGRect, radii: [CGSize]) -> CGPath {
    if radii.allSatisfy({ $0 == radii[0] }), radii[0].width == radii[0].height {
      let radius = min(radii[0].width, rect.width / 2, rect.height / 2)
      return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
    let k: CGFloat = 0.447715
    let (tl, tr, br, bl) = (radii[0], radii[1], radii[2], radii[3])
    let path = CGMutablePath()
    path.move(to: CGPoint(x: rect.minX + tl.width, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.maxX - tr.width, y: rect.minY))
    if tr.width > 0, tr.height > 0 {
      path.addCurve(
        to: CGPoint(x: rect.maxX, y: rect.minY + tr.height),
        control1: CGPoint(x: rect.maxX - tr.width * k, y: rect.minY),
        control2: CGPoint(x: rect.maxX, y: rect.minY + tr.height * k))
    }
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br.height))
    if br.width > 0, br.height > 0 {
      path.addCurve(
        to: CGPoint(x: rect.maxX - br.width, y: rect.maxY),
        control1: CGPoint(x: rect.maxX, y: rect.maxY - br.height * k),
        control2: CGPoint(x: rect.maxX - br.width * k, y: rect.maxY))
    }
    path.addLine(to: CGPoint(x: rect.minX + bl.width, y: rect.maxY))
    if bl.width > 0, bl.height > 0 {
      path.addCurve(
        to: CGPoint(x: rect.minX, y: rect.maxY - bl.height),
        control1: CGPoint(x: rect.minX + bl.width * k, y: rect.maxY),
        control2: CGPoint(x: rect.minX, y: rect.maxY - bl.height * k))
    }
    path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl.height))
    if tl.width > 0, tl.height > 0 {
      path.addCurve(
        to: CGPoint(x: rect.minX + tl.width, y: rect.minY),
        control1: CGPoint(x: rect.minX, y: rect.minY + tl.height * k),
        control2: CGPoint(x: rect.minX + tl.width * k, y: rect.minY))
    }
    path.closeSubpath()
    return path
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
