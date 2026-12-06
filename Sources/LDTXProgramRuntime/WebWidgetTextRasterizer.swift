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
  /// A rasterized line and the rectangle it covers in the item's untransformed CSS pixels. In
  /// the cache, the rectangle is relative to the item's origin.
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
    var heightBits: UInt32
    /// Where the item's origin falls within a target pixel, in 1/64 pixels, when the line is
    /// drawn pixel for pixel; zero otherwise.
    var phaseX: Int
    var phaseY: Int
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
  private var fonts: [FontKey: ResolvedFont] = [:]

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
    let exponent = Self.scaleExponent(
      m: (item.m.0, item.m.1, item.m.2, item.m.3), targetScale: targetScale)
    let phase = Self.pixelPhase(
      item: item, scale: pow(2, Float(exponent)), targetScale: targetScale)
    let key = Key(
      text: text, fontFamily: list.string(item.fontFamily) ?? "",
      fontSizeBits: item.fontSize.bitPattern, fontWeight: item.fontWeight,
      italic: item.italic != 0, color: colorString, scaleExponent: exponent,
      offsets: glyphs.map { Int32(((($0.x - item.x) * 64).rounded()).clamped(to: -1e9...1e9)) },
      heightBits: item.h.bitPattern, phaseX: phase.x, phaseY: phase.y)
    var line: Line
    if let cached = lines[key] {
      touch(key)
      line = cached
    } else {
      guard let rasterized = rasterize(key: key, item: item, glyphs: Array(glyphs), color: color)
      else { return nil }
      insert(rasterized, for: key)
      line = rasterized
    }
    line.rect.x += item.x
    line.rect.y += item.y
    return line
  }

  /// Each cluster's offset from the line's left edge in CSS pixels. WebKit reports a cluster's
  /// position from a range's client rect, which floors the offset within its text box to a whole
  /// CSS pixel, while it draws glyphs at fractional advances. So when CoreText's layout of the
  /// whole line, with synthetic bold's extra advance of size / 36 per glyph, puts a cluster in
  /// the whole pixel WebKit reported, the cluster is drawn at CoreText's offset; otherwise, as
  /// when shaping or spacing differs, at WebKit's.
  static func clusterOffsets(
    text: String, attributes: [NSAttributedString.Key: Any], lengths: [Int], captured: [Float],
    synthesis: Synthesis
  ) -> [Float] {
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: text, attributes: attributes))
    // The leftmost glyph origin of each UTF-16 index.
    var origins: [Int: CGFloat] = [:]
    var extra: CGFloat = 0
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String]
      let bold = font.map { synthesis.bold($0 as! CTFont) } ?? false
      let advance = bold ? CTFontGetSize(font as! CTFont) / 36 : 0
      var positions = [CGPoint](repeating: .zero, count: count)
      var indices = [CFIndex](repeating: 0, count: count)
      CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
      CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
      for (position, index) in zip(positions, indices) {
        origins[index] = min(origins[index] ?? .infinity, position.x + extra)
        extra += advance
      }
    }
    var offsets: [Float] = []
    var start = 0
    for (index, length) in lengths.enumerated() {
      defer { start += max(length, 0) }
      let reported = index < captured.count ? captured[index] : 0
      let laidOut = (start..<start + max(length, 0)).compactMap { origins[$0] }.min()
      if let laidOut, case let x = Float(laidOut), x >= reported - 1 / 128,
        x < reported + 1 + 1 / 128
      {
        offsets.append(x)
      } else {
        offsets.append(reported)
      }
    }
    return offsets
  }

  /// Where the item's origin falls within a target pixel, in 1/64 pixels, when its transform
  /// maps raster pixels one to one onto target pixels; (0, 0) otherwise. A line drawn with this
  /// phase and placed on whole target pixels lands its glyphs where WebKit draws them, so Core
  /// Graphics quantizes each glyph and synthetic bold impression to the same device pixels.
  static func pixelPhase(item: LDTXWebWidgetItem, scale: Float, targetScale: Float) -> (
    x: Int, y: Int
  ) {
    guard item.m.1 == 0, item.m.2 == 0, item.m.0 * targetScale == scale,
      item.m.3 * targetScale == scale
    else { return (0, 0) }
    func phase(_ value: Float) -> Int {
      guard value.isFinite else { return 0 }
      return Int(((value - value.rounded(.down)) * 64).rounded(.down))
    }
    return (
      phase(item.x * scale + item.m.4 * targetScale),
      phase(item.y * scale + item.m.5 * targetScale)
    )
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
    let resolved = font(
      FontKey(
        family: key.fontFamily, sizeBits: key.fontSizeBits, weight: key.fontWeight,
        italic: key.italic), size: CGFloat(item.fontSize))
    let font = resolved.font
    // Room for overhangs: italics, descenders and glyphs taller than the line box, in whole
    // raster pixels. The item's origin sits `phase` into the first pixel after the padding.
    let padding = (item.fontSize * 0.5 * scale).rounded(.up)
    let phaseX = Float(key.phaseX) / 64
    let phaseY = Float(key.phaseY) / 64
    let width = Int((item.w * scale + 2 * padding).rounded(.up)) + 1
    let height = Int((item.h * scale + 2 * padding).rounded(.up)) + 1
    let rect = SIMD4<Float>(
      -(padding + phaseX) / scale, -(padding + phaseY) / scale, Float(width) / scale,
      Float(height) / scale)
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
    // The font stays at the CSS size and the context is scaled, as WebKit draws on a device
    // scaled context: a variable font such as the system font picks its optical size and
    // tracking by point size, so a font made at the raster size would draw other glyphs.
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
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
    // The rect is the content area, so the baseline sits the font's descent above its bottom.
    // WebKit's ascent can differ from CoreText's (Times, Helvetica and Courier get 15% more),
    // but its descent is CoreText's. WebKit's baseline lands on the nearest whole device pixel,
    // while Core Graphics would floor it in this bottom-up context, so it is rounded here.
    let baselineFromTop =
      (padding + phaseY + (item.h - Float(CTFontGetDescent(font))) * scale).rounded()
    let baseline = CGFloat((Float(height) - baselineFromTop) / scale)

    let synthesis = Synthesis(
      weight: key.fontWeight, italic: key.italic, systemCascade: resolved.systemCascade)
    let units = Array(key.text.utf16)
    let offsets = Self.clusterOffsets(
      text: key.text, attributes: attributes, lengths: glyphs.map { Int($0.length) },
      captured: key.offsets.map { Float($0) / 64 }, synthesis: synthesis)
    let bold = BoldLayer(width: width, height: height, transform: context.ctm)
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
      let x = offsets[index] + (padding + phaseX) / scale
      Self.draw(
        line, in: context, at: CGPoint(x: CGFloat(x), y: baseline), synthesis: synthesis,
        bold: bold)
      drawn = true
    }
    bold.composite(into: context, color: straight)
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

  private func font(_ key: FontKey, size: CGFloat) -> ResolvedFont {
    var key = key
    key.sizeBits = Float(size).bitPattern
    if let font = fonts[key] { return font }
    let font = Self.resolve(
      family: key.family, size: size, weight: key.weight, italic: key.italic)
    if fonts.count > 256 { fonts.removeAll() }
    fonts[key] = font
    return font
  }

  /// A resolved `font-family` list: the primary font, and when it is the system font, the
  /// PostScript names of the fonts in its cascade list.
  struct ResolvedFont {
    var font: CTFont
    var systemCascade: Set<String> = []
  }

  /// Which faces WebKit synthesizes for a text run (`computeNecessarySynthesis`): bold when the
  /// weight is 600 or more and a run's font lacks the bold trait, oblique when italic is asked
  /// for and the font lacks the italic trait. Each run is judged by its own font, so fallback
  /// fonts are synthesized too, including those of the system font. Apple Color Emoji is never
  /// synthesized. WebKit's `isPlatformFont` exemption covers only font cascades built straight
  /// from a platform font for native controls, never a CSS family such as `system-ui`.
  ///
  /// WebKit expands `system-ui` and `ui-*` into the system font and the fonts of its CoreText
  /// cascade list, and never synthesizes bold for those (`FontFamilySpecificationCoreText`), so
  /// a run whose font is in `systemCascade` is not emboldened. Fonts outside the list come from
  /// WebKit's system fallback and are emboldened.
  struct Synthesis {
    var weight: UInt16
    var italic: Bool
    var systemCascade: Set<String>

    init(weight: UInt16, italic: Bool, systemCascade: Set<String> = []) {
      self.weight = weight == 0 ? 400 : weight
      self.italic = italic
      self.systemCascade = systemCascade
    }

    func bold(_ font: CTFont) -> Bool {
      weight >= 600 && !Self.isAppleColorEmoji(font)
        && !CTFontGetSymbolicTraits(font).contains(.traitBold)
        && !systemCascade.contains(CTFontCopyPostScriptName(font) as String)
    }

    func oblique(_ font: CTFont) -> Bool {
      italic && !Self.isAppleColorEmoji(font)
        && !CTFontGetSymbolicTraits(font).contains(.traitItalic)
    }

    private static func isAppleColorEmoji(_ font: CTFont) -> Bool {
      ["AppleColorEmoji", ".AppleColorEmojiUI"].contains(CTFontCopyPostScriptName(font) as String)
    }
  }

  /// WebKit's synthetic oblique angle (`FontCascade::syntheticObliqueAngle`), as a skew.
  static let syntheticObliqueSkew = CGFloat(tan(14 * Double.pi / 180))

  /// Draws `line` with its baseline origin at `origin`, synthesizing bold and oblique per glyph
  /// run as WebKit does: an oblique run is skewed by the text matrix, and a bold run is drawn at
  /// 0, d / 2 (twice) and d to the right, where d is the font size / 36. WebKit's source draws
  /// only 0 and d (`FontCascadeCoreText.cpp`), but the WebKit in macOS draws the two-impression
  /// run twice, the second time d / 2 over; pixel fits matched that at every size from 12px to
  /// 48px, with Core Graphics snapping each impression to the device pixel grid in both.
  /// Advances are unchanged; cluster positions come from WebKit.
  ///
  /// The line's origin goes into the glyph positions given to `CTFontDrawGlyphs`, not into the
  /// text matrix: a fractional translation in the text matrix resamples a color bitmap glyph
  /// such as an emoji, so it would land a fraction of a pixel off WebKit's. Outline glyphs come
  /// out the same either way.
  ///
  /// With `bold`, synthetic bold runs are drawn into that layer instead of `context`, so their
  /// overlapping impressions composite as they do in WebKit.
  static func draw(
    _ line: CTLine, in context: CGContext, at origin: CGPoint, synthesis: Synthesis,
    bold: BoldLayer? = nil
  ) {
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let attributes = CTRunGetAttributes(run) as NSDictionary
      guard let value = attributes[kCTFontAttributeName as String] else { continue }
      let font = value as! CTFont
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var positions = [CGPoint](repeating: .zero, count: count)
      CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
      CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
      let emboldened = synthesis.bold(font)
      let target = emboldened ? bold?.context ?? context : context
      if target !== context {
        target.setFillColor(gray: 0, alpha: 1)
      } else if let color = attributes[kCTForegroundColorAttributeName as String] {
        context.setFillColor(color as! CGColor)
      }
      let skew = synthesis.oblique(font) ? syntheticObliqueSkew : 0
      let offsets: [CGFloat] =
        emboldened ? syntheticBoldImpressions.map { $0 * CTFontGetSize(font) / 36 } : [0]
      // The baseline stays in the text matrix, because the matrix skews the positions too. It
      // falls on a whole device pixel, so it does not resample bitmaps.
      target.textMatrix = CGAffineTransform(a: 1, b: 0, c: skew, d: 1, tx: 0, ty: origin.y)
      for offset in offsets {
        let placed = positions.map { CGPoint(x: $0.x + origin.x + offset, y: $0.y) }
        CTFontDrawGlyphs(font, glyphs, placed, count, target)
      }
      target.textMatrix = .identity
    }
  }

  /// Where synthetic bold runs are drawn before they reach the line's texture. WebKit draws each
  /// impression of a bold run over an opaque page, so where impressions overlap, each one darkens
  /// the color under it, rounded in 8 bits. Drawn over a transparent texture, the same impressions
  /// would accumulate alpha instead and round the other way, leaving overlaps up to 3 / 255
  /// lighter than WebKit's. The layer is opaque white with the impressions drawn in black, and
  /// its inverse is the coverage the text color is filled through.
  ///
  /// The layer is made on first use, so lines without synthetic bold don't pay for it.
  final class BoldLayer {
    private let width: Int
    private let height: Int
    private let transform: CGAffineTransform
    private var layer: CGContext?

    /// A layer the size of a line's texture, with the line context's user space `transform`.
    init(width: Int, height: Int, transform: CGAffineTransform) {
      self.width = width
      self.height = height
      self.transform = transform
    }

    /// The opaque white layer bold runs are drawn into, or nil if it can't be made.
    var context: CGContext? {
      if let layer { return layer }
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return nil }
      context.setFillColor(gray: 1, alpha: 1)
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
      context.setShouldAntialias(true)
      context.setShouldSubpixelPositionFonts(true)
      context.setAllowsFontSubpixelPositioning(true)
      context.concatenate(transform)
      layer = context
      return context
    }

    /// Fills `color` into `target` through the coverage of what was drawn, if anything was.
    func composite(into target: CGContext, color: CGColor) {
      guard let data = layer?.data else { return }
      let pixels = data.assumingMemoryBound(to: UInt8.self)
      var coverage = [UInt8](repeating: 0, count: width * height)
      var any = false
      for index in coverage.indices {
        let value = 255 - pixels[index * 4]
        coverage[index] = value
        any = any || value != 0
      }
      guard any,
        let provider = CGDataProvider(data: Data(coverage) as CFData),
        let mask = CGImage(
          width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
      else { return }
      let bounds = CGRect(x: 0, y: 0, width: width, height: height)
      target.saveGState()
      target.concatenate(target.ctm.inverted())
      target.clip(to: bounds, mask: mask)
      target.setFillColor(color)
      target.fill(bounds)
      target.restoreGState()
    }
  }

  /// Where a synthetic bold run is drawn, in multiples of the font size / 36.
  static let syntheticBoldImpressions: [CGFloat] = [0, 0.5, 0.5, 1]

  /// Resolves a CSS `font-family` list as WebKit does (docs/web-widget-text.md, Fonts): the
  /// first installed family wins and its face is chosen by CSS font matching; generic families
  /// map to WebKit's default families; when nothing matches, the standard family (Times) is
  /// used. CoreText falls back per character for glyphs the chosen font lacks.
  static func resolveFont(family: String, size: CGFloat, weight: UInt16, italic: Bool) -> CTFont {
    resolve(family: family, size: size, weight: weight, italic: italic).font
  }

  /// `resolveFont`, with the system font's cascade list when the system font was chosen.
  static func resolve(family: String, size: CGFloat, weight: UInt16, italic: Bool) -> ResolvedFont {
    let weight = weight == 0 ? 400 : weight
    for name in families(family) {
      if let font = genericFont(name, size: size, weight: weight, italic: italic) {
        return font
      }
      if let font = installedFont(name, size: size, weight: weight, italic: italic) {
        return ResolvedFont(font: font)
      }
    }
    return ResolvedFont(
      font: installedFont(standardFamily, size: size, weight: weight, italic: italic)
        ?? CTFontCreateWithName(standardFamily as CFString, size, nil))
  }

  /// The PostScript names of `font` and of the fonts in its CoreText cascade list, which WebKit
  /// uses as the families of `system-ui` (`SystemFontDatabaseCoreText::computeCascadeList`).
  static func cascadeNames(_ font: CTFont) -> Set<String> {
    var names: Set<String> = [CTFontCopyPostScriptName(font) as String]
    let list = CTFontCopyDefaultCascadeListForLanguages(font, nil) as? [CTFontDescriptor] ?? []
    for descriptor in list {
      if let name = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String {
        names.insert(name)
      }
    }
    return names
  }

  /// WebKit's standard font family on macOS, used when no family in the list is installed.
  static let standardFamily = "Times"

  /// The face of the installed family `name` that CSS font matching picks, or nil when no
  /// family of that name is installed. With the family name as a mandatory attribute, CoreText
  /// returns only that family's faces and matches the name case-insensitively and by any
  /// localized name, whatever the user's language.
  private static func installedFont(
    _ name: String, size: CGFloat, weight: UInt16, italic: Bool
  ) -> CTFont? {
    let requested = CTFontDescriptorCreateWithAttributes(
      [kCTFontFamilyNameAttribute: name] as CFDictionary)
    let mandatory = Set([kCTFontFamilyNameAttribute as String]) as NSSet as CFSet
    guard
      let members = CTFontDescriptorCreateMatchingFontDescriptors(requested, mandatory)
        as? [CTFontDescriptor],
      let face = matchFace(
        members.map(Face.init(descriptor:)), weight: Double(weight), italic: italic)
    else { return nil }
    return CTFontCreateWithFontDescriptor(face.descriptor, size, nil)
  }

  /// A face of an installed family with the values CSS font matching compares.
  struct Face {
    var descriptor: CTFontDescriptor
    /// The CSS weight (1–1000).
    var weight: Double
    /// The OS/2 width class (1–9, 5 is normal).
    var width: Int
    var italic: Bool

    /// Reads the face's CSS weight and width from its OS/2 `usWeightClass` and `usWidthClass`,
    /// which give the same choices as the private `kCTFontCSSWeightAttribute` WebKit reads. Without
    /// an OS/2 table the weight comes from `kCTFontWeightTrait` through WebKit's keyframes.
    init(descriptor: CTFontDescriptor) {
      let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
      let traits = CTFontCopyTraits(font) as NSDictionary
      self.descriptor = descriptor
      weight = WebWidgetTextRasterizer.normalizeCTWeight(
        traits[kCTFontWeightTrait as String] as? Double ?? 0)
      width = 5
      italic = CTFontGetSymbolicTraits(font).contains(.traitItalic)
      if let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?,
        table.count >= 8
      {
        let bytes = [UInt8](table.prefix(8))
        let weightClass = Int(bytes[4]) << 8 | Int(bytes[5])
        let widthClass = Int(bytes[6]) << 8 | Int(bytes[7])
        if (1...1000).contains(weightClass) { weight = Double(weightClass) }
        if (1...9).contains(widthClass) { width = widthClass }
      }
    }

    init(descriptor: CTFontDescriptor, weight: Double, width: Int, italic: Bool) {
      self.descriptor = descriptor
      self.weight = weight
      self.width = width
      self.italic = italic
    }
  }

  /// The CSS Fonts 4 font matching algorithm (§5.2, step 4) for `font-stretch: normal`: width,
  /// then style, then weight.
  static func matchFace(_ faces: [Face], weight desired: Double, italic: Bool) -> Face? {
    guard !faces.isEmpty else { return nil }
    // Width: normal if present, else the nearest narrower, else the nearest wider.
    let widths = Set(faces.map(\.width))
    let width =
      widths.contains(5)
      ? 5 : (widths.filter { $0 < 5 }.max() ?? widths.filter { $0 > 5 }.min() ?? 5)
    var candidates = faces.filter { $0.width == width }
    // Style: the requested style if any face has it, otherwise the other.
    let styled = candidates.filter { $0.italic == italic }
    if !styled.isEmpty { candidates = styled }
    // Weight.
    let lighter = candidates.filter { $0.weight < desired }.max { $0.weight < $1.weight }
    let heavier = candidates.filter { $0.weight > desired }.min { $0.weight < $1.weight }
    if let exact = candidates.first(where: { $0.weight == desired }) { return exact }
    if desired >= 400 && desired <= 500 {
      if let face = heavier, face.weight <= 500 { return face }
      return lighter ?? heavier
    }
    return desired < 400 ? (lighter ?? heavier) : (heavier ?? lighter)
  }

  /// The system font styled by its weight and italic traits.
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

  /// WebKit's `normalizeCTWeight`: maps a CoreText weight trait to a CSS weight by keyframes
  /// taken from San Francisco's named weights.
  static func normalizeCTWeight(_ value: Double) -> Double {
    let keyframes: [(ct: Double, css: Double)] = [
      (-0.8, 30), (-0.4, 274), (0, 400), (0.23, 510), (0.3, 590), (0.4, 700), (0.56, 860),
      (0.62, 1000),
    ]
    guard value > keyframes[0].ct else { return keyframes[0].css }
    for (before, after) in zip(keyframes, keyframes.dropFirst()) where value <= after.ct {
      return before.css + (value - before.ct) / (after.ct - before.ct) * (after.css - before.css)
    }
    return keyframes[keyframes.count - 1].css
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

  /// Generic families. `system-ui` and `ui-*` use the system font, which is one variable family
  /// styled through its weight trait. The others map to WebKit's default families on macOS
  /// (`UnifiedWebPreferences.yaml`) and are matched like any installed family.
  private static func genericFont(
    _ name: String, size: CGFloat, weight: UInt16, italic: Bool
  ) -> ResolvedFont? {
    let systemFont: CTFontUIFontType
    switch name.lowercased() {
    case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif", "ui-rounded":
      systemFont = .system
    case "ui-monospace":
      systemFont = .userFixedPitch
    default:
      guard let family = defaultFamilies[name.lowercased()] else { return nil }
      return installedFont(family, size: size, weight: weight, italic: italic).map {
        ResolvedFont(font: $0)
      }
    }
    guard let base = CTFontCreateUIFontForLanguage(systemFont, size, nil) else { return nil }
    var traits: [CFString: Any] = [kCTFontWeightTrait: cssWeight(weight)]
    if italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
    let font = styled(CTFontCopyFontDescriptor(base), traits: traits, size: size)
    return ResolvedFont(font: font, systemCascade: cascadeNames(font))
  }

  /// WebKit's default families on macOS for the other generic families.
  private static let defaultFamilies = [
    "sans-serif": "Helvetica", "serif": "Times", "ui-serif": "Times", "monospace": "Courier",
    "cursive": "Apple Chancery", "fantasy": "Papyrus", "emoji": "Apple Color Emoji",
  ]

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
