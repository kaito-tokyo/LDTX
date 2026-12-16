// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Spike for Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-text.md: loads each test page in a windowless WKWebView, captures its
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
    var textAutospace: String
    var image: Image?
  }
  struct Image: Decodable {
    var x, y, w, h, marginLeft, marginRight: Double
    var color: String
  }
  struct Decoration: Decodable {
    var line, color, style, thickness, offset: String
    /// The decorating box's font size and WebKit's ascent and descent for its font.
    var fontSize, ascent, descent: Double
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
var genericSystem = false
var autospace = true
var traitMatching = false
var skipInk = true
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
for flag in ["--generic-system", "--no-autospace", "--no-skip-ink", "--trait-matching"] {
  guard let index = arguments.firstIndex(of: flag) else { continue }
  arguments.remove(at: index)
  switch flag {
  case "--generic-system": genericSystem = true
  case "--no-autospace": autospace = false
  case "--trait-matching": traitMatching = true
  default: skipInk = false
  }
}
if let value = option("--shadow-blur-factor") { shadowBlurFactor = CGFloat(Double(value) ?? 1) }
guard arguments.count == 2 else {
  let usage =
    "usage: main <pages-dir> <out-dir> [--compress-limit 0.85] [--spacing kern|tracking]"
    + " [--shadow-blur-factor 1] [--no-synthesis] [--generic-system] [--trait-matching]"
    + " [--no-autospace] [--no-skip-ink]\n"
  FileHandle.standardError.write(usage.data(using: .utf8)!)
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

/// Generic families. `sans-serif`, `serif` and `monospace` follow WebKit's default settings
/// (Helvetica, Times and Courier); `system-ui` and `ui-*` use the system font descriptors.
/// `--generic-system` restores the old mapping of `sans-serif` to the system UI font.
func genericFont(_ name: String, size: CGFloat) -> CTFont? {
  switch name.lowercased() {
  case "sans-serif" where genericSystem,
    "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif":
    CTFontCreateUIFontForLanguage(.system, size, nil)
  case "sans-serif": CTFontCreateWithName("Helvetica" as CFString, size, nil)
  case "serif", "ui-serif":
    CTFontCreateWithName("Times" as CFString, size, nil)
  case "monospace": CTFontCreateWithName("Courier" as CFString, size, nil)
  case "ui-monospace":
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
/// synthesize it (`computeNecessarySynthesis`: weight >= 600 and no bold trait).
func needsSyntheticBold(_ s: Capture.Segment) -> Bool {
  s.fontWeight >= 600 && !CTFontGetSymbolicTraits(resolveFont(s)).contains(.traitBold)
}

/// WebKit draws a synthetic bold run twice, the second time size / 36 to the right
/// (`FontCoreText.cpp`, `FontCascadeCoreText.cpp`).
let syntheticBoldKey = NSAttributedString.Key("SpikeSyntheticBoldOffset")

func resolveFont(_ s: Capture.Segment) -> CTFont {
  let font = resolveFace(s)
  guard synthesize, s.italic, !CTFontGetSymbolicTraits(font).contains(.traitItalic) else {
    return font
  }
  var skew = CGAffineTransform(a: 1, b: 0, c: CGFloat(syntheticObliqueSkew), d: 1, tx: 0, ty: 0)
  return CTFontCreateWithFontDescriptor(CTFontCopyFontDescriptor(font), CGFloat(s.fontSize), &skew)
}

/// A face of an installed family with the CSS values WebKit matches against. WebKit reads them
/// from CoreText's private `kCTFontCSSWeightAttribute` and `kCTFontCSSWidthAttribute`; the OS/2
/// `usWeightClass` and `usWidthClass` give the same choice for Hiragino Sans (W3 is 300, W4 400).
struct Face {
  var descriptor: CTFontDescriptor
  var weight: Double
  var width: Int
  var italic: Bool
}

func cssValues(of font: CTFont) -> (weight: Double, width: Int) {
  let traits = CTFontCopyTraits(font) as NSDictionary
  let trait = traits[kCTFontWeightTrait as String] as? Double ?? 0
  var weight = normalizeCTWeight(trait)
  var width = 5
  if let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) {
    let bytes = [UInt8](table as Data)
    if bytes.count >= 8 {
      let weightClass = Int(bytes[4]) << 8 | Int(bytes[5])
      let widthClass = Int(bytes[6]) << 8 | Int(bytes[7])
      if (1...1000).contains(weightClass) { weight = Double(weightClass) }
      if (1...9).contains(widthClass) { width = widthClass }
    }
  }
  return (weight, width)
}

/// WebKit's `normalizeCTWeight` keyframes, from San Francisco's named weights.
func normalizeCTWeight(_ value: Double) -> Double {
  let keyframes: [(Double, Double)] = [
    (-0.8, 30), (-0.4, 274), (0, 400), (0.23, 510), (0.3, 590), (0.4, 700), (0.56, 860),
    (0.62, 1000),
  ]
  if value < keyframes[0].0 { return keyframes[0].1 }
  for i in 0..<(keyframes.count - 1) where value <= keyframes[i + 1].0 {
    let (c0, w0) = keyframes[i]
    let (c1, w1) = keyframes[i + 1]
    return w0 + (value - c0) / (c1 - c0) * (w1 - w0)
  }
  return keyframes[keyframes.count - 1].1
}

nonisolated(unsafe) var faceCache: [String: [Face]] = [:]
func faces(ofFamily family: String) -> [Face] {
  if let cached = faceCache[family] { return cached }
  let request = CTFontDescriptorCreateWithAttributes(
    [kCTFontFamilyNameAttribute: family] as CFDictionary)
  let descriptors =
    CTFontDescriptorCreateMatchingFontDescriptors(request, nil) as? [CTFontDescriptor] ?? []
  let result = descriptors.map { descriptor in
    let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
    let (weight, width) = cssValues(of: font)
    return Face(
      descriptor: descriptor, weight: weight, width: width,
      italic: CTFontGetSymbolicTraits(font).contains(.traitItalic))
  }
  faceCache[family] = result
  return result
}

/// The CSS Fonts 4 font matching algorithm (§5.2 step 4): width, then style, then weight.
func matchFace(_ candidates: [Face], weight desired: Double, italic: Bool) -> Face? {
  guard !candidates.isEmpty else { return nil }
  // Width: normal (5) wanted; narrower first, then wider.
  let widths = Set(candidates.map(\.width))
  let width =
    widths.contains(5) ? 5 : (widths.filter { $0 < 5 }.max() ?? widths.filter { $0 > 5 }.min()!)
  var set = candidates.filter { $0.width == width }
  // Style: italic wanted → italic faces, else normal; and the reverse.
  let styled = set.filter { $0.italic == italic }
  if !styled.isEmpty { set = styled }
  // Weight.
  func pick(_ faces: [Face], ascending: Bool) -> Face? {
    ascending ? faces.min { $0.weight < $1.weight } : faces.max { $0.weight < $1.weight }
  }
  if desired >= 400 && desired <= 500 {
    if let f = pick(set.filter { $0.weight >= desired && $0.weight <= 500 }, ascending: true) {
      return f
    }
    if let f = pick(set.filter { $0.weight < desired }, ascending: false) { return f }
    return pick(set.filter { $0.weight > 500 }, ascending: true)
  } else if desired < 400 {
    if let f = pick(set.filter { $0.weight <= desired }, ascending: false) { return f }
    return pick(set.filter { $0.weight > desired }, ascending: true)
  } else {
    if let f = pick(set.filter { $0.weight >= desired }, ascending: true) { return f }
    return pick(set.filter { $0.weight < desired }, ascending: false)
  }
}

func resolveFace(_ s: Capture.Segment) -> CTFont {
  let size = CGFloat(s.fontSize)
  var traits: [CFString: Any] = [kCTFontWeightTrait: cssWeight(s.fontWeight)]
  if s.italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
  // The system font is one variable family: its weight is set through the trait.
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
  func matched(_ family: String) -> CTFont? {
    guard
      let face = matchFace(
        faces(ofFamily: family), weight: Double(s.fontWeight), italic: s.italic)
    else { return nil }
    return CTFontCreateWithFontDescriptor(face.descriptor, size, nil)
  }
  for name in families(s.spikeFont ?? s.fontFamily) {
    if let generic = genericFont(name, size: size) {
      let family = CTFontCopyFamilyName(generic) as String
      if family.hasPrefix(".") || traitMatching { return styled(CTFontCopyFontDescriptor(generic)) }
      return matched(family) ?? generic
    }
    let requested = CTFontDescriptorCreateWithAttributes(
      [kCTFontFamilyNameAttribute: name] as CFDictionary)
    guard let descriptor = CTFontDescriptorCreateMatchingFontDescriptor(requested, nil),
      let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute)
        as? String,
      family.caseInsensitiveCompare(name) == .orderedSame
    else { continue }
    if traitMatching { return styled(descriptor) }
    if let font = matched(family) { return font }
  }
  // WebKit's standard family when nothing in the list is installed.
  return matched("Times")
    ?? styled(CTFontCopyFontDescriptor(genericFont("serif", size: size)!))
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
    if synthesize && needsSyntheticBold(segment) {
      // Measured: WebKit also widens every advance, spaces included, by the same offset.
      attributes[syntheticBoldKey] = segment.fontSize / 36
      spacing += segment.fontSize / 36
    }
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
  if autospace { applyAutospace(string, line) }
  return string
}

// MARK: - text-autospace (WebKit's TextSpacing.cpp)

enum SpacingClass { case ideograph, letter, numeral, other }

func spacingClass(_ c: Unicode.Scalar) -> SpacingClass {
  let v = c.value
  if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) { return .letter }
  if (0x30...0x39).contains(v) { return .numeral }
  let category = c.properties.generalCategory
  let isPunctuation: Bool
  switch category {
  case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
    .initialPunctuation, .finalPunctuation, .otherPunctuation:
    isPunctuation = true
  default: isPunctuation = false
  }
  if v >= 0x2E80 {
    if (0x3041...0x30FF).contains(v) && !isPunctuation { return .ideograph }
    if (0x31C0...0x31FF).contains(v) { return .ideograph }
    if (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
      || (0xF900...0xFAFF).contains(v) || (0x20000...0x3FFFF).contains(v)
      || v == 0x3005 || v == 0x3007
    {
      return .ideograph
    }
  }
  // Full-width forms are approximated by the Halfwidth and Fullwidth Forms block.
  let fullWidth = (0xFF00...0xFFEF).contains(v) || (0x3000...0x303F).contains(v)
  switch category {
  case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
    .nonspacingMark, .spacingMark, .enclosingMark:
    return fullWidth ? .other : .letter
  case .decimalNumber: return fullWidth ? .other : .numeral
  default: return .other
  }
}

/// `text-autospace: normal` inserts 0.125ic between an ideograph and a non-ideographic letter or
/// numeral, before the second character. It is expressed as extra kern on the first one.
/// WebKit's initial value is `no-autospace`, so this only applies where a page sets it.
func applyAutospace(_ string: NSMutableAttributedString, _ line: Capture.Line) {
  let ns = string.string as NSString
  var previous: (SpacingClass, Int)? = nil
  var index = 0
  var segmentIndex = 0
  var segmentEnd = line.segments.isEmpty ? 0 : (line.segments[0].text as NSString).length
  while index < ns.length {
    while index >= segmentEnd && segmentIndex + 1 < line.segments.count {
      segmentIndex += 1
      segmentEnd += (line.segments[segmentIndex].text as NSString).length
      // WebKit spaces across inline element boundaries only sometimes (at most one gap per
      // line in the spike's probes), so pairs are only taken inside one text node.
      previous = nil
    }
    let range = ns.rangeOfComposedCharacterSequence(at: index)
    let scalar = (ns.substring(with: range) as String).unicodeScalars.first!
    let current = spacingClass(scalar)
    if let (previousClass, previousIndex) = previous {
      let pair: Set<SpacingClass> = [previousClass, current]
      if line.segments[segmentIndex].textAutospace != "no-autospace",
        pair == [.ideograph, .letter] || pair == [.ideograph, .numeral]
      {
        let key = NSAttributedString.Key(kCTKernAttributeName as String)
        let existing = string.attribute(key, at: previousIndex, effectiveRange: nil) as? Double ?? 0
        let size = line.segments[segmentIndex].fontSize
        // Kern is applied after the last character of the cluster.
        let lastUnit = ns.rangeOfComposedCharacterSequence(at: previousIndex)
        string.addAttribute(
          key, value: existing + 0.125 * size,
          range: NSRange(location: lastUnit.location + lastUnit.length - 1, length: 1))
      }
    }
    previous = (current, range.location)
    index = range.location + range.length
  }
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

/// Decoration rects in line coordinates (origin on the baseline, y up), placed as WebKit's
/// `TextBoxPainter` and `InlineTextBoxStyle` place them for horizontal text with
/// `text-underline-position: auto`. Underlines and overlines skip ink.
func decorations(
  _ line: Capture.Line, ctLine: CTLine, text: NSString, scale: Double
) -> [DecorationRect] {
  var result: [DecorationRect] = []
  var index = CTLineGetStringRange(ctLine).location
  for segment in line.segments {
    let length = (segment.text as NSString).length
    defer { index += length }
    guard let decoration = segment.decoration else { continue }
    let x0 = CTLineGetOffsetForStringIndex(ctLine, index, nil)
    let x1 = CTLineGetOffsetForStringIndex(ctLine, index + length, nil)
    let ceilToDevice = { (v: Double) in (v * scale).rounded(.up) / scale }
    let autoThickness = ceilToDevice(decoration.fontSize / 16)
    let thickness =
      decoration.thickness.hasSuffix("px")
      ? ceilToDevice(Double(decoration.thickness.dropLast(2)) ?? 1) : autoThickness
    let ascent = decoration.ascent
    let color = parseColor(decoration.color)
    let fontHeight = decoration.ascent + decoration.descent
    for kind in decoration.line.split(separator: " ") {
      var y: Double
      switch kind {
      case "underline":
        // Top edge at ascent + offset below the box top, where `auto` is the default gap.
        let gap = max(1, (decoration.fontSize / 16 / 2).rounded(.up))
        let offset =
          decoration.offset.hasSuffix("px")
          ? Double(decoration.offset.dropLast(2)) ?? gap : gap
        // GraphicsContext snaps the line's top away from the text, to a device pixel.
        let topInDevice = (line.baseline * scale + offset * scale).rounded(.up)
        y = -(topInDevice / scale - line.baseline) - thickness
      case "overline":
        y = ascent - autoThickness
      case "line-through":
        y = ascent / 3 - autoThickness / 2 - thickness / 2
      default: continue
      }
      let band = CGRect(x: x0, y: y, width: x1 - x0, height: thickness)
      if kind != "line-through" && skipInk {
        let dilation = min(thickness, fontHeight / 5)
        for piece in inkGaps(
          ctLine, text: text, range: CFRange(location: index, length: length), band: band,
          dilation: dilation)
        {
          result.append(DecorationRect(rect: piece, color: color, throughText: false))
        }
      } else {
        result.append(DecorationRect(rect: band, color: color, throughText: kind == "line-through"))
      }
    }
  }
  return result
}

/// Whether WebKit draws decorations straight through a character (CJK blocks) instead of skipping
/// its ink (`computeUnderlineType`).
func drawsOverGlyph(_ c: UInt32) -> Bool {
  let blocks: [ClosedRange<UInt32>] = [
    0x2E80...0x2EFF, 0x3000...0x303F, 0x3200...0x32FF, 0x3300...0x33FF, 0x3400...0x4DBF,
    0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0x20000...0x2A6DF, 0x2F800...0x2FA1F,
    0x31C0...0x31EF, 0x2A700...0x2B81F, 0x2FF0...0x2FFF, 0x10080...0x100FF, 0x1F200...0x1F2FF,
  ]
  return blocks.contains { $0.contains(c) }
}

/// The parts of `band` left after removing, per glyph, the x extent where the glyph's outline
/// crosses the band, dilated. Follows WebKit's `findPathIntersections`, which only looks at the
/// end points of curve segments, and `differenceWithDilation`.
func inkGaps(
  _ ctLine: CTLine, text: NSString, range: CFRange, band: CGRect, dilation: Double
) -> [CGRect] {
  var intersections: [(Double, Double)] = []
  let y1 = band.minY
  let y2 = band.maxY
  for run in CTLineGetGlyphRuns(ctLine) as! [CTRun] {
    let count = CTRunGetGlyphCount(run)
    guard count > 0 else { continue }
    let attributes = CTRunGetAttributes(run) as NSDictionary
    guard let fontValue = attributes[kCTFontAttributeName as String] else { continue }
    let font = fontValue as! CTFont
    var glyphs = [CGGlyph](repeating: 0, count: count)
    var positions = [CGPoint](repeating: .zero, count: count)
    var indices = [CFIndex](repeating: 0, count: count)
    CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
    CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
    CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
    let bold = attributes[syntheticBoldKey] as? Double
    for i in 0..<count {
      guard indices[i] >= range.location && indices[i] < range.location + range.length else {
        continue
      }
      let scalar =
        (text.substring(with: text.rangeOfComposedCharacterSequence(at: indices[i]))
        as String).unicodeScalars.first!.value
      if drawsOverGlyph(scalar) { continue }
      var transform = CGAffineTransform(translationX: positions[i].x, y: positions[i].y)
      guard let path = CTFontCreatePathForGlyph(font, glyphs[i], &transform) else { continue }
      var minX = Double.infinity
      var maxX = -Double.infinity
      var start = CGPoint.zero
      var current = CGPoint.zero
      func update(_ x: Double) {
        minX = min(minX, x)
        maxX = max(maxX, x)
      }
      func cross(_ y: Double, _ a: CGPoint, _ b: CGPoint) {
        guard (a.y - y) * (b.y - y) <= 0, a.y != b.y else { return }
        update(a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y))
      }
      func edge(to point: CGPoint) {
        cross(y1, current, point)
        cross(y2, current, point)
        if current.y >= y1 && current.y <= y2 { update(current.x) }
        current = point
      }
      path.applyWithBlock { element in
        let e = element.pointee
        switch e.type {
        case .moveToPoint:
          start = e.points[0]
          current = e.points[0]
        case .addLineToPoint: edge(to: e.points[0])
        case .addQuadCurveToPoint: edge(to: e.points[1])
        case .addCurveToPoint: edge(to: e.points[2])
        case .closeSubpath: edge(to: start)
        @unknown default: break
        }
      }
      if minX < maxX {
        intersections.append((minX, maxX))
        if let bold { intersections.append((minX + bold, maxX + bold)) }
      }
    }
  }
  intersections.sort { $0.0 < $1.0 }
  var begin = band.minX
  let end = band.maxX
  var pieces: [CGRect] = []
  for (b0, b1) in intersections {
    if begin >= end { break }
    let d0 = b0 - dilation
    let d1 = b1 + dilation
    if d0 >= end { break }
    if d0 - begin > dilation {
      pieces.append(CGRect(x: begin, y: band.minY, width: d0 - begin, height: band.height))
    }
    begin = max(begin, d1)
  }
  if end - begin > dilation {
    pieces.append(CGRect(x: begin, y: band.minY, width: end - begin, height: band.height))
  }
  return pieces
}

func draw(_ capture: Capture, into context: CGContext, scale: CGFloat) -> [LineReport] {
  var reports: [LineReport] = []
  let height = CGFloat(capture.height)
  for block in capture.blocks {
    // One typesetter per paragraph and paint; each line comes from WebKit's line range.
    func typesetter(_ paint: Paint) -> (CTTypesetter, [CFRange], NSString) {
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
      return (
        CTTypesetterCreateWithAttributedString(paragraph), ranges, paragraph.string as NSString
      )
    }
    let (fillSetter, ranges, paragraphText) = typesetter(.fill)
    let (strokeSetter, _, _) = typesetter(.stroke)
    let (bothSetter, _, _) = typesetter(.both)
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
      var ellipsis: (line: CTLine, x: Double)? = nil
      var truncatedX = line.left
      let rtl = block.direction == "rtl"
      let overflows =
        rtl ? line.left < block.content.x - 0.25 : line.right > contentRight + 0.25
      if clips, block.textOverflow == "ellipsis", overflows {
        // As WebKit's truncateOverflowingDisplayBoxes: keep the logical prefix that fits before
        // the ellipsis, trailing spaces included, always keeping the first character, and put
        // the ellipsis right after it (on the left in a right-to-left block).
        // CTLineCreateTruncatedLine would drop the trailing space.
        let available = rtl ? line.right - block.content.x : contentRight - line.left
        let token = CTLineCreateWithAttributedString(
          NSAttributedString(string: "\u{2026}", attributes: paragraphAttributes(of: line)))
        let tokenWidth = CTLineGetTypographicBounds(token, nil, nil, nil)
        let limit = available - tokenWidth
        let lineEnd = range.location + range.length
        func prefixWidth(_ end: Int) -> Double {
          CTLineGetTypographicBounds(
            CTTypesetterCreateLine(
              fillSetter, CFRange(location: range.location, length: end - range.location)),
            nil, nil, nil)
        }
        var end = paragraphText.rangeOfComposedCharacterSequence(at: range.location).upperBound
        while end < lineEnd {
          let next = paragraphText.rangeOfComposedCharacterSequence(at: end).upperBound
          if prefixWidth(next) > limit + 0.01 { break }
          end = next
        }
        let kept = CFRange(location: range.location, length: end - range.location)
        fillLine = CTTypesetterCreateLine(fillSetter, kept)
        strokeLine = CTTypesetterCreateLine(strokeSetter, kept)
        bothLine = CTTypesetterCreateLine(bothSetter, kept)
        let keptWidth = CTLineGetTypographicBounds(fillLine, nil, nil, nil)
        ellipsis = (token, rtl ? -tokenWidth : keptWidth)
        webkitWidth = available
        truncated = true
        truncatedX = rtl ? line.right - keptWidth : line.left
      }
      let typographic = CTLineGetTypographicBounds(fillLine, nil, nil, nil)
      let width = typographic - CTLineGetTrailingWhitespaceWidth(fillLine)
      var scaleX = 1.0
      if !truncated && width > webkitWidth + 0.25 {
        scaleX = max(compressLimit, webkitWidth / width)
      }
      let drawnWidth = width * scaleX
      let x: Double =
        if truncated { truncatedX } else {
          switch block.textAlign {
          case "center": (line.left + line.right) / 2 - drawnWidth / 2
          case "right", "end": line.right - drawnWidth
          default: line.left
          }
        }
      let first = line.segments[0]
      let stroked = line.segments.contains { $0.strokeWidth > 0 }
      let strokeFirst = first.paintOrder.hasPrefix("stroke")
      let decorationRects = decorations(
        line, ctLine: fillLine, text: paragraphText, scale: Double(scale))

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
          drawSyntheticBold(fillLine, context)
        } else if strokeFirst {
          CTLineDraw(strokeLine, context)
          context.textPosition = .zero
          CTLineDraw(fillLine, context)
          drawSyntheticBold(fillLine, context)
        } else {
          CTLineDraw(bothLine, context)
          drawSyntheticBold(bothLine, context)
        }
        if let ellipsis {
          context.textPosition = CGPoint(x: ellipsis.x, y: 0)
          CTLineDraw(ellipsis.line, context)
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

/// Draws the second impression of each synthetic bold run.
func drawSyntheticBold(_ line: CTLine, _ context: CGContext) {
  for run in CTLineGetGlyphRuns(line) as! [CTRun] {
    let attributes = CTRunGetAttributes(run) as NSDictionary
    guard let offset = attributes[syntheticBoldKey] as? Double else { continue }
    context.textPosition = CGPoint(x: offset, y: 0)
    CTRunDraw(run, context, CFRange(location: 0, length: 0))
  }
  context.textPosition = .zero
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
