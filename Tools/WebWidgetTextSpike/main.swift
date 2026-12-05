// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Spike for docs/web-widget-text.md: loads each test page in a windowless WKWebView, captures its
// text blocks with capture.js, draws them with CoreText on WebKit's lines and baselines, and
// compares the result with WebKit's own snapshot line by line.
//
// Usage: main <pages-dir> <out-dir> [--compress-limit 0.85] [--spacing kern|tracking]
//   [--shadow-blur-factor 1] [--no-synthesis]

import AppKit
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

// MARK: - Capture model

struct Capture: Decodable {
  struct Segment: Decodable {
    var text: String
    var left, right, top, bottom, baseline: Double
    var fontFamily: String
    var fontSize: Double
    var fontWeight: Int
    var italic: Bool
    var color: String
    var letterSpacing: String
    var verticalAlign: String
    var spikeFont: String?
    var fillColor: String
    var strokeWidth: Double
    var strokeColor: String
    var paintOrder: String
    var textShadow: String
    var decoration: Decoration?
    var image: Image?
  }
  struct Image: Decodable {
    var x, y, w, h, marginLeft, marginRight: Double
    var color: String
  }
  struct Decoration: Decodable {
    var line, color, style, thickness, offset: String
  }
  struct Line: Decodable {
    var segments: [Segment]
    var baseline, left, right, top, bottom: Double
  }
  struct Rect: Decodable { var x, y, w, h: Double }
  struct Block: Decodable {
    var tag: String
    var content: Rect
    var textAlign: String
    var textOverflow: String
    var overflowX: String
    var direction: String
    var lineHeight: String
    var lines: [Line]
  }
  struct Stats: Decodable {
    var charProbes: Int
    var textNodes: Int
  }
  var blocks: [Block]
  var stats: Stats
  var width: Double
  var height: Double
}

// MARK: - Options

var compressLimit = 0.85
var spacingMode = "kern"
var shadowBlurFactor: CGFloat = 1
var synthesize = true
var arguments = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
  guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
  defer { arguments.removeSubrange(index...(index + 1)) }
  return arguments[index + 1]
}
if let value = option("--compress-limit") { compressLimit = Double(value) ?? compressLimit }
if let value = option("--spacing") { spacingMode = value }
if let index = arguments.firstIndex(of: "--no-synthesis") {
  synthesize = false
  arguments.remove(at: index)
}
if let value = option("--shadow-blur-factor") { shadowBlurFactor = CGFloat(Double(value) ?? 1) }
guard arguments.count == 2 else {
  FileHandle.standardError.write(
    "usage: main <pages-dir> <out-dir> [--compress-limit 0.85] [--spacing kern|tracking]\n"
      .data(using: .utf8)!)
  exit(2)
}
let pagesURL = URL(fileURLWithPath: arguments[0])
let outURL = URL(fileURLWithPath: arguments[1])
// capture.js sits next to the pages directory.
let captureScript = try! String(
  contentsOf: pagesURL.deletingLastPathComponent().appendingPathComponent("capture.js"),
  encoding: .utf8)

// MARK: - Fonts (as in WebWidgetTextRasterizer.resolveFont)

func families(_ list: String) -> [String] {
  list.split(separator: ",").compactMap {
    var name = $0.trimmingCharacters(in: .whitespaces)
    if name.count >= 2, let first = name.first, first == "\"" || first == "'", name.last == first {
      name = String(name.dropFirst().dropLast())
    }
    return name.isEmpty ? nil : name
  }
}

func genericFont(_ name: String, size: CGFloat) -> CTFont? {
  switch name.lowercased() {
  case "sans-serif", "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif":
    CTFontCreateUIFontForLanguage(.system, size, nil)
  case "serif", "ui-serif":
    CTFontCreateWithName("Times New Roman" as CFString, size, nil)
  case "monospace", "ui-monospace":
    CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
  default: nil
  }
}

func cssWeight(_ weight: Int) -> CGFloat {
  let points: [(Int, CGFloat)] = [
    (100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23), (600, 0.3), (700, 0.4),
    (800, 0.56), (900, 0.62),
  ]
  let weight = min(max(weight, 100), 900)
  for (index, point) in points.enumerated().dropFirst() where weight <= point.0 {
    let previous = points[index - 1]
    return previous.1 + (point.1 - previous.1) * CGFloat(weight - previous.0)
      / CGFloat(point.0 - previous.0)
  }
  return 0.62
}

/// WebKit's synthetic oblique angle.
let syntheticObliqueSkew = tan(14 * Double.pi / 180)

/// Whether the resolved font lacks the bold face that the segment asks for, so WebKit would
/// synthesize it.
func needsSyntheticBold(_ s: Capture.Segment) -> Bool {
  s.fontWeight >= 600 && !CTFontGetSymbolicTraits(resolveFont(s)).contains(.traitBold)
}

func resolveFont(_ s: Capture.Segment) -> CTFont {
  let font = resolveFace(s)
  guard synthesize, s.italic, !CTFontGetSymbolicTraits(font).contains(.traitItalic) else {
    return font
  }
  var skew = CGAffineTransform(a: 1, b: 0, c: CGFloat(syntheticObliqueSkew), d: 1, tx: 0, ty: 0)
  return CTFontCreateWithFontDescriptor(CTFontCopyFontDescriptor(font), CGFloat(s.fontSize), &skew)
}

func resolveFace(_ s: Capture.Segment) -> CTFont {
  let size = CGFloat(s.fontSize)
  var traits: [CFString: Any] = [kCTFontWeightTrait: cssWeight(s.fontWeight)]
  if s.italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
  func styled(_ descriptor: CTFontDescriptor) -> CTFont {
    var attributes: [CFString: Any] = [kCTFontTraitsAttribute: traits]
    if let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) {
      attributes[kCTFontFamilyNameAttribute] = family
    }
    let matched =
      CTFontDescriptorCreateMatchingFontDescriptor(
        CTFontDescriptorCreateWithAttributes(attributes as CFDictionary), nil) ?? descriptor
    return CTFontCreateWithFontDescriptor(matched, size, nil)
  }
  for name in families(s.spikeFont ?? s.fontFamily) {
    if let generic = genericFont(name, size: size) {
      return styled(CTFontCopyFontDescriptor(generic))
    }
    let requested = CTFontDescriptorCreateWithAttributes(
      [kCTFontFamilyNameAttribute: name] as CFDictionary)
    guard let matched = CTFontDescriptorCreateMatchingFontDescriptor(requested, nil),
      let family = CTFontDescriptorCopyAttribute(matched, kCTFontFamilyNameAttribute) as? String,
      family.caseInsensitiveCompare(name) == .orderedSame
    else { continue }
    return styled(matched)
  }
  return styled(CTFontCopyFontDescriptor(genericFont("sans-serif", size: size)!))
}

func parseColor(_ css: String) -> CGColor {
  let numbers = css.split(whereSeparator: { !"0123456789.".contains($0) }).compactMap {
    Double($0)
  }
  guard numbers.count >= 3 else { return CGColor(gray: 0, alpha: 1) }
  return CGColor(
    srgbRed: numbers[0] / 255, green: numbers[1] / 255, blue: numbers[2] / 255,
    alpha: numbers.count >= 4 ? numbers[3] : 1)
}

// MARK: - CoreText drawing on WebKit's geometry

struct LineReport {
  var block: String
  var text: String
  var webkitWidth, coreTextWidth, scaleX: Double
  var x, baseline: Double
  var top, bottom, left, right: Double
}

/// What a pass draws: the fill, the stroke, or both in one CoreText draw.
enum Paint { case fill, stroke, both }

func attributedLine(_ line: Capture.Line, paint: Paint) -> NSAttributedString {
  let string = NSMutableAttributedString()
  for segment in line.segments {
    let font = resolveFont(segment)
    if let image = segment.image {
      // The image's margin box reserves its width; it does not change the line's metrics.
      string.append(
        NSAttributedString(
          string: "\u{FFFC}",
          attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTRunDelegateAttributeName as String):
              runDelegate(width: image.w + image.marginLeft + image.marginRight),
          ]))
      continue
    }
    var attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String):
        parseColor(segment.fillColor),
    ]
    if segment.strokeWidth > 0 && paint != .fill {
      // CoreText's stroke width is a percentage of the font size; negative also fills.
      let percent = 100 * segment.strokeWidth / segment.fontSize
      attributes[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] =
        paint == .both ? -percent : percent
      attributes[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] =
        parseColor(segment.strokeColor)
    }
    var spacing = 0.0
    if segment.letterSpacing != "normal" {
      spacing = Double(segment.letterSpacing.dropLast(2)) ?? 0
    }
    // WebKit widens every glyph of a synthetic bold run by its 1px second impression.
    if synthesize && needsSyntheticBold(segment) { spacing += 1 }
    if spacing != 0 {
      let key = spacingMode == "tracking" ? kCTTrackingAttributeName : kCTKernAttributeName
      attributes[NSAttributedString.Key(key as String)] = spacing
    }
    // A segment off the line's baseline (sub, super, lengths) keeps WebKit's offset.
    let shift = line.baseline - segment.baseline
    if abs(shift) > 0.01 && segment.verticalAlign != "image" {
      attributes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] = shift
    }
    string.append(NSAttributedString(string: segment.text, attributes: attributes))
  }
  return string
}

struct Shadow {
  var dx, dy, blur: Double
  var color: CGColor
}

func runDelegate(width: Double) -> CTRunDelegate {
  var callbacks = CTRunDelegateCallbacks(
    version: kCTRunDelegateVersion1,
    dealloc: { $0.deallocate() },
    getAscent: { _ in 0 },
    getDescent: { _ in 0 },
    getWidth: { CGFloat($0.assumingMemoryBound(to: Double.self).pointee) })
  let box = UnsafeMutablePointer<Double>.allocate(capacity: 1)
  box.initialize(to: width)
  return CTRunDelegateCreate(&callbacks, box)!
}

/// Splits on commas outside parentheses.
func topLevelSplit(_ s: String) -> [String] {
  var parts: [String] = []
  var depth = 0
  var current = ""
  for c in s {
    if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
    if c == "," && depth == 0 {
      parts.append(current)
      current = ""
    } else {
      current.append(c)
    }
  }
  parts.append(current)
  return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

/// Parses WebKit's computed `text-shadow`: "rgb(…) 2px 2px 0px, …".
func parseShadows(_ css: String) -> [Shadow] {
  guard css != "none" else { return [] }
  return topLevelSplit(css).compactMap { part in
    guard let close = part.firstIndex(of: ")") else { return nil }
    let color = parseColor(String(part[...close]))
    let lengths = part[part.index(after: close)...].split(separator: " ").compactMap {
      Double($0.replacingOccurrences(of: "px", with: ""))
    }
    guard lengths.count >= 2 else { return nil }
    return Shadow(
      dx: lengths[0], dy: lengths[1], blur: lengths.count > 2 ? lengths[2] : 0, color: color)
  }
}

struct DecorationRect {
  var rect: CGRect
  var color: CGColor
  var throughText: Bool
}

/// Decoration rects in line coordinates (origin on the baseline, y up).
func decorations(_ line: Capture.Line, ctLine: CTLine) -> [DecorationRect] {
  var result: [DecorationRect] = []
  var index = 0
  for segment in line.segments {
    let length = (segment.text as NSString).length
    defer { index += length }
    guard let decoration = segment.decoration else { continue }
    let font = resolveFont(segment)
    let x0 = CTLineGetOffsetForStringIndex(ctLine, index, nil)
    let x1 = CTLineGetOffsetForStringIndex(ctLine, index + length, nil)
    let thickness =
      decoration.thickness.hasSuffix("px")
      ? Double(decoration.thickness.dropLast(2)) ?? 1 : max(1, CTFontGetUnderlineThickness(font))
    let color = parseColor(decoration.color)
    for kind in decoration.line.split(separator: " ") {
      var y: Double
      switch kind {
      case "underline":
        if decoration.offset.hasSuffix("px"), let offset = Double(decoration.offset.dropLast(2)) {
          y = -offset - thickness
        } else {
          y = CTFontGetUnderlinePosition(font) - thickness / 2
        }
      case "line-through": y = CTFontGetXHeight(font) / 2 - thickness / 2
      case "overline": y = CTFontGetAscent(font) - thickness
      default: continue
      }
      result.append(
        DecorationRect(
          rect: CGRect(x: x0, y: y, width: x1 - x0, height: thickness), color: color,
          throughText: kind == "line-through"))
    }
  }
  return result
}

func draw(_ capture: Capture, into context: CGContext, scale: CGFloat) -> [LineReport] {
  var reports: [LineReport] = []
  let height = CGFloat(capture.height)
  for block in capture.blocks {
    // One typesetter per paragraph and paint; each line comes from WebKit's line range.
    func typesetter(_ paint: Paint) -> (CTTypesetter, [CFRange]) {
      let paragraph = NSMutableAttributedString()
      var ranges: [CFRange] = []
      for line in block.lines {
        let string = attributedLine(line, paint: paint)
        ranges.append(CFRange(location: paragraph.length, length: string.length))
        paragraph.append(string)
      }
      var direction: CTWritingDirection = block.direction == "rtl" ? .rightToLeft : .leftToRight
      let style = withUnsafeBytes(of: &direction) { bytes in
        var setting = CTParagraphStyleSetting(
          spec: .baseWritingDirection, valueSize: MemoryLayout<CTWritingDirection>.size,
          value: bytes.baseAddress!)
        return CTParagraphStyleCreate(&setting, 1)
      }
      paragraph.addAttribute(
        NSAttributedString.Key(kCTParagraphStyleAttributeName as String), value: style,
        range: NSRange(location: 0, length: paragraph.length))
      return (CTTypesetterCreateWithAttributedString(paragraph), ranges)
    }
    let (fillSetter, ranges) = typesetter(.fill)
    let (strokeSetter, _) = typesetter(.stroke)
    let (bothSetter, _) = typesetter(.both)
    for (index, line) in block.lines.enumerated() {
      let range = ranges[index]
      var fillLine = CTTypesetterCreateLine(fillSetter, range)
      var strokeLine = CTTypesetterCreateLine(strokeSetter, range)
      var bothLine = CTTypesetterCreateLine(bothSetter, range)
      var webkitWidth = line.right - line.left
      // text-overflow: a line that overflows a clipping box is truncated at the box's end edge
      // and placed at its start, as WebKit does not stretch or compress it.
      let contentRight = block.content.x + block.content.w
      let clips = block.overflowX != "visible"
      var truncated = false
      if clips, block.textOverflow == "ellipsis", line.right > contentRight + 0.25 {
        let available = contentRight - line.left
        let tokenAttributes = paragraphAttributes(of: line)
        func truncate(_ ctLine: CTLine) -> CTLine {
          let token = CTLineCreateWithAttributedString(
            NSAttributedString(string: "\u{2026}", attributes: tokenAttributes))
          return CTLineCreateTruncatedLine(ctLine, available, .end, token) ?? ctLine
        }
        fillLine = truncate(fillLine)
        strokeLine = truncate(strokeLine)
        bothLine = truncate(bothLine)
        webkitWidth = available
        truncated = true
      }
      let typographic = CTLineGetTypographicBounds(fillLine, nil, nil, nil)
      let width = typographic - CTLineGetTrailingWhitespaceWidth(fillLine)
      var scaleX = 1.0
      if !truncated && width > webkitWidth + 0.25 {
        scaleX = max(compressLimit, webkitWidth / width)
      }
      let drawnWidth = width * scaleX
      let x: Double =
        if truncated { line.left } else {
          switch block.textAlign {
          case "center": (line.left + line.right) / 2 - drawnWidth / 2
          case "right", "end": line.right - drawnWidth
          default: line.left
          }
        }
      let syntheticBold =
        synthesize && line.segments.contains { $0.image == nil && needsSyntheticBold($0) }
      let first = line.segments[0]
      let stroked = line.segments.contains { $0.strokeWidth > 0 }
      let strokeFirst = first.paintOrder.hasPrefix("stroke")
      let decorationRects = decorations(line, ctLine: fillLine)

      // Paints text and decorations in the CSS order.
      func paintAll(_ context: CGContext) {
        context.saveGState()
        context.scaleBy(x: scale, y: scale)
        if clips {
          context.clip(
            to: CGRect(
              x: block.content.x, y: height - block.content.y - block.content.h,
              width: block.content.w, height: block.content.h))
        }
        for segment in line.segments {
          guard let image = segment.image else { continue }
          context.setFillColor(parseColor(hexToRGB(image.color)))
          context.fill(
            CGRect(x: image.x, y: height - image.y - image.h, width: image.w, height: image.h))
        }
        context.translateBy(x: CGFloat(x), y: height - CGFloat(line.baseline))
        context.scaleBy(x: CGFloat(scaleX), y: 1)
        context.textMatrix = .identity
        for d in decorationRects where !d.throughText {
          context.setFillColor(d.color)
          context.fill(d.rect)
        }
        context.textPosition = .zero
        if !stroked {
          CTLineDraw(fillLine, context)
          if syntheticBold {
            // WebKit's synthetic bold: a second impression 1px to the right.
            context.textPosition = CGPoint(x: 1, y: 0)
            CTLineDraw(fillLine, context)
          }
        } else if strokeFirst {
          CTLineDraw(strokeLine, context)
          context.textPosition = .zero
          CTLineDraw(fillLine, context)
        } else {
          CTLineDraw(bothLine, context)
        }
        for d in decorationRects where d.throughText {
          context.setFillColor(d.color)
          context.fill(d.rect)
        }
        context.restoreGState()
      }

      // Shadows, last listed first. Each one shadows text, stroke and decorations together, so
      // the content is drawn once into its own image, and that image is drawn far off the bitmap
      // with a shadow offset that brings only the shadow back into place.
      let shadows = parseShadows(first.textShadow)
      if !shadows.isEmpty {
        let layer = makeContext(width: context.width, height: context.height, clear: true)
        paintAll(layer)
        let image = layer.makeImage()!
        let away: CGFloat = 100_000
        for shadow in shadows.reversed() {
          context.saveGState()
          context.setShadow(
            offset: CGSize(
              width: CGFloat(shadow.dx) * scale + away, height: -CGFloat(shadow.dy) * scale),
            blur: CGFloat(shadow.blur) * scale * shadowBlurFactor, color: shadow.color)
          context.draw(
            image,
            in: CGRect(x: -away, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
          context.restoreGState()
        }
      }
      paintAll(context)
      reports.append(
        LineReport(
          block: block.tag, text: line.segments.map(\.text).joined(), webkitWidth: webkitWidth,
          coreTextWidth: width, scaleX: scaleX, x: x, baseline: line.baseline, top: line.top,
          bottom: line.bottom, left: line.left, right: line.right))
    }
  }
  return reports
}

func paragraphAttributes(of line: Capture.Line) -> [NSAttributedString.Key: Any] {
  let segment = line.segments.last { $0.image == nil } ?? line.segments[0]
  return [
    NSAttributedString.Key(kCTFontAttributeName as String): resolveFont(segment),
    NSAttributedString.Key(kCTForegroundColorAttributeName as String): parseColor(
      segment.fillColor),
  ]
}

func hexToRGB(_ hex: String) -> String {
  var h = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
  if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
  let v = Int(h, radix: 16) ?? 0x888888
  return "rgb(\((v >> 16) & 255), \((v >> 8) & 255), \(v & 255))"
}

// MARK: - Images

struct Pixels {
  var width, height: Int
  var data: [UInt8]
  func ink(_ x: Int, _ y: Int) -> Bool {
    let i = (y * width + x) * 4
    return Int(data[i]) + Int(data[i + 1]) + Int(data[i + 2]) < 3 * 255 - 120
  }
  /// Mean absolute difference per channel (0–255) inside a rect given in pixels.
  func meanDiff(_ other: Pixels, x0: Int, y0: Int, x1: Int, y1: Int) -> Double {
    var sum = 0
    var count = 0
    for y in max(0, y0)..<min(height, y1) {
      for x in max(0, x0)..<min(width, x1) {
        let i = (y * width + x) * 4
        for c in 0..<3 { sum += abs(Int(data[i + c]) - Int(other.data[i + c])) }
        count += 3
      }
    }
    return count == 0 ? 0 : Double(sum) / Double(count)
  }
  /// The ink bounding box inside a rect given in pixels.
  func inkBounds(x0: Int, y0: Int, x1: Int, y1: Int) -> (Int, Int, Int, Int)? {
    var minX = Int.max
    var minY = Int.max
    var maxX = -1
    var maxY = -1
    for y in max(0, y0)..<min(height, y1) {
      for x in max(0, x0)..<min(width, x1) where ink(x, y) {
        minX = min(minX, x)
        maxX = max(maxX, x)
        minY = min(minY, y)
        maxY = max(maxY, y)
      }
    }
    return maxX < 0 ? nil : (minX, minY, maxX + 1, maxY + 1)
  }
}

func makeContext(width: Int, height: Int, clear: Bool = false) -> CGContext {
  let context = CGContext(
    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  if !clear {
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
  }
  return context
}

func pixels(of context: CGContext) -> Pixels {
  let count = context.width * context.height * 4
  let data = Array(
    UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: count))
  return Pixels(width: context.width, height: context.height, data: data)
}

func writePNG(_ image: CGImage, _ url: URL) {
  let destination = CGImageDestinationCreateWithURL(
    url as CFURL, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(destination, image, nil)
  CGImageDestinationFinalize(destination)
}

/// WebKit on top, CoreText in the middle, and an overlay at the bottom: WebKit ink in blue,
/// CoreText ink in red, both in black.
func comparison(_ webkit: Pixels, _ coreText: Pixels) -> CGImage {
  let w = webkit.width
  let h = webkit.height
  let context = makeContext(width: w, height: h * 3)
  let buffer = context.data!.assumingMemoryBound(to: UInt8.self)
  func put(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
    let i = (y * w + x) * 4
    buffer[i] = r
    buffer[i + 1] = g
    buffer[i + 2] = b
    buffer[i + 3] = 255
  }
  for y in 0..<h {
    for x in 0..<w {
      let i = (y * w + x) * 4
      put(x, y, webkit.data[i], webkit.data[i + 1], webkit.data[i + 2])
      put(x, y + h, coreText.data[i], coreText.data[i + 1], coreText.data[i + 2])
      let a = webkit.ink(x, y)
      let b = coreText.ink(x, y)
      switch (a, b) {
      case (true, true): put(x, y + 2 * h, 0, 0, 0)
      case (true, false): put(x, y + 2 * h, 40, 90, 255)
      case (false, true): put(x, y + 2 * h, 255, 50, 40)
      default: put(x, y + 2 * h, 255, 255, 255)
      }
    }
  }
  return context.makeImage()!
}

// MARK: - WebKit

@MainActor
final class Loader: NSObject, WKNavigationDelegate {
  var continuation: CheckedContinuation<Void, Error>?
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    continuation?.resume()
    continuation = nil
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    continuation?.resume(throwing: error)
    continuation = nil
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    continuation?.resume(throwing: error)
    continuation = nil
  }
}

@MainActor
func run() async throws {
  try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
  let pages = try FileManager.default.contentsOfDirectory(
    at: pagesURL, includingPropertiesForKeys: nil
  )
  .filter { $0.pathExtension == "html" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
  var summary =
    "# Web Widget text spike\n\ncompress-limit \(compressLimit), spacing \(spacingMode), shadow blur factor \(shadowBlurFactor)\n"
  for page in pages {
    let name = page.deletingPathExtension().lastPathComponent
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    let loader = Loader()
    webView.navigationDelegate = loader
    try await withCheckedThrowingContinuation { continuation in
      loader.continuation = continuation
      webView.loadFileURL(page, allowingReadAccessTo: pagesURL)
    }
    // Size the view to the page so the snapshot covers it.
    let size =
      try await webView.evaluateJavaScript(
        "document.fonts.ready.then(() => 0); [document.documentElement.scrollWidth, document.documentElement.scrollHeight]"
      )
      as! [Double]
    webView.frame = CGRect(x: 0, y: 0, width: 800, height: max(100, size[1]))
    _ = try await webView.evaluateJavaScript("document.body.offsetHeight")

    let started = ContinuousClock.now
    let json = try await webView.evaluateJavaScript(captureScript) as! String
    let captureTime = ContinuousClock.now - started
    let capture = try JSONDecoder().decode(Capture.self, from: Data(json.utf8))

    let snapshotConfiguration = WKSnapshotConfiguration()
    snapshotConfiguration.afterScreenUpdates = true
    let image = try await webView.takeSnapshot(configuration: snapshotConfiguration)
    var rect = CGRect(origin: .zero, size: image.size)
    let snapshot = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)!
    let scale = CGFloat(snapshot.width) / CGFloat(capture.width)

    let webkitContext = makeContext(width: snapshot.width, height: snapshot.height)
    webkitContext.draw(
      snapshot, in: CGRect(x: 0, y: 0, width: snapshot.width, height: snapshot.height))
    let coreTextContext = makeContext(width: snapshot.width, height: snapshot.height)
    let reports = draw(capture, into: coreTextContext, scale: scale)
    let webkit = pixels(of: webkitContext)
    let coreText = pixels(of: coreTextContext)
    writePNG(comparison(webkit, coreText), outURL.appendingPathComponent("\(name).png"))

    summary +=
      "\n## \(name)\n\ncapture \(captureTime), \(capture.stats.textNodes) text nodes, "
      + "\(capture.stats.charProbes) character probes, scale \(scale)\n\n"
      + "| block | text | WK w | CT w | scaleX | Δleft | Δright | Δtop | Δbottom | mean diff |\n"
      + "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n"
    func f(_ v: Double) -> String { String(format: "%.2f", v) }
    for r in reports {
      // Compare ink bounds inside the line's own rows, in CSS px.
      let pad = 2.0
      let x0 = Int((min(r.left, r.x) - 30) * scale)
      let x1 = Int((max(r.right, r.x + r.coreTextWidth) + 30) * scale)
      let y0 = Int((r.top - pad) * scale)
      let y1 = Int((r.bottom + pad) * scale)
      let a = webkit.inkBounds(x0: x0, y0: y0, x1: x1, y1: y1)
      let b = coreText.inkBounds(x0: x0, y0: y0, x1: x1, y1: y1)
      var deltas = ["-", "-", "-", "-"]
      if let a, let b {
        deltas = [b.0 - a.0, b.2 - a.2, b.1 - a.1, b.3 - a.3].map { f(Double($0) / scale) }
      }
      let text = r.text.count > 28 ? String(r.text.prefix(27)) + "…" : r.text
      summary +=
        "| \(r.block) | \(text.replacingOccurrences(of: "|", with: "\\|")) | \(f(r.webkitWidth)) | \(f(r.coreTextWidth)) | \(f(r.scaleX)) | "
        + deltas.joined(separator: " | ") + " | "
        + f(
          webkit.meanDiff(
            coreText, x0: x0, y0: Int((r.top - 16) * scale), x1: x1,
            y1: Int((r.bottom + 16) * scale))) + " |\n"
    }
  }
  try summary.write(
    to: outURL.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
  print(summary)
}

NSApplication.shared.setActivationPolicy(.prohibited)
Task { @MainActor in
  do { try await run() } catch {
    print("error: \(error)")
    exit(1)
  }
  exit(0)
}
NSApplication.shared.run()
