// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Accelerate
import CoreGraphics
import CoreText
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Paints the items of kind paint with Core Graphics into textures, and keeps them by painting,
/// scale and subpixel phase under a least-recently-used byte budget.
///
/// A texture is premultiplied sRGB RGBA8, as images are, and covers the painting's bounds in
/// whole target pixels. The renderer draws it as a quad in the item's space, so the item's
/// transform, opacity and clip apply to it as to any item.
final class WebWidgetPainter {
  struct Limits {
    /// The longest side of one texture, in pixels. A larger painting is painted at a smaller
    /// scale and stretched.
    var maximumDimension = 4_096
    /// The most bytes of textures kept.
    var maximumCacheByteCount = 64 << 20
  }

  /// A painting as a texture: `rect` is the part of the item's space, relative to its box's top
  /// left corner, that the texture covers.
  struct Painted {
    var texture: MTLTexture
    var rect: SIMD4<Float>
  }

  private struct Key: Hashable {
    var paint: WebWidgetPaint
    var scale: Float
    var phase: SIMD2<Float>
  }

  private let device: MTLDevice
  private let limits: Limits
  private var entries: [Key: Painted] = [:]
  /// Keys from least to most recently used.
  private var order: [Key] = []
  private var byteCount = 0

  init(device: MTLDevice, limits: Limits = .init()) {
    self.device = device
    self.limits = limits
  }

  var cachedByteCount: Int { byteCount }

  /// The scale at which an item is painted for `pixels` target pixels per CSS pixel: the next
  /// quarter power of two up, so that a scaling animation paints a few textures, not one a frame.
  static func paintScale(for pixels: Float) -> Float {
    guard pixels.isFinite, pixels > 0 else { return 1 }
    return exp2(((log2(pixels) * 4) - 1e-4).rounded(.up) / 4)
  }

  /// `paint` painted at `scale` target pixels per CSS pixel, its box's top left corner `phase`
  /// pixels past a target pixel's, or nil if it paints nothing or a texture cannot be made.
  func painted(_ paint: WebWidgetPaint, scale: Float, phase: SIMD2<Float> = .zero) -> Painted? {
    let key = Key(paint: paint, scale: scale, phase: phase)
    if let entry = entries[key] {
      if let index = order.lastIndex(of: key) { order.remove(at: index) }
      order.append(key)
      return entry
    }
    guard let entry = paintTexture(paint, scale: scale, phase: phase) else { return nil }
    let bytes = entry.texture.width * entry.texture.height * 4
    while byteCount + bytes > limits.maximumCacheByteCount, !order.isEmpty {
      let evicted = order.removeFirst()
      if let old = entries.removeValue(forKey: evicted) {
        byteCount -= old.texture.width * old.texture.height * 4
      }
    }
    entries[key] = entry
    order.append(key)
    byteCount += bytes
    return entry
  }

  // MARK: Painting

  private func paintTexture(_ paint: WebWidgetPaint, scale: Float, phase: SIMD2<Float>)
    -> Painted?
  {
    let bounds = Self.bounds(of: paint)
    guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return nil }
    var s = CGFloat(scale)
    let longest = max(bounds.width, bounds.height) * s
    if longest > CGFloat(limits.maximumDimension) {
      s *= CGFloat(limits.maximumDimension) / longest
    }
    let p = s == CGFloat(scale) ? CGPoint(x: CGFloat(phase.x), y: CGFloat(phase.y)) : .zero
    let minX = (bounds.minX * s + p.x).rounded(.down)
    let minY = (bounds.minY * s + p.y).rounded(.down)
    let width = Int((bounds.maxX * s + p.x).rounded(.up) - minX)
    let height = Int((bounds.maxY * s + p.y).rounded(.up) - minY)
    guard width > 0, height > 0, width <= limits.maximumDimension + 2,
      height <= limits.maximumDimension + 2,
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: Self.sRGB,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return nil }
    // The box's own CSS pixels, y down, on the target pixel grid.
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: p.x - minX, y: p.y - minY)
    context.scaleBy(x: s, y: s)
    let canvas = Canvas(context: context, scale: s)
    draw(paint, on: canvas)
    guard let pixels = context.data else { return nil }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels,
      bytesPerRow: width * 4)
    let rect = SIMD4(
      Float((minX - p.x) / s), Float((minY - p.y) / s), Float(CGFloat(width) / s),
      Float(CGFloat(height) / s))
    return Painted(texture: texture, rect: rect)
  }

  /// A bitmap context drawn in a box's CSS pixels, `scale` target pixels each.
  private struct Canvas {
    let context: CGContext
    let scale: CGFloat

    /// Blurs everything painted so far by a Gaussian of standard deviation `deviation` CSS
    /// pixels, as three box blurs approximate it, as WebKit blurs. Pixels past the edges are
    /// transparent, or the edge's own when `extendsEdges`.
    func blur(deviation: CGFloat, extendsEdges: Bool = false) {
      let sigma = deviation * scale
      guard sigma > 0.01, let data = context.data else { return }
      var size = Int((sigma * 3 * (2 * CGFloat.pi).squareRoot() / 4 + 0.5).rounded(.down))
      guard size > 1 else { return }
      size |= 1
      var from = vImage_Buffer(
        data: data, height: vImagePixelCount(context.height),
        width: vImagePixelCount(context.width), rowBytes: context.bytesPerRow)
      guard let scratch = malloc(context.bytesPerRow * context.height) else { return }
      defer { free(scratch) }
      var to = vImage_Buffer(
        data: scratch, height: from.height, width: from.width, rowBytes: from.rowBytes)
      let flags = vImage_Flags(extendsEdges ? kvImageEdgeExtend : kvImageBackgroundColorFill)
      var zero: [UInt8] = [0, 0, 0, 0]
      for _ in 0..<3 {
        vImageBoxConvolve_ARGB8888(&from, &to, nil, 0, 0, UInt32(size), UInt32(size), &zero, flags)
        swap(&from, &to)
      }
      // Three passes end in the scratch buffer.
      memcpy(data, scratch, context.bytesPerRow * context.height)
    }
  }

  private func draw(_ paint: WebWidgetPaint, on canvas: Canvas) {
    let context = canvas.context
    let w = CGFloat(paint.width)
    let h = CGFloat(paint.height)
    let box = CGRect(x: 0, y: 0, width: w, height: h)
    switch paint.shape {
    case .dashedBorder(let radii, let width, let color, let background, let dotted):
      let outer = Self.roundedRect(box, radii: radii)
      fill(outer, background, in: context)
      Self.strokeDashes(
        box: box, radii: radii, width: CGFloat(width), color: Self.color(color), dotted: dotted,
        in: context)
    case .sideBorder(let radii, let widths, let colors, let background):
      let outer = Self.roundedRect(box, radii: radii)
      fill(outer, background, in: context)
      let (t, r, b, l) = (
        CGFloat(widths[0]), CGFloat(widths[1]), CGFloat(widths[2]), CGFloat(widths[3])
      )
      let innerBox = CGRect(x: l, y: t, width: max(w - l - r, 0), height: max(h - t - b, 0))
      let fitted = Self.fitted(radii, in: box)
      let inner = Self.roundedRect(
        innerBox, radii: Self.innerRadii(fitted, l: l, t: t, r: r, b: b), fit: false)
      // Each side is cut by the lines through its corners' outer and inner points, on its own
      // side of each, which split a rounded inner corner as well as a square one.
      let corners = [
        (CGPoint(x: 0, y: 0), CGPoint(x: l, y: t)), (CGPoint(x: w, y: 0), CGPoint(x: w - r, y: t)),
        (CGPoint(x: w, y: h), CGPoint(x: w - r, y: h - b)),
        (CGPoint(x: 0, y: h), CGPoint(x: l, y: h - b)),
      ]
      let middles = [
        CGPoint(x: w / 2, y: 0), CGPoint(x: w, y: h / 2), CGPoint(x: w / 2, y: h),
        CGPoint(x: 0, y: h / 2),
      ]
      // A side reaches past its inner edge only as far as that edge's rounded corners do.
      let ir = Self.innerRadii(fitted, l: l, t: t, r: r, b: b).map(CGFloat.init)
      let far = 2 * (w + h) + 100
      let bands = [
        CGRect(x: -far, y: -far, width: 3 * far, height: far + t + max(ir[1], ir[3])),
        CGRect(x: w - r - max(ir[2], ir[4]), y: -far, width: 2 * far, height: 3 * far),
        CGRect(x: -far, y: h - b - max(ir[5], ir[7]), width: 3 * far, height: 2 * far),
        CGRect(x: -far, y: -far, width: far + l + max(ir[0], ir[6]), height: 3 * far),
      ]
      for side in 0..<4 where widths[side] > 0 && colors[side] >> 24 != 0 {
        context.saveGState()
        context.clip(to: bands[side])
        for corner in [corners[side], corners[(side + 1) % 4]] {
          context.addPath(
            Self.halfPlane(through: corner.0, corner.1, toward: middles[side], box: box))
          context.clip()
        }
        context.addPath(outer)
        context.addPath(inner)
        context.setFillColor(Self.color(colors[side]))
        context.fillPath(using: .evenOdd)
        context.restoreGState()
      }
    case .gradient(let shape, let geometry, let stops):
      context.saveGState()
      context.clip(to: box)
      Self.drawGradient(shape: shape, geometry: geometry, stops: stops, box: box, in: context)
      context.restoreGState()
    case .shadow(let radii, let color, let background, let blur, let dx, let dy, let spread):
      let path = Self.shadowPath(box, radii: radii, dx: dx, dy: dy, spread: spread)
      context.addPath(path)
      context.setFillColor(Self.color(color))
      context.fillPath()
      canvas.blur(deviation: CGFloat(blur) / 2)
      // An outer shadow is not painted inside its box.
      context.saveGState()
      context.setBlendMode(.clear)
      context.addPath(Self.roundedRect(box, radii: radii))
      context.fillPath()
      context.restoreGState()
      fill(Self.roundedRect(box, radii: radii), background, in: context)
    case .insetShadow(let radii, let color, let blur, let dx, let dy, let spread):
      // The color everywhere but the hole, blurred, then cut to the box. The texture covers the
      // box alone, and the color reaches past its edges, so the blur extends them.
      let fitted = Self.fitted(radii, in: box)
      let hole = CGRect(
        x: CGFloat(spread + dx), y: CGFloat(spread + dy), width: w - 2 * CGFloat(spread),
        height: h - 2 * CGFloat(spread))
      context.saveGState()
      context.setFillColor(Self.color(color))
      context.fill(box.insetBy(dx: -w - h, dy: -w - h))
      if hole.width > 0, hole.height > 0 {
        context.setBlendMode(.clear)
        context.addPath(
          Self.roundedRect(hole, radii: fitted.map { max($0 - spread, 0) }, fit: false))
        context.fillPath()
      }
      context.restoreGState()
      canvas.blur(deviation: CGFloat(blur) / 2, extendsEdges: true)
      context.saveGState()
      context.setBlendMode(.clear)
      context.addRect(box.insetBy(dx: -w - h, dy: -w - h))
      context.addPath(Self.roundedRect(box, radii: radii))
      context.fillPath(using: .evenOdd)
      context.restoreGState()
    case .blurredFill(let color, let deviation):
      context.setFillColor(Self.color(color))
      context.fill(box)
      canvas.blur(deviation: CGFloat(deviation))
    case .wave(let color, let step, let amplitude):
      let path = Self.wavePath(
        width: w, middle: h / 2, step: CGFloat(step), amplitude: CGFloat(amplitude))
      context.saveGState()
      context.clip(
        to: CGRect(
          x: 0, y: -h - CGFloat(amplitude) * 2, width: w, height: 3 * h + 4 * CGFloat(amplitude)))
      context.addPath(path)
      context.setStrokeColor(Self.color(color))
      context.setLineWidth(h)
      context.strokePath()
      context.restoreGState()
    case .polygon(let color, let points):
      guard let first = points.first else { return }
      context.move(to: CGPoint(x: CGFloat(first.x), y: CGFloat(first.y)))
      for point in points.dropFirst() {
        context.addLine(to: CGPoint(x: CGFloat(point.x), y: CGFloat(point.y)))
      }
      context.closePath()
      context.setFillColor(Self.color(color))
      context.fillPath(using: .winding)
    case .text(let text, let color, let stroke, let blur):
      let line = Self.layout(text)
      Self.draw(
        line, at: CGPoint(x: CGFloat(text.x), y: line.baseline), stroke: CGFloat(stroke),
        in: context)
      // Color glyphs are painted in the text's color too, as their shadows are.
      context.saveGState()
      context.setBlendMode(.sourceIn)
      context.setFillColor(Self.color(color))
      context.fill(context.boundingBoxOfClipPath)
      context.restoreGState()
      canvas.blur(deviation: CGFloat(blur) / 2)
    case .inkSkippingLine(let color, let text):
      // The line, but where a glyph crosses it and as far as the line is thick on either side.
      let line = Self.layout(text)
      let dilation = max(1, h)
      var gaps: [ClosedRange<CGFloat>] = []
      Self.forEachGlyph(of: line, at: CGPoint(x: CGFloat(text.x), y: line.baseline)) { path in
        let crossing = path.intersection(CGPath(rect: box, transform: nil))
        guard !crossing.isEmpty, case let bounds = crossing.boundingBoxOfPath, !bounds.isNull
        else { return }
        gaps.append(bounds.minX - dilation...bounds.maxX + dilation)
      }
      context.setFillColor(Self.color(color))
      var x: CGFloat = 0
      for gap in gaps.sorted(by: { $0.lowerBound < $1.lowerBound }) {
        if gap.lowerBound > x {
          context.fill(CGRect(x: x, y: 0, width: min(gap.lowerBound, w) - x, height: h))
        }
        x = max(x, gap.upperBound)
        if x >= w { break }
      }
      if x < w { context.fill(CGRect(x: x, y: 0, width: w - x, height: h)) }
    case .emphasisMark(let mark, let cluster, let font, let color):
      let markLine = Self.layout(
        WebWidgetPaint.Text(
          text: mark, font: font, lengths: [mark.utf16.count], offsets: [0], width: paint.width,
          height: paint.height))
      var doubled = font
      doubled.size *= 2
      let clusterLine = Self.layout(
        WebWidgetPaint.Text(
          text: cluster, font: doubled, lengths: [cluster.utf16.count], offsets: [0],
          width: paint.width, height: paint.height))
      guard let center = Self.firstGlyphCenter(clusterLine),
        let markCenter = Self.firstGlyphCenter(markLine)
      else { return }
      Self.draw(
        markLine, at: CGPoint(x: center - markCenter, y: markLine.baseline), stroke: 0, in: context)
      context.saveGState()
      context.setBlendMode(.sourceIn)
      context.setFillColor(Self.color(color))
      context.fill(context.boundingBoxOfClipPath)
      context.restoreGState()
    }
  }

  private func fill(_ path: CGPath, _ color: UInt32, in context: CGContext) {
    guard color >> 24 != 0 else { return }
    context.addPath(path)
    context.setFillColor(Self.color(color))
    context.fillPath()
  }

  // MARK: Geometry

  /// What `paint` can touch in its box's CSS pixels.
  static func bounds(of paint: WebWidgetPaint) -> CGRect {
    let box = CGRect(x: 0, y: 0, width: CGFloat(paint.width), height: CGFloat(paint.height))
    switch paint.shape {
    case .shadow(_, _, _, let blur, let dx, let dy, let spread):
      // A Gaussian reaches three deviations, half a blur radius each.
      let reach = CGFloat(blur) * 1.5 + 1
      let shadow = box.insetBy(dx: CGFloat(-spread), dy: CGFloat(-spread))
        .offsetBy(dx: CGFloat(dx), dy: CGFloat(dy))
      return shadow.isEmpty ? box : box.union(shadow.insetBy(dx: -reach, dy: -reach))
    case .blurredFill(_, let deviation):
      let reach = CGFloat(deviation) * 3 + 1
      return box.insetBy(dx: -reach, dy: -reach)
    case .wave(_, _, let amplitude):
      return box.insetBy(dx: 0, dy: -CGFloat(amplitude) - 1)
    case .polygon(_, let points):
      return points.reduce(box) {
        $0.union(CGRect(x: CGFloat($1.x), y: CGFloat($1.y), width: 0, height: 0))
      }
    case .text(let text, _, let stroke, let blur):
      // Glyphs reach past their line's box by up to about the font's size.
      let reach = CGFloat(text.font.size + stroke + blur * 1.5 + 1)
      return CGRect(
        x: CGFloat(text.x), y: CGFloat(text.y), width: CGFloat(text.width),
        height: CGFloat(text.height)
      ).insetBy(dx: -reach, dy: -reach)
    case .emphasisMark(_, _, let font, _):
      return box.insetBy(dx: -CGFloat(font.size), dy: -CGFloat(font.size) / 2)
    case .dashedBorder, .sideBorder, .gradient, .insetShadow, .inkSkippingLine:
      return box
    }
  }

  // MARK: Text

  /// A line of text laid out as the text rasterizer lays it out: its non-blank clusters, each
  /// at its offset from the line's left edge with its glyph runs, and its baseline in the
  /// painting's box.
  struct TextLayout {
    var clusters: [(offset: CGFloat, runs: [WebWidgetTextRasterizer.Run])]
    var baseline: CGFloat
  }

  static func layout(_ text: WebWidgetPaint.Text) -> TextLayout {
    let resolved = WebWidgetTextRasterizer.resolve(
      family: text.font.family, size: CGFloat(text.font.size), weight: text.font.weight,
      italic: text.font.italic)
    var attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): resolved.font
    ]
    if text.letterSpacing != 0 {
      // WebKit forms no optional ligatures in spaced text; 0 keeps only essential ones.
      attributes[NSAttributedString.Key(kCTLigatureAttributeName as String)] = 0
    }
    let synthesis = WebWidgetTextRasterizer.Synthesis(
      weight: text.font.weight, italic: text.font.italic, systemCascade: resolved.systemCascade)
    let (offsets, ligated, _) = WebWidgetTextRasterizer.clusterLayout(
      text: text.text, attributes: attributes, letterSpacing: CGFloat(text.letterSpacing),
      wordSpacing: CGFloat(text.wordSpacing), lengths: text.lengths, captured: text.offsets,
      synthesis: synthesis)
    let units = Array(text.text.utf16)
    let clusters = WebWidgetTextRasterizer.pieces(
      units: units, lengths: text.lengths, offsets: offsets, ligated: ligated
    ).map { piece in
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(
          string: String(decoding: units[piece.range], as: UTF16.self), attributes: attributes))
      return (CGFloat(piece.offset), WebWidgetTextRasterizer.runs(of: line, synthesis: synthesis))
    }
    return TextLayout(
      clusters: clusters,
      baseline: CGFloat(text.y + text.height) - WebWidgetTextRasterizer.descent(of: resolved.font))
  }

  /// Draws `line` with its baseline's left end at `origin`, moved to a whole pixel, filled in
  /// opaque black, color glyphs in their own colors, or stroked `stroke` wide, with synthetic
  /// bold and oblique as the text rasterizer draws them.
  private static func draw(
    _ line: TextLayout, at origin: CGPoint, stroke: CGFloat, in context: CGContext
  ) {
    context.saveGState()
    defer { context.restoreGState() }
    // WebKit draws a baseline on a whole device pixel.
    var device = context.convertToDeviceSpace(origin)
    device.y = device.y.rounded()
    let origin = context.convertToUserSpace(device)
    // Glyphs are drawn y up, from the baseline.
    context.translateBy(x: origin.x, y: origin.y)
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.setStrokeColor(CGColor(gray: 0, alpha: 1))
    if stroke > 0 {
      context.setTextDrawingMode(.stroke)
      context.setLineWidth(stroke)
    }
    for (offset, runs) in line.clusters {
      for run in runs where stroke == 0 || !run.colorGlyphs {
        context.textMatrix = CGAffineTransform(a: 1, b: 0, c: run.skew, d: 1, tx: 0, ty: 0)
        for impression in run.impressions {
          let placed = run.positions.map { CGPoint(x: $0.x + offset + impression, y: $0.y) }
          CTFontDrawGlyphs(run.font, run.glyphs, placed, run.glyphs.count, context)
        }
      }
    }
    context.textMatrix = .identity
  }

  /// Calls `body` with the outline of each glyph impression of `line`, its baseline's left end
  /// at `origin`, in the painting's y-down pixels.
  private static func forEachGlyph(
    of line: TextLayout, at origin: CGPoint, _ body: (CGPath) -> Void
  ) {
    for (offset, runs) in line.clusters {
      for run in runs {
        for (glyph, position) in zip(run.glyphs, run.positions) {
          for impression in run.impressions {
            var transform = CGAffineTransform(
              a: 1, b: 0, c: -run.skew, d: -1, tx: origin.x + offset + position.x + impression,
              ty: origin.y - position.y)
            guard let path = CTFontCreatePathForGlyph(run.font, glyph, &transform) else { continue }
            body(path)
          }
        }
      }
    }
  }

  /// The horizontal middle of the first glyph of `line`'s bounds, from its left edge.
  private static func firstGlyphCenter(_ line: TextLayout) -> CGFloat? {
    guard let (offset, runs) = line.clusters.first, let run = runs.first,
      var glyph = run.glyphs.first
    else { return nil }
    var bounds = CGRect.zero
    CTFontGetBoundingRectsForGlyphs(run.font, .horizontal, &glyph, &bounds, 1)
    return offset + run.positions[0].x + bounds.midX
  }

  /// `radii` scaled down as CSS scales overlapping corners, so that they fit `box`.
  static func fitted(_ radii: [Float], in box: CGRect) -> [Float] {
    let w = Float(box.width)
    let h = Float(box.height)
    let sums = [radii[0] + radii[2], radii[4] + radii[6], radii[1] + radii[7], radii[3] + radii[5]]
    var factor: Float = 1
    for (sum, size) in zip(sums, [w, w, h, h]) where sum > size && sum > 0 {
      factor = min(factor, size / sum)
    }
    return radii.map { max($0 * factor, 0) }
  }

  /// The radii of a border's inner edge: each corner's less the widths of the sides it joins.
  static func innerRadii(_ radii: [Float], l: CGFloat, t: CGFloat, r: CGFloat, b: CGFloat)
    -> [Float]
  {
    let horizontal = [l, r, r, l].map(Float.init)
    let vertical = [t, t, b, b].map(Float.init)
    return (0..<4).flatMap { corner in
      [
        max(radii[2 * corner] - horizontal[corner], 0),
        max(radii[2 * corner + 1] - vertical[corner], 0),
      ]
    }
  }

  /// A rect with elliptical corners: the horizontal and vertical radius of the top left, top
  /// right, bottom right and bottom left corners, scaled to fit unless `fit` is false.
  static func roundedRect(_ rect: CGRect, radii: [Float], fit: Bool = true) -> CGPath {
    let r = (fit ? fitted(radii, in: rect) : radii).map(CGFloat.init)
    let path = CGMutablePath()
    guard r.contains(where: { $0 > 0 }) else {
      path.addRect(rect)
      return path
    }
    // Each corner's ellipse quarter as a cubic, as Core Graphics draws rounded rects.
    let kappa: CGFloat = 0.552_284_75
    let (x0, y0, x1, y1) = (rect.minX, rect.minY, rect.maxX, rect.maxY)
    path.move(to: CGPoint(x: x0 + r[0], y: y0))
    path.addLine(to: CGPoint(x: x1 - r[2], y: y0))
    path.addCurve(
      to: CGPoint(x: x1, y: y0 + r[3]), control1: CGPoint(x: x1 - r[2] * (1 - kappa), y: y0),
      control2: CGPoint(x: x1, y: y0 + r[3] * (1 - kappa)))
    path.addLine(to: CGPoint(x: x1, y: y1 - r[5]))
    path.addCurve(
      to: CGPoint(x: x1 - r[4], y: y1), control1: CGPoint(x: x1, y: y1 - r[5] * (1 - kappa)),
      control2: CGPoint(x: x1 - r[4] * (1 - kappa), y: y1))
    path.addLine(to: CGPoint(x: x0 + r[6], y: y1))
    path.addCurve(
      to: CGPoint(x: x0, y: y1 - r[7]), control1: CGPoint(x: x0 + r[6] * (1 - kappa), y: y1),
      control2: CGPoint(x: x0, y: y1 - r[7] * (1 - kappa)))
    path.addLine(to: CGPoint(x: x0, y: y0 + r[1]))
    path.addCurve(
      to: CGPoint(x: x0 + r[0], y: y0), control1: CGPoint(x: x0, y: y0 + r[1] * (1 - kappa)),
      control2: CGPoint(x: x0 + r[0] * (1 - kappa), y: y0))
    path.closeSubpath()
    return path
  }

  /// The half of the plane on `point`'s side of the line through `a` and `b`, as a polygon far
  /// larger than `box`. Where `a` and `b` meet, the line runs at 45 degrees into the box.
  static func halfPlane(through a: CGPoint, _ b: CGPoint, toward point: CGPoint, box: CGRect)
    -> CGPath
  {
    var d = CGPoint(x: b.x - a.x, y: b.y - a.y)
    if hypot(d.x, d.y) < 1e-9 {
      d = CGPoint(x: box.midX - a.x, y: box.midY - a.y)
      d = CGPoint(x: d.x < 0 ? -1 : 1, y: d.y < 0 ? -1 : 1)
    }
    let length = hypot(d.x, d.y)
    d = CGPoint(x: d.x / length, y: d.y / length)
    var n = CGPoint(x: -d.y, y: d.x)
    if (point.x - a.x) * n.x + (point.y - a.y) * n.y < 0 { n = CGPoint(x: -n.x, y: -n.y) }
    let far = 4 * (box.width + box.height) + 100
    let path = CGMutablePath()
    path.addLines(between: [
      CGPoint(x: a.x - d.x * far, y: a.y - d.y * far),
      CGPoint(x: a.x + d.x * far, y: a.y + d.y * far),
      CGPoint(x: a.x + d.x * far + n.x * far, y: a.y + d.y * far + n.y * far),
      CGPoint(x: a.x - d.x * far + n.x * far, y: a.y - d.y * far + n.y * far),
    ])
    path.closeSubpath()
    return path
  }

  /// The shape whose shadow is cast: the box grown by `spread`, its radii with it, and moved.
  static func shadowPath(_ box: CGRect, radii: [Float], dx: Float, dy: Float, spread: Float)
    -> CGPath
  {
    let rect = box.insetBy(dx: CGFloat(-spread), dy: CGFloat(-spread))
      .offsetBy(dx: CGFloat(dx), dy: CGFloat(dy))
    guard rect.width > 0, rect.height > 0 else { return CGMutablePath() }
    let grown = fitted(radii, in: box).map { $0 > 0 ? max($0 + spread, 0) : 0 }
    return roundedRect(rect, radii: grown)
  }

  /// A wavy line from x 0 to `width` about y `middle`, each wave two steps long, as WebKit
  /// strokes a wavy decoration.
  static func wavePath(width: CGFloat, middle: CGFloat, step: CGFloat, amplitude: CGFloat)
    -> CGPath
  {
    let path = CGMutablePath()
    path.move(to: CGPoint(x: 0, y: middle))
    guard step > 0 else {
      path.addLine(to: CGPoint(x: width, y: middle))
      return path
    }
    var x: CGFloat = 0
    // A wave past the box's end is clipped.
    while x < width + 2 * step, x < 1e5 {
      path.addCurve(
        to: CGPoint(x: x + 2 * step, y: middle),
        control1: CGPoint(x: x + step, y: middle + amplitude),
        control2: CGPoint(x: x + step, y: middle - amplitude))
      x += 2 * step
    }
    return path
  }

  /// Strokes a dashed or dotted border of `width` along the middle of its sides: each side on
  /// its own for square corners, so that every side begins and ends with a dash, and the rounded
  /// path as a whole otherwise.
  private static func strokeDashes(
    box: CGRect, radii: [Float], width: CGFloat, color: CGColor, dotted: Bool, in context: CGContext
  ) {
    guard width > 0, box.width > 0, box.height > 0 else { return }
    context.saveGState()
    defer { context.restoreGState() }
    context.setStrokeColor(color)
    context.setLineWidth(width)
    let middle = box.insetBy(dx: width / 2, dy: width / 2)
    let fittedRadii = fitted(radii, in: box)
    if fittedRadii.allSatisfy({ $0 == 0 }) {
      // As WebKit paints them: each corner covered for two widths along both sides, or one for
      // dots, and between corners dashes three widths long, or dots one width across, with gaps
      // as long between them, as many as fit, centered.
      let corner = dotted ? width : 2 * width
      let unit = dotted ? width : 3 * width
      let (x0, y0, x1, y1) = (box.minX, box.minY, box.maxX, box.maxY)
      context.setFillColor(color)
      for (x, y) in [(x0, y0), (x1 - width, y0), (x1 - width, y1 - width), (x0, y1 - width)] {
        let alongX = x == x0 ? x0 : x1 - corner
        let alongY = y == y0 ? y0 : y1 - corner
        context.fill(CGRect(x: alongX, y: y, width: corner, height: width))
        context.fill(CGRect(x: x, y: alongY, width: width, height: corner))
      }
      let h = width / 2
      let sides = [
        (CGPoint(x: x0 + corner, y: y0 + h), CGPoint(x: x1 - corner, y: y0 + h)),
        (CGPoint(x: x1 - h, y: y0 + corner), CGPoint(x: x1 - h, y: y1 - corner)),
        (CGPoint(x: x1 - corner, y: y1 - h), CGPoint(x: x0 + corner, y: y1 - h)),
        (CGPoint(x: x0 + h, y: y1 - corner), CGPoint(x: x0 + h, y: y0 + corner)),
      ]
      context.setLineCap(.butt)
      for (a, b) in sides {
        let length = hypot(b.x - a.x, b.y - a.y)
        let count = (length / (2 * unit)).rounded(.down)
        guard count > 0 else { continue }
        let margin = (length - (2 * count - 1) * unit) / 2
        let line = CGMutablePath()
        line.move(to: a)
        line.addLine(to: b)
        // The pattern starts `margin` before its first dash.
        context.setLineDash(phase: 2 * unit - margin, lengths: [unit, unit])
        context.addPath(line)
        context.strokePath()
      }
      return
    }
    let path = roundedRect(
      middle, radii: fittedRadii.map { max($0 - Float(width / 2), 0) }, fit: false)
    let perimeter = perimeter(of: middle, radii: fittedRadii.map { max($0 - Float(width / 2), 0) })
    if dotted {
      let count = max((perimeter / (2 * width)).rounded(), 1)
      context.setLineCap(.round)
      context.setLineDash(phase: 0, lengths: [0, perimeter / count])
    } else {
      let count = max((perimeter / (6 * width)).rounded(), 1)
      context.setLineCap(.butt)
      context.setLineDash(phase: 0, lengths: [perimeter / count / 2, perimeter / count / 2])
    }
    context.addPath(path)
    context.strokePath()
  }

  /// The length of a rounded rect's outline, each quarter ellipse by Ramanujan's approximation.
  private static func perimeter(of rect: CGRect, radii: [Float]) -> CGFloat {
    let r = radii.map(CGFloat.init)
    var length =
      2 * (rect.width + rect.height) - (r[0] + r[2] + r[4] + r[6]) - (r[1] + r[3] + r[5] + r[7])
    for corner in 0..<4 {
      let a = r[2 * corner]
      let b = r[2 * corner + 1]
      let h = (a - b) * (a - b) / max((a + b) * (a + b), 1e-12)
      length += CGFloat.pi * (a + b) * (1 + 3 * h / (10 + (4 - 3 * h).squareRoot())) / 4
    }
    return max(length, 1e-3)
  }

  private static func drawGradient(
    shape: LDTXWebWidgetGradientShape, geometry: [Float], stops: [WebWidgetPaint.Stop], box: CGRect,
    in context: CGContext
  ) {
    guard let last = stops.last else { return }
    let g = geometry.map(CGFloat.init)
    func solid() {
      context.setFillColor(color(last.color))
      context.fill(box)
    }
    // Stops spread over [lower, upper], which the gradient's own ends are moved to.
    func makeGradient(lower: Float, upper: Float) -> CGGradient? {
      let span = upper - lower
      let components = stops.flatMap { stop -> [CGFloat] in
        let c = WebWidgetColor(rgba: stop.color)
        return [CGFloat(c.red), CGFloat(c.green), CGFloat(c.blue), CGFloat(c.alpha)]
      }
      let locations = stops.map { CGFloat(min(max(($0.offset - lower) / span, 0), 1)) }
      return CGGradient(
        colorSpace: sRGB, colorComponents: components, locations: locations, count: stops.count)
    }
    let extend: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    switch shape {
    case LDTXWebWidgetGradientLinear:
      let lower = stops[0].offset
      let upper = last.offset
      let start = CGPoint(x: g[0], y: g[1])
      let end = CGPoint(x: g[2], y: g[3])
      guard upper - lower > 1e-6, start != end,
        let gradient = makeGradient(lower: lower, upper: upper)
      else { return solid() }
      let d = CGPoint(x: end.x - start.x, y: end.y - start.y)
      context.drawLinearGradient(
        gradient,
        start: CGPoint(x: start.x + d.x * CGFloat(lower), y: start.y + d.y * CGFloat(lower)),
        end: CGPoint(x: start.x + d.x * CGFloat(upper), y: start.y + d.y * CGFloat(upper)),
        options: extend)
    case LDTXWebWidgetGradientRadial:
      let upper = max(last.offset, 0)
      guard g[2] > 0, g[3] > 0, upper > 1e-6, let gradient = makeGradient(lower: 0, upper: upper)
      else { return solid() }
      context.saveGState()
      context.translateBy(x: g[0], y: g[1])
      context.scaleBy(x: 1, y: g[3] / g[2])
      context.drawRadialGradient(
        gradient, startCenter: .zero, startRadius: 0, endCenter: .zero,
        endRadius: g[2] * CGFloat(upper), options: extend)
      context.restoreGState()
    case LDTXWebWidgetGradientConic:
      guard let gradient = makeGradient(lower: 0, upper: 1) else { return solid() }
      // CSS measures from the top, clockwise; y points down here.
      CGContextDrawConicGradient(context, gradient, CGPoint(x: g[0], y: g[1]), g[2] - .pi / 2)
    default:
      solid()
    }
  }

  // MARK: Color

  private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

  static func color(_ rgba: UInt32) -> CGColor {
    let c = WebWidgetColor(rgba: rgba)
    return CGColor(
      colorSpace: sRGB,
      components: [CGFloat(c.red), CGFloat(c.green), CGFloat(c.blue), CGFloat(c.alpha)])!
  }
}
