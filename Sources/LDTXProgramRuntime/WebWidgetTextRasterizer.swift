// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreText
import Foundation
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Rasterizes captured text lines with CoreText into premultiplied RGBA textures, and keeps
/// recently used lines in a least-recently-used cache bounded by bytes.
///
/// Each cluster is drawn at the position WebKit laid it out at (`glyph.x`), so differences
/// between WebKit's and CoreText's shaping never shift the text. Confined to the renderer queue.
final class WebWidgetTextRasterizer {
  /// A rasterized line and the rectangle it covers in the item's untransformed CSS pixels.
  struct Line {
    var texture: MTLTexture
    var rect: SIMD4<Float>
    var byteCount: Int
  }

  struct Key: Hashable {
    var text: String
    var fontFamily: String
    var fontSizeBits: UInt32
    var fontWeight: UInt16
    var italic: Bool
    var color: String
    /// The raster scale as a power of two exponent.
    var scaleExponent: Int
    /// Cluster offsets from the line's left edge, in 1/64 CSS pixels.
    var offsets: [Int32]
  }

  private struct FontKey: Hashable {
    var family: String
    var sizeBits: UInt32
    var weight: UInt16
    var italic: Bool
  }

  /// The largest raster scale: a line is never drawn above 8 target pixels per CSS pixel.
  static let maximumScaleExponent = 3
  static let minimumScaleExponent = -2
  /// The longest side of a line texture.
  static let maximumDimension = 4_096

  private let device: MTLDevice
  private let byteLimit: Int
  private var lines: [Key: Line] = [:]
  /// Keys from least to most recently used.
  private var order: [Key] = []
  private var byteCount = 0
  private var fonts: [FontKey: CTFont] = [:]

  init(device: MTLDevice, byteLimit: Int = 64 << 20) {
    self.device = device
    self.byteLimit = byteLimit
  }

  var cachedByteCount: Int { byteCount }
  var cachedLineCount: Int { lines.count }

  /// The power-of-two raster scale exponent for a text item whose transform is `m`, drawn at
  /// `targetScale` target pixels per canvas pixel.
  static func scaleExponent(m: (Float, Float, Float, Float), targetScale: Float) -> Int {
    let scale =
      max((m.0 * m.0 + m.1 * m.1).squareRoot(), (m.2 * m.2 + m.3 * m.3).squareRoot())
      * targetScale
    guard scale.isFinite, scale > 0 else { return 0 }
    let exponent = Int(log2(scale).rounded(.up))
    return min(max(exponent, minimumScaleExponent), maximumScaleExponent)
  }

  /// The line texture for `item`, rasterizing and caching it if needed. Returns nil for a line
  /// with nothing to draw.
  func line(
    for item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, targetScale: Float
  ) -> Line? {
    guard let text = list.string(item.source), !text.isEmpty, item.fontSize.isFinite,
      item.fontSize > 0, item.w.isFinite, item.h.isFinite, item.w > 0, item.h > 0,
      let colorString = list.string(item.fill),
      let color = WebWidgetColor(css: colorString), color.alpha > 0
    else { return nil }
    let glyphs = list.glyphs[Int(item.glyphStart)..<Int(item.glyphStart + item.glyphCount)]
    let key = Key(
      text: text, fontFamily: list.string(item.fontFamily) ?? "",
      fontSizeBits: item.fontSize.bitPattern, fontWeight: item.fontWeight,
      italic: item.italic != 0, color: colorString,
      scaleExponent: Self.scaleExponent(
        m: (item.m.0, item.m.1, item.m.2, item.m.3), targetScale: targetScale),
      offsets: glyphs.map { Int32(((($0.x - item.x) * 64).rounded()).clamped(to: -1e9...1e9)) })
    if let line = lines[key] {
      touch(key)
      return line
    }
    guard let line = rasterize(key: key, item: item, glyphs: Array(glyphs), color: color) else {
      return nil
    }
    insert(line, for: key)
    return line
  }

  private func touch(_ key: Key) {
    if let index = order.lastIndex(of: key) { order.remove(at: index) }
    order.append(key)
  }

  private func insert(_ line: Line, for key: Key) {
    lines[key] = line
    order.append(key)
    byteCount += line.byteCount
    while byteCount > byteLimit, order.count > 1 {
      let evicted = order.removeFirst()
      if let removed = lines.removeValue(forKey: evicted) { byteCount -= removed.byteCount }
    }
  }

  private func rasterize(
    key: Key, item: LDTXWebWidgetItem, glyphs: [LDTXWebWidgetGlyph], color: WebWidgetColor
  ) -> Line? {
    let scale = Float(pow(2.0, Double(key.scaleExponent)))
    let font = font(
      FontKey(
        family: key.fontFamily, sizeBits: key.fontSizeBits, weight: key.fontWeight,
        italic: key.italic), size: CGFloat(item.fontSize * scale))
    // Room for overhangs: italics, descenders and glyphs taller than the line box.
    let padding = item.fontSize * 0.5
    var rect = SIMD4<Float>(item.x - padding, item.y - padding, item.w + 2 * padding, 0)
    rect.w = item.h + 2 * padding
    let width = Int((rect.z * scale).rounded(.up))
    let height = Int((rect.w * scale).rounded(.up))
    guard width > 0, height > 0, width <= Self.maximumDimension,
      height <= Self.maximumDimension
    else { return nil }

    let bytesPerRow = width * 4
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { return nil }
    context.setShouldAntialias(true)
    context.setShouldSubpixelPositionFonts(true)
    context.setAllowsFontSubpixelPositioning(true)
    let straight =
      color.alpha > 0
      ? CGColor(
        srgbRed: CGFloat(color.red / color.alpha), green: CGFloat(color.green / color.alpha),
        blue: CGFloat(color.blue / color.alpha), alpha: CGFloat(color.alpha))
      : CGColor(gray: 0, alpha: 0)
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): straight,
    ]
    // Center the font's ascent and descent in the line box, as CSS does for a single font.
    let ascent = Float(CTFontGetAscent(font)) / scale
    let descent = Float(CTFontGetDescent(font)) / scale
    let baselineFromTop = padding + (item.h - (ascent + descent)) / 2 + ascent
    let baseline = CGFloat((rect.w - baselineFromTop) * scale)

    let units = Array(key.text.utf16)
    var offset = 0
    var drawn = false
    for (index, glyph) in glyphs.enumerated() {
      let length = Int(glyph.length)
      defer { offset += length }
      guard length > 0, offset + length <= units.count else { continue }
      let cluster = String(decoding: units[offset..<offset + length], as: UTF16.self)
      guard !cluster.allSatisfy(\.isWhitespace) else { continue }
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: cluster, attributes: attributes))
      let x = (Float(key.offsets[index]) / 64 + padding) * scale
      context.textPosition = CGPoint(x: CGFloat(x), y: baseline)
      CTLineDraw(line, context)
      drawn = true
    }
    guard drawn, let data = context.data else { return nil }

    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data,
      bytesPerRow: bytesPerRow)
    return Line(texture: texture, rect: rect, byteCount: bytesPerRow * height)
  }

  private func font(_ key: FontKey, size: CGFloat) -> CTFont {
    var key = key
    key.sizeBits = Float(size).bitPattern
    if let font = fonts[key] { return font }
    let font = Self.resolveFont(
      family: key.family, size: size, weight: key.weight, italic: key.italic)
    if fonts.count > 256 { fonts.removeAll() }
    fonts[key] = font
    return font
  }

  /// Resolves a CSS `font-family` list: the first installed family wins, generic families map
  /// to system fonts, and the system font is the last resort. CoreText falls back per character
  /// for glyphs the chosen font lacks.
  static func resolveFont(family: String, size: CGFloat, weight: UInt16, italic: Bool) -> CTFont {
    var traits: [CFString: Any] = [kCTFontWeightTrait: cssWeight(weight)]
    if italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
    for name in families(family) {
      let base: CTFontDescriptor
      if let generic = genericFont(name, size: size) {
        base = CTFontCopyFontDescriptor(generic)
      } else {
        let requested = CTFontDescriptorCreateWithAttributes(
          [kCTFontFamilyNameAttribute: name] as CFDictionary)
        guard
          let matched = CTFontDescriptorCreateMatchingFontDescriptor(requested, nil),
          let matchedFamily = CTFontDescriptorCopyAttribute(matched, kCTFontFamilyNameAttribute)
            as? String,
          matchedFamily.caseInsensitiveCompare(name) == .orderedSame
        else { continue }
        base = matched
      }
      return styled(base, traits: traits, size: size)
    }
    return styled(
      CTFontCopyFontDescriptor(genericFont("sans-serif", size: size)!), traits: traits,
      size: size)
  }

  private static func styled(
    _ descriptor: CTFontDescriptor, traits: [CFString: Any], size: CGFloat
  ) -> CTFont {
    let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute)
    var attributes: [CFString: Any] = [kCTFontTraitsAttribute: traits]
    if let family { attributes[kCTFontFamilyNameAttribute] = family }
    let styled = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
    let matched = CTFontDescriptorCreateMatchingFontDescriptor(styled, nil) ?? descriptor
    return CTFontCreateWithFontDescriptor(matched, size, nil)
  }

  /// The names in a CSS `font-family` list, without quotes.
  static func families(_ list: String) -> [String] {
    list.split(separator: ",").compactMap {
      var name = $0.trimmingCharacters(in: .whitespaces)
      if name.count >= 2, let first = name.first, first == "\"" || first == "'",
        name.last == first
      {
        name = String(name.dropFirst().dropLast())
      }
      return name.isEmpty ? nil : name
    }
  }

  private static func genericFont(_ name: String, size: CGFloat) -> CTFont? {
    switch name.lowercased() {
    case "sans-serif", "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif",
      "ui-rounded", "fantasy", "emoji":
      CTFontCreateUIFontForLanguage(.system, size, nil)
    case "serif", "ui-serif", "cursive":
      CTFontCreateWithName("Times New Roman" as CFString, size, nil)
    case "monospace", "ui-monospace":
      CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
    default:
      nil
    }
  }

  /// Maps a CSS weight (100–900) to a CoreText weight trait (-1–1).
  static func cssWeight(_ weight: UInt16) -> CGFloat {
    let points: [(UInt16, CGFloat)] = [
      (100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23), (600, 0.3), (700, 0.4),
      (800, 0.56), (900, 0.62),
    ]
    let weight = min(max(weight == 0 ? 400 : weight, 100), 900)
    for (index, point) in points.enumerated().dropFirst() where weight <= point.0 {
      let previous = points[index - 1]
      let fraction = CGFloat(weight - previous.0) / CGFloat(point.0 - previous.0)
      return previous.1 + (point.1 - previous.1) * fraction
    }
    return 0.62
  }
}

extension Float {
  fileprivate func clamped(to range: ClosedRange<Float>) -> Float {
    isFinite ? Swift.min(Swift.max(self, range.lowerBound), range.upperBound) : 0
  }
}
