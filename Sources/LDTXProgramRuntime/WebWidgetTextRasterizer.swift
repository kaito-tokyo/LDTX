// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics
import CoreText
import Foundation
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal

/// Rasterizes captured text lines with CoreText into coverage and color textures, and keeps
/// recently used lines in a least-recently-used cache bounded by bytes.
///
/// Each cluster is drawn at the position WebKit laid it out at (`glyph.x`), so differences
/// between WebKit's and CoreText's shaping never shift the text. Confined to the renderer queue.
final class WebWidgetTextRasterizer {
  /// A rasterized line and the rectangle it covers in the item's untransformed CSS pixels. In
  /// the cache, the rectangle is relative to the item's origin.
  ///
  /// The renderer fills the text color through `coverage` as Core Graphics composites text
  /// (`webWidgetTextFragment`), one slice after another. `coverage` is an 8-bit texture array
  /// whose slice k holds, at each pixel, the coverage of the k-th glyph drawn over it in WebKit's
  /// order (see `Layers`). Regular text whose glyphs don't overlap has one slice; synthetic bold
  /// usually has four, one per impression. Color glyphs such as emoji are drawn in their own
  /// colors into `color`, a premultiplied RGBA texture that is blended as is, cropped to
  /// `colorRect`. At least one of the two is present.
  struct Line {
    var coverage: MTLTexture?
    var color: MTLTexture?
    var rect: SIMD4<Float>
    /// The rectangle `color` covers, in the same pixels as `rect`: its color glyphs' pixels and
    /// a transparent pixel around them, so sampling it between pixels blends as the whole layer
    /// would (H41).
    var colorRect = SIMD4<Float>(0, 0, 0, 0)
    /// The rectangle `coverage` covers, cropped as `color` is (H42).
    var coverageRect = SIMD4<Float>(0, 0, 0, 0)
    var byteCount: Int
    /// The line as glyph rasters in `atlas`, drawn in order, instead of `coverage`.
    var glyphs: [GlyphQuad] = []
    var atlas: MTLTexture?
    /// The line's color glyphs as rasters in `colorAtlas`, drawn before `glyphs` as the color
    /// layer is drawn before the coverage (H39).
    var colorGlyphs: [GlyphQuad] = []
    var colorAtlas: MTLTexture?
    /// Whether the rectangles are in canvas pixels and drawn without the item's transform: a
    /// line rasterized under its transform (H71).
    var untransformed = false
  }

  /// A glyph raster drawn at `rect`, in the item's untransformed CSS pixels, from the atlas
  /// texels `texels` (x, y, width, height).
  struct GlyphQuad {
    var rect: SIMD4<Float>
    var texels: SIMD4<Float>
  }

  struct Key: Hashable {
    /// This key at phase zero, which names the line's layout.
    var phaseless: Key {
      var key = self
      key.phaseX = 0
      key.phaseY = 0
      return key
    }

    var text: String
    var fontFamily: String
    var fontSizeBits: UInt32
    var fontWeight: UInt16
    var italic: Bool
    /// CSS letter-spacing, which a typeset line is laid out with.
    var letterSpacingBits: UInt32
    /// CSS word-spacing, which a typeset line adds to its spaces.
    var wordSpacingBits: UInt32
    /// The text color: Core Graphics' font smoothing thickens glyphs by their color.
    var color: String
    /// The raster scale as a power of two exponent.
    var scaleExponent: Int
    /// Cluster offsets from the line's left edge, in 1/64 CSS pixels, or nil for a typeset line,
    /// which CoreText lays out on its own.
    var offsets: [Int32]?
    var heightBits: UInt32
    /// Where the item's origin falls within a target pixel, in `phaseSteps` steps, when the
    /// line is drawn pixel for pixel; zero otherwise.
    var phaseX: Int
    var phaseY: Int
    /// Whether the line is drawn pixel for pixel, so its glyphs can come from the atlas.
    var aligned: Bool
    /// For a line rasterized under its item's transform, the bit patterns of the transform's
    /// linear part and the target scale; the phases are then those of the item's origin in
    /// target pixels (H71).
    var device: [UInt32]? = nil
    /// For a text shadow, the bit pattern of its blur in CSS pixels; zero for text (H139).
    var blurBits: UInt32 = 0
    /// Whether digits take the font's tabular figures, as WebKit draws a list marker (H149).
    var tabular = false
    /// For a tabular line, the bit pattern of its width, at whose end the line ends: the capture
    /// measures it without tabular figures, which the canvas lacks (H149).
    var tabularWidthBits: UInt32 = 0
    /// For a stroked line, the bit pattern of its stroke width in CSS pixels; zero for a filled
    /// one (H153).
    var strokeBits: UInt32 = 0
    /// Whether the line is drawn without font smoothing, as WebKit fills stroked text (H153).
    var unsmoothed = false
    /// Whether lowercase letters take the font's small capitals (H189).
    var smallCaps = false
    /// For one upright cluster of vertical text, the bit pattern of its line's width, across
    /// whose center it is drawn; zero otherwise (H187).
    var uprightWidthBits: UInt32 = 0
    /// Whether the line is an emphasis mark whose source ends with the cluster it marks (H195).
    var emphasis = false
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
  /// The longest side of a line texture: the largest Apple GPUs support, so a long line of text
  /// stays at its raster scale (H45).
  static let maximumDimension = 16_384
  /// The most pixels a line texture covers, which bounds each slice's memory as a 4096-pixel
  /// square did.
  static let maximumArea = 4_096 * 4_096

  private let device: MTLDevice
  private let byteLimit: Int
  private var lines: [Key: (line: Line, lastUse: Int)] = [:]
  /// Uses in order, oldest first. A key may appear more than once; only the entry whose stamp
  /// matches the line's `lastUse` counts, so a use appends instead of searching.
  private var uses: [(key: Key, stamp: Int)] = []
  /// Where the live part of `uses` starts; entries before it have been evicted or superseded.
  private var usesStart = 0
  private var useCount = 0
  private var byteCount = 0
  private var fonts: [FontKey: ResolvedFont] = [:]
  /// Parsed text colors: a line's color is read every frame.
  private var colors: [String: WebWidgetColor?] = [:]
  /// The raster scale each line too wide for a texture at its own was drawn at (H44).
  private var lowered: [Key: Key] = [:]
  static let loweredLimit = 1_024
  static let colorLimit = 4_096

  /// A line's clusters laid out without its phase: a moving line is laid out once.
  private var layouts: [Key: Layout] = [:]
  static let layoutLimit = 4_096

  /// A non-blank cluster of a line, its offset from the line's left edge in CSS pixels, and
  /// its glyph runs.
  struct Cluster {
    var offset: Float
    var runs: [Run]
  }

  /// A line laid out without its phase: its font, opaque fill and descent, its clusters, and,
  /// once it is placed in the atlas, its glyphs in the order they are composited and its last
  /// placement.
  final class Layout {
    let font: ResolvedFont
    let fill: CGColor
    let descent: CGFloat
    /// Built when first drawn into a texture: a typeset line placed in the atlas never needs
    /// them (H35).
    lazy var clusters: [Cluster] = makeClusters()
    private let makeClusters: () -> [Cluster]
    /// A typeset line without letter-spacing as CoreText laid it out whole, with its clusters'
    /// UTF-16 ranges and offsets, from which it is planned directly.
    let whole: (line: CTLine, ranges: [Range<Int>], offsets: [Float], synthesis: Synthesis)?
    /// Nil until planned; then empty when the line has color glyphs or no glyph rasters.
    var plan: [PlannedGlyph]?
    /// The line last placed in the atlas and its phase. A still line is drawn from it on every
    /// frame, and a moving line replaces it, so phases do not fill the line cache.
    var placed: (phaseX: Int, phaseY: Int, line: Line)?

    init(
      font: ResolvedFont, fill: CGColor, descent: CGFloat,
      whole: (line: CTLine, ranges: [Range<Int>], offsets: [Float], synthesis: Synthesis)? = nil,
      clusters: @escaping () -> [Cluster]
    ) {
      self.font = font
      self.fill = fill
      self.descent = descent
      self.whole = whole
      self.makeClusters = clusters
    }
  }

  /// A glyph impression of a laid out line in compositing order, with what placing it at a
  /// phase needs: its run's font, interned style and skew, its position in the run, its
  /// cluster's offset, and its impression's offset.
  struct PlannedGlyph {
    var font: CTFont
    var style: GlyphRasters.Style
    /// A color glyph, placed from the color atlas.
    var color = false
    var glyph: CGGlyph
    var position: CGPoint
    var clusterOffset: Float
    var offset: CGFloat
    var skew: CGFloat
  }

  /// A glyph run of a laid out line with its synthesis resolved: its font, glyphs, positions
  /// from the line's origin, foreground color, oblique skew, and bold impression offsets.
  struct Run {
    var font: CTFont
    var glyphs: [CGGlyph]
    var positions: [CGPoint]
    var color: CGColor?
    var skew: CGFloat
    var impressions: [CGFloat]
    var colorGlyphs: Bool
  }

  /// Glyph rasters shared by every line, so a line drawn again at another phase reuses them;
  /// nil draws every glyph anew.
  let glyphRasters: GlyphRasters?

  /// Where glyph rasters of aligned lines are kept for the GPU; nil draws every line into its
  /// own texture.
  let atlas: GlyphAtlas?
  /// Where color glyph rasters of aligned lines are kept; nil with `atlas`.
  let colorAtlas: ColorGlyphAtlas?

  init(
    device: MTLDevice, byteLimit: Int = 64 << 20, cachesGlyphs: Bool = true,
    usesAtlas: Bool = true
  ) {
    self.device = device
    self.byteLimit = byteLimit
    glyphRasters = cachesGlyphs ? GlyphRasters() : nil
    atlas = cachesGlyphs && usesAtlas ? GlyphAtlas(device: device) : nil
    colorAtlas = cachesGlyphs && usesAtlas ? ColorGlyphAtlas(device: device) : nil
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
      let color = color(colorString), color.alpha > 0
    else { return nil }
    // A blurred text shadow is sent only under a translation (H139).
    let blur = item.shadow.0
    guard
      blur == 0 || (blur > 0 && item.m.0 == 1 && item.m.1 == 0 && item.m.2 == 0 && item.m.3 == 1)
    else { return nil }
    let glyphs = list.glyphs[Int(item.glyphStart)..<Int(item.glyphStart + item.glyphCount)]
    let exponent = Self.scaleExponent(
      m: (item.m.0, item.m.1, item.m.2, item.m.3), targetScale: targetScale)
    // A line under a scale, rotation or skew is rasterized under its transform, as WebKit draws
    // it, rather than sampled from a raster made without it (H71).
    let device: [UInt32]? =
      Self.isPixelAligned(item: item, scale: pow(2, Float(exponent)), targetScale: targetScale)
        || (item.m.0 == 1 && item.m.1 == 0 && item.m.2 == 0 && item.m.3 == 1)
      ? nil
      : [item.m.0, item.m.1, item.m.2, item.m.3, targetScale].map(\.bitPattern)
    let phase =
      device == nil
      ? Self.pixelPhase(item: item, scale: pow(2, Float(exponent)), targetScale: targetScale)
      : Self.devicePhase(item: item, targetScale: targetScale)
    let requested = Key(
      text: text, fontFamily: list.string(item.fontFamily) ?? "",
      fontSizeBits: item.fontSize.bitPattern, fontWeight: item.fontWeight,
      italic: item.italic != 0, letterSpacingBits: item.letterSpacing.bitPattern,
      wordSpacingBits: item.wordSpacing.bitPattern, color: colorString, scaleExponent: exponent,
      offsets: item.typeset != 0
        ? nil : glyphs.map { Int32(((($0.x - item.x) * 64).rounded()).clamped(to: -1e9...1e9)) },
      heightBits: item.h.bitPattern, phaseX: phase.x, phaseY: phase.y,
      // A line under opacity is composited whole, as WebKit composites its layer, so it is
      // drawn from a texture rather than glyph by glyph from the atlas (H54).
      aligned: blur == 0 && item.shadow.1 == 0 && item.unsmoothed == 0 && item.opacity >= 1
        && Self.isPixelAligned(
          item: item, scale: pow(2, Float(exponent)), targetScale: targetScale),
      device: device,
      blurBits: blur.bitPattern,
      tabular: item.tabular != 0,
      tabularWidthBits: item.tabular != 0 ? item.w.bitPattern : 0,
      strokeBits: item.shadow.1.bitPattern,
      unsmoothed: item.unsmoothed != 0,
      smallCaps: item.smallCaps != 0,
      uprightWidthBits: item.upright != 0 ? item.w.bitPattern : 0,
      emphasis: item.emphasis != 0
    )
    // A line too wide for a texture at its raster scale is drawn at the scale it fits (H44).
    var key = lowered[requested] ?? requested
    var line: Line
    // A line whose atlas was replaced is drawn again into the current one.
    if key.aligned, let texture = atlas?.texture,
      let placed = layouts[key.phaseless]?.placed, placed.phaseX == key.phaseX,
      placed.phaseY == key.phaseY, placed.line.atlas === texture,
      placed.line.colorGlyphs.isEmpty || placed.line.colorAtlas === colorAtlas?.texture
    {
      line = placed.line
    } else if let cached = lines[key]?.line,
      cached.atlas === atlas?.texture || cached.glyphs.isEmpty
    {
      touch(key)
      line = cached
    } else {
      var tooWide = false
      var rasterized = rasterize(
        key: key, item: item, glyphs: Array(glyphs), color: color, tooWide: &tooWide)
      // Halving the raster scale until the line fits draws it a little softer, sampled up,
      // rather than not at all.
      while rasterized == nil, tooWide, key.scaleExponent > Self.minimumScaleExponent {
        key.scaleExponent -= 1
        key.aligned = false
        key.phaseX = 0
        key.phaseY = 0
        key.device = nil
        tooWide = false
        if lowered.count >= Self.loweredLimit { lowered.removeAll() }
        lowered[requested] = key
        if let cached = lines[key]?.line {
          touch(key)
          rasterized = cached
          break
        }
        rasterized = rasterize(
          key: key, item: item, glyphs: Array(glyphs), color: color, tooWide: &tooWide)
        if let rasterized { insert(rasterized, for: key) }
      }
      guard let rasterized else { return nil }
      // A line placed in the atlas is kept by its layout instead.
      if rasterized.atlas == nil, lines[key] == nil { insert(rasterized, for: key) }
      line = rasterized
    }
    if line.untransformed { return line }
    line.rect.x += item.x
    line.rect.y += item.y
    line.colorRect.x += item.x
    line.colorRect.y += item.y
    line.coverageRect.x += item.x
    line.coverageRect.y += item.y
    for index in line.glyphs.indices {
      line.glyphs[index].rect.x += item.x
      line.glyphs[index].rect.y += item.y
    }
    for index in line.colorGlyphs.indices {
      line.colorGlyphs[index].rect.x += item.x
      line.colorGlyphs[index].rect.y += item.y
    }
    return line
  }

  /// `css` parsed as a color, nil for unsupported syntax.
  private func color(_ css: String) -> WebWidgetColor? {
    if let color = colors[css] { return color }
    if colors.count >= Self.colorLimit { colors.removeAll() }
    let color = WebWidgetColor(css: css)
    colors[css] = color
    return color
  }

  /// The clusters of the line `key` names, laid out once for every phase of it.
  private func layout(
    key: Key, item: LDTXWebWidgetItem, glyphs: [LDTXWebWidgetGlyph], color: WebWidgetColor
  ) -> Layout {
    let layoutKey = key.phaseless
    if let layout = layouts[layoutKey] { return layout }
    let resolved = font(
      FontKey(
        family: key.fontFamily, sizeBits: key.fontSizeBits, weight: key.fontWeight,
        italic: key.italic), size: CGFloat(item.fontSize))
    // Tabular figures and small capitals through the font's own features, as WebKit applies
    // `font-variant-numeric: tabular-nums` (H149) and `font-variant-caps: small-caps` (H189).
    let features = (key.tabular ? ["tnum"] : []) + (key.smallCaps ? ["smcp"] : [])
    let font =
      features.isEmpty
      ? resolved.font
      : CTFontCreateCopyWithAttributes(
        resolved.font, 0, nil,
        CTFontDescriptorCreateWithAttributes(
          [
            kCTFontFeatureSettingsAttribute: features.map {
              [kCTFontOpenTypeFeatureTag: $0, kCTFontOpenTypeFeatureValue: 1] as [CFString: Any]
            }
          ] as CFDictionary))
    // The font stays at the CSS size and the layers are scaled, as WebKit draws on a device
    // scaled context: a variable font such as the system font picks its optical size and
    // tracking by point size, so a font made at the raster size would draw other glyphs.
    // Coverage is drawn in the opaque text color, as WebKit's font smoothing thickens light
    // glyphs more than dark ones; the color's alpha is applied when compositing.
    let opaque = CGColor(
      srgbRed: CGFloat(color.red / color.alpha), green: CGFloat(color.green / color.alpha),
      blue: CGFloat(color.blue / color.alpha), alpha: 1)
    var attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): opaque,
    ]
    let letterSpacing = CGFloat(Float(bitPattern: key.letterSpacingBits))
    if letterSpacing != 0 {
      // WebKit forms no optional ligatures in spaced text; 0 keeps only essential ones.
      attributes[NSAttributedString.Key(kCTLigatureAttributeName as String)] = 0
    }
    let synthesis = Synthesis(
      weight: key.fontWeight, italic: key.italic, systemCascade: resolved.systemCascade)
    // An emphasis mark's source ends with the cluster it marks, which is not drawn (H195).
    let markLength = glyphs.reduce(0) { $0 + Int($1.length) }
    let marked = key.emphasis ? Array(key.text.utf16.dropFirst(markLength)) : []
    let units = Array(key.text.utf16.prefix(key.emphasis ? markLength : Int.max))
    let text = key.emphasis ? String(decoding: units, as: UTF16.self) : key.text
    var (offsets, ligated, whole) = Self.clusterLayout(
      text: text, attributes: attributes, letterSpacing: letterSpacing,
      wordSpacing: CGFloat(Float(bitPattern: key.wordSpacingBits)),
      lengths: glyphs.map { Int($0.length) },
      captured: key.offsets.map { $0.map { Float($0) / 64 } }, synthesis: synthesis)
    if key.tabular, key.offsets == nil {
      // A tabular line ends where the capture measured it to end (H149), less its advance
      // snapped to raster pixels: WebKit places a marker by its box's width, which it snaps to
      // device pixels, and draws the text from the box's start (H165).
      let advance = Float(CTLineGetTypographicBounds(whole, nil, nil, nil))
      let scale = Float(pow(2, Double(key.scaleExponent)))
      let shift = Float(bitPattern: key.tabularWidthBits) - (advance * scale).rounded() / scale
      offsets = offsets.map { $0 + shift }
    }
    // An upright cluster of vertical text, as WebKit draws one (FontCascadeCoreText's
    // fillVectorWithVerticalGlyphPositions, H187): its pen sits on the line's ideographic
    // baseline, the center of its width, at the item's top, and its glyph is moved from there by
    // its vertical translation, which runs from the vertical origin to the horizontal one in the
    // font's y-up units. The descent is the one that puts the baseline there.
    var descent = Self.descent(of: font)
    if key.uprightWidthBits != 0 {
      var characters = Array(key.text.utf16.prefix(2))
      var glyphs = [CGGlyph](repeating: 0, count: characters.count)
      if CTFontGetGlyphsForCharacters(font, &characters, &glyphs, characters.count) {
        var translation = CGSize.zero
        CTFontGetVerticalTranslationsForGlyphs(font, &glyphs, &translation, 1)
        let shift = Float(bitPattern: key.uprightWidthBits) / 2 + Float(translation.width)
        offsets = offsets.map { $0 + shift }
        descent = CGFloat(Float(bitPattern: key.heightBits)) + translation.height
      }
    }
    // An emphasis mark, as WebKit centers one (FontCascade::drawEmphasisMarks): the middle of
    // its glyph's bounds over the middle of its cluster's glyph's in the text's font, twice the
    // mark's size, from the cluster's start.
    if key.emphasis, !marked.isEmpty {
      let base = self.font(
        FontKey(
          family: key.fontFamily, sizeBits: key.fontSizeBits, weight: key.fontWeight,
          italic: key.italic), size: CGFloat(item.fontSize) * 2
      ).font
      let shift = Self.glyphMiddle(of: marked, in: base) - Self.glyphMiddle(of: units, in: font)
      offsets = offsets.map { $0 + Float(shift) }
    }
    // Each cluster is drawn on its own, except that a cluster CoreText ligated into the one
    // before it is drawn with that one, so the pair forms the ligature as WebKit draws it.
    var pieces: [(offset: Float, range: Range<Int>)] = []
    var offset = 0
    for (index, glyph) in glyphs.enumerated() {
      let length = Int(glyph.length)
      defer { offset += length }
      guard length > 0, offset + length <= units.count else { continue }
      if ligated[index], let last = pieces.last, last.range.upperBound == offset {
        pieces[pieces.count - 1].range = last.range.lowerBound..<offset + length
        continue
      }
      guard !Self.isWhitespace(units[offset..<offset + length]) else { continue }
      pieces.append((offsets[index], offset..<offset + length))
    }
    let layout: Layout
    if key.offsets == nil, letterSpacing == 0 {
      // A typeset line takes its clusters' glyphs from the line's own layout, which places
      // them as a layout of each cluster alone would (H33).
      let ranges = pieces.map(\.range)
      layout = Layout(
        font: resolved, fill: opaque, descent: descent,
        whole: (whole, ranges, pieces.map(\.offset), synthesis)
      ) {
        let runs = Self.clusterRuns(of: whole, ranges: ranges, synthesis: synthesis)
        return zip(pieces, runs).map { Cluster(offset: $0.offset, runs: $1) }
      }
    } else {
      let clusters = pieces.map { piece in
        Cluster(
          offset: piece.offset,
          runs: Self.runs(
            of: CTLineCreateWithAttributedString(
              NSAttributedString(
                string: String(decoding: units[piece.range], as: UTF16.self),
                attributes: attributes)),
            synthesis: synthesis))
      }
      layout = Layout(font: resolved, fill: opaque, descent: descent) { clusters }
    }
    if layouts.count >= Self.layoutLimit { layouts.removeAll() }
    layouts[layoutKey] = layout
    return layout
  }

  /// The glyph impressions of `layout` in the order `Layers.coverage()` composites them, drawn
  /// under `transform` in `fill`; empty when the line has a color glyph, which the atlas does
  /// not hold, or when glyph rasters are not cached.
  private func plan(
    _ layout: Layout, transform: CGAffineTransform, fill: CGColor
  ) -> [PlannedGlyph] {
    if let plan = layout.plan { return plan }
    if let whole = layout.whole {
      let plan =
        glyphRasters.map {
          Self.plan(whole: whole, rasters: $0, transform: transform, fill: fill)
        } ?? []
      layout.plan = plan
      return plan
    }
    struct Draw {
      var cluster: Int
      var run: Run
      var impression: Int
    }
    var draws: [Draw] = []
    var hasColor = false
    for (index, cluster) in layout.clusters.enumerated() {
      for run in cluster.runs {
        // Color glyphs go to the color atlas only as drawn once, unskewed (H39).
        hasColor = hasColor || run.colorGlyphs && (run.skew != 0 || run.impressions.count != 1)
        for impression in run.impressions.indices {
          draws.append(Draw(cluster: index, run: run, impression: impression))
        }
      }
    }
    var plan: [PlannedGlyph] = []
    if let glyphRasters, !hasColor {
      for draw in Layers.paintOrder(draws, font: \.run.font, impression: \.impression) {
        let run = draw.run
        let style = glyphRasters.style(
          font: run.font, transform: transform,
          textMatrix: CGAffineTransform(a: 1, b: 0, c: run.skew, d: 1, tx: 0, ty: 0), fill: fill)
        for (glyph, position) in zip(run.glyphs, run.positions) {
          plan.append(
            PlannedGlyph(
              font: run.font, style: style, color: run.colorGlyphs, glyph: glyph,
              position: position, clusterOffset: layout.clusters[draw.cluster].offset,
              offset: run.impressions[draw.impression], skew: run.skew))
        }
      }
    }
    layout.plan = plan
    return plan
  }

  /// The plan of a typeset line straight from its whole layout, in the order `plan(_:)` would
  /// give for its clusters' runs: runs of one font together, each impression over all of their
  /// glyphs before the next. Empty when the line has a color glyph.
  private static func plan(
    whole: (line: CTLine, ranges: [Range<Int>], offsets: [Float], synthesis: Synthesis),
    rasters: GlyphRasters, transform: CGAffineTransform, fill: CGColor
  ) -> [PlannedGlyph] {
    var cluster = [Int](repeating: -1, count: whole.ranges.last?.upperBound ?? 0)
    for (index, range) in whole.ranges.enumerated() {
      for unit in range { cluster[unit] = index }
    }
    var origins = [CGFloat?](repeating: nil, count: whole.ranges.count)
    // Consecutive runs of one font, each glyph with its cluster and position in it.
    var groups: [(font: CTFont, glyphs: [(CGGlyph, CGPoint, Int)])] = []
    for run in CTLineGetGlyphRuns(whole.line) as? [CTRun] ?? [] {
      let attributes = CTRunGetAttributes(run) as NSDictionary
      guard let value = attributes[kCTFontAttributeName as String] else { continue }
      let font = value as! CTFont
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var positions = [CGPoint](repeating: .zero, count: count)
      var indices = [CFIndex](repeating: 0, count: count)
      CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
      CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
      CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
      var entries: [(CGGlyph, CGPoint, Int)] = []
      entries.reserveCapacity(count)
      for index in 0..<count {
        let unit = indices[index]
        guard unit >= 0, unit < cluster.count, cluster[unit] >= 0 else { continue }
        let owner = cluster[unit]
        let origin = origins[owner] ?? positions[index].x
        origins[owner] = origin
        entries.append(
          (glyphs[index], CGPoint(x: positions[index].x - origin, y: positions[index].y), owner))
      }
      guard !entries.isEmpty else { continue }
      if let last = groups.last, CFEqual(last.font, font) {
        groups[groups.count - 1].glyphs += entries
      } else {
        groups.append((font, entries))
      }
    }
    var plan: [PlannedGlyph] = []
    for group in groups {
      let skew = whole.synthesis.oblique(group.font) ? syntheticObliqueSkew : 0
      let impressions =
        whole.synthesis.bold(group.font)
        ? syntheticBoldImpressions.map { $0 * CTFontGetSize(group.font) / 36 } : [0]
      let color = CTFontGetSymbolicTraits(group.font).contains(.traitColorGlyphs)
      // Color glyphs go to the color atlas only as drawn once, unskewed (H39).
      if color, skew != 0 || impressions.count != 1 { return [] }
      let style = rasters.style(
        font: group.font, transform: transform,
        textMatrix: CGAffineTransform(a: 1, b: 0, c: skew, d: 1, tx: 0, ty: 0), fill: fill)
      for impression in impressions {
        for (glyph, position, owner) in group.glyphs {
          plan.append(
            PlannedGlyph(
              font: group.font, style: style, color: color, glyph: glyph, position: position,
              clusterOffset: whole.offsets[owner], offset: impression, skew: skew))
        }
      }
    }
    return plan
  }

  /// Places `plan` in the atlas for a line whose clusters start `shift` CSS pixels into its
  /// texture, with its baseline at `baseline`, in a texture `height` raster pixels tall at
  /// `scale` raster pixels per CSS pixel, whose rectangle is `origin`. Each glyph is drawn as
  /// `Layers` would draw it at that phase. Nil when a glyph's raster has no room in the atlas.
  private func place(
    _ plan: [PlannedGlyph], in atlas: GlyphAtlas, colorAtlas: ColorGlyphAtlas,
    rasters: GlyphRasters, transform: CGAffineTransform, fill: CGColor, shift: Float,
    baseline: CGFloat, height: Int, scale: Float, origin: SIMD4<Float>
  ) -> (glyphs: [GlyphQuad], colorGlyphs: [GlyphQuad])? {
    var quads: [GlyphQuad] = []
    var colorQuads: [GlyphQuad] = []
    quads.reserveCapacity(plan.count)
    for planned in plan {
      // The same arithmetic as `draw(_:in:at:)` and `Layers.coverage()`, so each glyph lands in
      // the same bin and shift.
      let x = CGFloat(planned.clusterOffset + shift)
      let position = CGPoint(x: planned.position.x + x + planned.offset, y: planned.position.y)
      let matrix = CGAffineTransform(a: 1, b: 0, c: planned.skew, d: 1, tx: 0, ty: baseline)
      let device = position.applying(matrix).applying(transform)
      if planned.color {
        // Drawn where Core Graphics would snap it (H38), or the line is drawn as a whole.
        guard
          let slot = colorAtlas.slot(
            style: planned.style.id, glyph: planned.glyph,
            make: {
              ColorGlyphAtlas.rasterize(
                planned.font, glyph: planned.glyph, transform: transform, fill: fill)
            })
        else { return nil }
        // A baseline on a whole device pixel; elsewhere the glyph would be resampled.
        let row = device.y.rounded()
        guard abs(device.y - row) < 1e-3 else { return nil }
        let x0 = slot.x + ColorGlyphAtlas.shift(device.x, jump: slot.jumpX)
        let y0 = slot.y + Int(row)
        let top = height - (y0 + Int(slot.texels.w))
        colorQuads.append(
          GlyphQuad(
            rect: SIMD4(
              origin.x + Float(x0) / scale, origin.y + Float(top) / scale, slot.texels.z / scale,
              slot.texels.w / scale),
            texels: slot.texels))
        continue
      }
      let key = GlyphRasters.Key(style: planned.style, glyph: planned.glyph, origin: device)
      let slot: GlyphAtlas.Slot
      if let cached = atlas.cachedSlot(for: key) {
        slot = cached
      } else {
        guard
          let raster = rasters.raster(
            for: key,
            make: {
              Layers.rasterize(
                planned.font, glyph: planned.glyph, at: position, textMatrix: matrix,
                transform: transform, fill: fill, shiftX: key.shiftX, shiftY: key.shiftY)
            })
        else { continue }
        guard let fresh = atlas.slot(for: key, raster: raster) else { return nil }
        slot = fresh
      }
      let x0 = slot.x + key.shiftX
      let top = height - (slot.y + key.shiftY + Int(slot.texels.w))
      quads.append(
        GlyphQuad(
          rect: SIMD4(
            origin.x + Float(x0) / scale, origin.y + Float(top) / scale, slot.texels.z / scale,
            slot.texels.w / scale),
          texels: slot.texels))
    }
    return (quads, colorQuads)
  }

  /// Each cluster's offset from the line's left edge in CSS pixels. WebKit reports a cluster's
  /// position from a range's client rect, which floors the offset within its text box to a whole
  /// CSS pixel, while it draws glyphs at fractional advances. So when CoreText's layout of the
  /// whole line, with synthetic bold's extra advance of size / 36 per glyph, puts a cluster in
  /// the whole pixel WebKit reported, the cluster is drawn at CoreText's offset; otherwise, as
  /// when shaping or spacing differs, at WebKit's. Without `captured`, for a typeset line,
  /// every cluster is drawn at CoreText's offset. WebKit gives a space the font's own space
  /// width (`ComplexTextController::adjustGlyphsAndAdvances`), dropping the kerning CoreText
  /// applies between a space and the next glyph, so the line here is laid out the same way.
  /// WebKit adds `wordSpacing` to every space and no-break space (H32).
  /// WebKit adds `letterSpacing` after every cluster, spaces included; CoreText's kern places
  /// clusters in the same pixels when it is kept on spaces (docs/web-widget-display-list.md,
  /// H29).
  static func clusterOffsets(
    text: String, attributes: [NSAttributedString.Key: Any], letterSpacing: CGFloat = 0,
    wordSpacing: CGFloat = 0, lengths: [Int], captured: [Float]?, synthesis: Synthesis
  ) -> [Float] {
    clusterLayout(
      text: text, attributes: attributes, letterSpacing: letterSpacing, wordSpacing: wordSpacing,
      lengths: lengths, captured: captured, synthesis: synthesis
    ).offsets
  }

  /// `clusterOffsets`, and for a typeset line whether each cluster has no glyph of its own in
  /// CoreText's layout because a ligature joins it to the cluster before
  /// (docs/web-widget-display-list.md, H30).
  static func clusterLayout(
    text: String, attributes: [NSAttributedString.Key: Any], letterSpacing: CGFloat = 0,
    wordSpacing: CGFloat = 0, lengths: [Int], captured: [Float]?, synthesis: Synthesis
  ) -> (offsets: [Float], ligated: [Bool], line: CTLine) {
    var attributes = attributes
    if letterSpacing != 0 {
      attributes[NSAttributedString.Key(kCTKernAttributeName as String)] = letterSpacing
    }
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: text, attributes: attributes))
    let units = Array(text.utf16)
    // The leftmost glyph origin of each UTF-16 index, infinity for none.
    var origins = [CGFloat](repeating: .infinity, count: units.count)
    var extra: CGFloat = 0
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String]
      let bold = font.map { synthesis.bold($0 as! CTFont) } ?? false
      let advance = bold ? CTFontGetSize(font as! CTFont) / 36 : 0
      var positions = [CGPoint](repeating: .zero, count: count)
      var indices = [CFIndex](repeating: 0, count: count)
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var advances = [CGSize](repeating: .zero, count: count)
      CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
      CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
      CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
      CTRunGetAdvances(run, CFRange(location: 0, length: 0), &advances)
      for index in 0..<count {
        let at = indices[index]
        let unit = at >= 0 && at < units.count ? units[at] : 0
        if at >= 0, at < units.count { origins[at] = min(origins[at], positions[index].x + extra) }
        extra += advance
        // WebKit's `FontCascade::treatAsSpace`: space, tab, line feed and no-break space.
        if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0xA0, let font {
          var nominal = CGSize.zero
          CTFontGetAdvancesForGlyphs(font as! CTFont, .horizontal, &glyphs[index], &nominal, 1)
          extra += nominal.width + letterSpacing - advances[index].width
          // WebKit's word separators among them: space and no-break space.
          if unit == 0x20 || unit == 0xA0 { extra += wordSpacing }
        }
      }
    }
    var offsets: [Float] = []
    var ligated: [Bool] = []
    var start = 0
    for (index, length) in lengths.enumerated() {
      defer { start += max(length, 0) }
      var leftmost = CGFloat.infinity
      for unit in start..<min(start + max(length, 0), units.count) {
        leftmost = min(leftmost, origins[unit])
      }
      let laidOut: CGFloat? = leftmost.isFinite ? leftmost : nil
      ligated.append(captured == nil && laidOut == nil && index > 0)
      guard let captured else {
        offsets.append(laidOut.map { Float($0) } ?? offsets.last ?? 0)
        continue
      }
      let reported = index < captured.count ? captured[index] : 0
      if let laidOut, case let x = Float(laidOut), x >= reported - 1 / 128,
        x < reported + 1 + 1 / 128
      {
        offsets.append(x)
      } else {
        offsets.append(reported)
      }
    }
    return (offsets, ligated, line)
  }

  /// Steps per target pixel of a line's phase. 1/64 pixel put glyphs that WebKit lands just past
  /// a pixel edge a pixel short of it (H115).
  static let phaseSteps: Float = 1_024

  /// Where the item's origin falls within a target pixel, in `phaseSteps` steps, when its transform
  /// maps raster pixels one to one onto target pixels; (0, 0) otherwise. A line drawn with this
  /// phase and placed on whole target pixels lands its glyphs where WebKit draws them, so Core
  /// Graphics quantizes each glyph and synthetic bold impression to the same device pixels.
  /// Whether `item`'s raster pixels map one to one onto target pixels.
  static func isPixelAligned(item: LDTXWebWidgetItem, scale: Float, targetScale: Float) -> Bool {
    item.m.1 == 0 && item.m.2 == 0 && item.m.0 * targetScale == scale
      && item.m.3 * targetScale == scale
  }

  /// The item's transform scaled to target pixels: the target pixel of a point in the item's
  /// untransformed CSS pixels.
  static func deviceOrigin(item: LDTXWebWidgetItem, targetScale: Float) -> SIMD2<Float> {
    SIMD2(
      item.m.0 * item.x + item.m.2 * item.y + item.m.4,
      item.m.1 * item.x + item.m.3 * item.y + item.m.5) * targetScale
  }

  /// Where the item's origin falls within a target pixel under its transform, in `phaseSteps`
  /// steps.
  static func devicePhase(item: LDTXWebWidgetItem, targetScale: Float) -> (x: Int, y: Int) {
    let origin = deviceOrigin(item: item, targetScale: targetScale)
    func phase(_ value: Float) -> Int {
      guard value.isFinite else { return 0 }
      return Int(((value - value.rounded(.down)) * phaseSteps).rounded(.down))
    }
    return (phase(origin.x), phase(origin.y))
  }

  static func pixelPhase(item: LDTXWebWidgetItem, scale: Float, targetScale: Float) -> (
    x: Int, y: Int
  ) {
    guard item.m.1 == 0, item.m.2 == 0, item.m.0 * targetScale == scale,
      item.m.3 * targetScale == scale
    else { return (0, 0) }
    func phase(_ value: Float) -> Int {
      guard value.isFinite else { return 0 }
      return Int(((value - value.rounded(.down)) * phaseSteps).rounded(.down))
    }
    return (
      phase(item.x * scale + item.m.4 * targetScale),
      phase(item.y * scale + item.m.5 * targetScale)
    )
  }

  private func touch(_ key: Key) {
    useCount += 1
    lines[key]?.lastUse = useCount
    uses.append((key, useCount))
    // Drop evicted and superseded entries once they outnumber live ones, so `uses` stays
    // proportional to the cache.
    if usesStart > uses.count / 2 || uses.count - usesStart > 2 * lines.count + 64 {
      uses = uses[usesStart...].filter { lines[$0.key]?.lastUse == $0.stamp }
      usesStart = 0
    }
  }

  private func insert(_ line: Line, for key: Key) {
    lines[key] = (line, 0)
    byteCount += line.byteCount
    touch(key)
    while byteCount > byteLimit, lines.count > 1, usesStart < uses.count {
      let (evicted, stamp) = uses[usesStart]
      usesStart += 1
      guard let removed = lines[evicted], removed.lastUse == stamp else { continue }
      lines.removeValue(forKey: evicted)
      byteCount -= removed.line.byteCount
    }
  }

  private func rasterize(
    key: Key, item: LDTXWebWidgetItem, glyphs: [LDTXWebWidgetGlyph], color: WebWidgetColor,
    tooWide: inout Bool
  ) -> Line? {
    if let device = key.device {
      return rasterizeTransformed(
        key: key, device: device.map(Float.init(bitPattern:)), item: item, glyphs: glyphs,
        color: color, tooWide: &tooWide)
    }
    let scale = Float(pow(2.0, Double(key.scaleExponent)))
    // A text shadow's blur in raster pixels, and how far beyond the glyphs it reaches.
    let blur = Float(bitPattern: key.blurBits) * scale
    let reach = (blur * Self.shadowReach).rounded(.up)
    // Room for overhangs: italics, descenders and glyphs taller than the line box, in whole
    // raster pixels. The item's origin sits `phase` into the first pixel after the padding.
    let stroke = Float(bitPattern: key.strokeBits)
    let padding = (item.fontSize * 0.5 * scale).rounded(.up) + reach + (stroke * scale).rounded(.up)
    let phaseX = Float(key.phaseX) / Self.phaseSteps
    let phaseY = Float(key.phaseY) / Self.phaseSteps
    var width = Int((item.w * scale + 2 * padding).rounded(.up)) + 1
    let height = Int((item.h * scale + 2 * padding).rounded(.up)) + 1
    var rect = SIMD4<Float>(
      -(padding + phaseX) / scale, -(padding + phaseY) / scale, Float(width) / scale,
      Float(height) / scale)
    guard width > 0, height > 0 else { return nil }

    let layout = layout(key: key, item: item, glyphs: glyphs, color: color)
    let opaque = layout.fill
    let transform = CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))
    // The rect is the content area, so the baseline sits WebKit's descent above its bottom.
    // WebKit's ascent can differ from CoreText's (Times, Helvetica and Courier get 15% more), so
    // the descent is used. WebKit's baseline lands on the nearest whole device pixel, while Core
    // Graphics would floor it in this bottom-up context, so it is rounded here.
    let baselineFromTop =
      (padding + phaseY + (item.h - Float(layout.descent)) * scale).rounded()
    let baseline = CGFloat((Float(height) - baselineFromTop) / scale)

    var shift = (padding + phaseX) / scale
    // If the atlas is replaced while the line is placed, its first glyphs are in the old
    // texture, so the line is placed again into the new one.
    var placed: (glyphs: [GlyphQuad], colorGlyphs: [GlyphQuad])?
    if key.aligned, let atlas, let colorAtlas, let glyphRasters {
      let plan = plan(layout, transform: transform, fill: opaque)
      for _ in 0..<2 where !plan.isEmpty {
        let texture = atlas.texture
        let colorTexture = colorAtlas.texture
        placed = place(
          plan, in: atlas, colorAtlas: colorAtlas, rasters: glyphRasters, transform: transform,
          fill: opaque, shift: shift, baseline: baseline, height: height, scale: scale,
          origin: rect)
        if (texture == nil || atlas.texture === texture)
          && (colorTexture == nil || colorAtlas.texture === colorTexture)
        {
          break
        }
        placed = nil
      }
    }
    if let atlas, let placed {
      var line = Line(rect: rect, byteCount: 0)
      line.glyphs = placed.glyphs
      line.atlas = atlas.texture
      line.colorGlyphs = placed.colorGlyphs
      line.colorAtlas = colorAtlas?.texture
      line.byteCount =
        (placed.glyphs.count + placed.colorGlyphs.count) * MemoryLayout<GlyphQuad>.stride
      guard !placed.glyphs.isEmpty || !placed.colorGlyphs.isEmpty else { return nil }
      layout.placed = (key.phaseX, key.phaseY, line)
      return line
    }
    // A texture covers the box's columns that the glyphs' ink can reach, so a wide box with
    // short text, or one wider than a texture can be, is drawn (H43). The columns move by whole
    // pixels, which moves every glyph by whole pixels and draws it the same.
    guard let ink = Self.inkExtent(of: layout.clusters) else { return nil }
    let left = max(
      Int(((ink.lowerBound + CGFloat(shift)) * CGFloat(scale)).rounded(.down)) - 4 - Int(reach), 0)
    let right = min(
      Int(((ink.upperBound + CGFloat(shift)) * CGFloat(scale)).rounded(.up)) + 4 + Int(reach),
      width - 1)
    guard left <= right else { return nil }
    width = right - left + 1
    shift -= Float(left) / scale
    rect.x += Float(left) / scale
    rect.z = Float(width) / scale
    guard width <= Self.maximumDimension, height <= Self.maximumDimension,
      width * height <= Self.maximumArea
    else {
      tooWide = true
      return nil
    }
    if blur > 0 {
      return shadowLine(
        layout: layout, blur: blur, shift: shift, baseline: baseline, width: width, height: height,
        rect: rect, scale: scale)
    }
    // A stroked line's glyphs are rasterized on their own, stroked (H153).
    let layers = Layers(
      width: width, height: height, transform: transform, fill: opaque,
      rasters: stroke > 0 || key.unsmoothed ? nil : glyphRasters)
    layers.strokeWidth = CGFloat(stroke)
    layers.smooths = !key.unsmoothed
    layers.quantizes = stroke == 0 && !key.unsmoothed
    for cluster in layout.clusters {
      let x = cluster.offset + shift
      Self.draw(cluster.runs, in: layers, at: CGPoint(x: CGFloat(x), y: baseline))
    }
    return texturedLine(layers: layers, width: width, height: height, rect: rect, scale: scale)
  }

  /// How far a Core Graphics shadow reaches beyond its shape, in multiples of its blur.
  static let shadowReach: Float = 2

  /// A text shadow blurred by `blur` raster pixels, drawn as WebKit draws one: Core Graphics'
  /// shadow of the line's glyphs in the opaque shadow color, without the glyphs themselves,
  /// which are drawn out of the texture with the shadow moved back onto it (H139).
  private func shadowLine(
    layout: Layout, blur: Float, shift: Float, baseline: CGFloat, width: Int, height: Int,
    rect: SIMD4<Float>, scale: Float
  ) -> Line? {
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
    else { return nil }
    context.setShouldAntialias(true)
    context.setShouldSubpixelPositionFonts(true)
    context.setAllowsFontSubpixelPositioning(true)
    let away = CGFloat(width + height) + 4 * CGFloat(blur)
    context.setShadow(
      offset: CGSize(width: -away, height: 0), blur: CGFloat(blur * Self.shadowBlurScale),
      color: layout.fill)
    context.setFillColor(layout.fill)
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    // WebKit draws a run of glyphs in one font with one call, and Core Graphics blurs the
    // shadow of each call's glyphs together, so the clusters' glyphs are drawn in such runs.
    let moved = away / CGFloat(scale)
    var runs: [Run] = []
    for cluster in layout.clusters {
      let x = CGFloat(cluster.offset + shift) + moved
      for run in cluster.runs {
        var run = run
        run.positions = run.positions.map { CGPoint(x: $0.x + x, y: $0.y) }
        if let last = runs.last, CFEqual(last.font, run.font), last.skew == run.skew,
          last.impressions == run.impressions
        {
          runs[runs.count - 1].glyphs += run.glyphs
          runs[runs.count - 1].positions += run.positions
        } else {
          runs.append(run)
        }
      }
    }
    Self.draw(runs, in: context, at: CGPoint(x: 0, y: baseline))
    guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let slice = Array(UnsafeBufferPointer(start: data, count: width * height))
    return texturedLine(
      slices: [slice], colorLayer: nil, width: width, height: height, rect: rect, scale: scale)
  }

  /// The factor from a CSS blur to Core Graphics' shadow blur.
  static let shadowBlurScale: Float = 1

  /// The line drawn in `layers`, `width` × `height` raster pixels covering `rect` at `scale`
  /// raster pixels per unit of `rect`, as textures cropped to its ink.
  private func texturedLine(
    layers: Layers, width: Int, height: Int, rect: SIMD4<Float>, scale: Float
  ) -> Line? {
    texturedLine(
      slices: layers.coverage(), colorLayer: layers.color, width: width, height: height,
      rect: rect, scale: scale)
  }

  /// The line of coverage `slices` and color glyphs in `colorLayer`, `width` × `height` raster
  /// pixels covering `rect` at `scale` raster pixels per unit of `rect`, as textures cropped to
  /// its ink.
  private func texturedLine(
    slices: [[UInt8]], colorLayer: CGContext?, width: Int, height: Int, rect: SIMD4<Float>,
    scale: Float
  ) -> Line? {

    var line = Line(rect: rect, byteCount: 0)
    // Each layer is cropped to its nonzero pixels and a zero pixel around them, which the
    // shaders' clamp-to-zero sampling needs to blend between pixels as over the whole layer
    // (H41, H42). Text usually covers a small part of its item.
    func crop(_ bounds: (x0: Int, y0: Int, x1: Int, y1: Int)) -> (
      x: Int, y: Int, width: Int, height: Int, rect: SIMD4<Float>
    ) {
      let x0 = max(bounds.x0 - 1, 0)
      let y0 = max(bounds.y0 - 1, 0)
      let x1 = min(bounds.x1 + 1, width - 1)
      let y1 = min(bounds.y1 + 1, height - 1)
      return (
        x0, y0, x1 - x0 + 1, y1 - y0 + 1,
        SIMD4(
          rect.x + Float(x0) / scale, rect.y + Float(y0) / scale, Float(x1 - x0 + 1) / scale,
          Float(y1 - y0 + 1) / scale)
      )
    }
    let inked = slices.reduce(nil as (x0: Int, y0: Int, x1: Int, y1: Int)?) { union, slice in
      guard
        let bounds = slice.withUnsafeBufferPointer({
          Self.nonzeroBounds(of: $0.baseAddress!, width: width, height: height, stride: 1)
        })
      else { return union }
      guard let union else { return bounds }
      return (
        min(union.x0, bounds.x0), min(union.y0, bounds.y0), max(union.x1, bounds.x1),
        max(union.y1, bounds.y1)
      )
    }
    if let inked {
      let area = crop(inked)
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: area.width, height: area.height, mipmapped: false)
      descriptor.textureType = .type2DArray
      descriptor.arrayLength = slices.count
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let coverage = device.makeTexture(descriptor: descriptor) else { return nil }
      for (index, slice) in slices.enumerated() {
        slice.withUnsafeBufferPointer {
          coverage.replace(
            region: MTLRegionMake2D(0, 0, area.width, area.height), mipmapLevel: 0, slice: index,
            withBytes: $0.baseAddress! + area.y * width + area.x, bytesPerRow: width,
            bytesPerImage: width * area.height)
        }
      }
      line.coverage = coverage
      line.coverageRect = area.rect
      line.byteCount += area.width * area.height * slices.count
    }
    if let data = colorLayer?.data?.assumingMemoryBound(to: UInt8.self),
      let bounds = Self.nonzeroBounds(of: data + 3, width: width, height: height, stride: 4)
    {
      let area = crop(bounds)
      let x0 = area.x
      let y0 = area.y
      let colorWidth = area.width
      let colorHeight = area.height
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: colorWidth, height: colorHeight, mipmapped: false)
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let color = device.makeTexture(descriptor: descriptor) else { return nil }
      color.replace(
        region: MTLRegionMake2D(0, 0, colorWidth, colorHeight), mipmapLevel: 0,
        withBytes: data + (y0 * width + x0) * 4, bytesPerRow: width * 4)
      line.color = color
      line.colorRect = area.rect
      line.byteCount += colorWidth * colorHeight * 4
    }
    return line.coverage == nil && line.color == nil ? nil : line
  }

  /// A line rasterized under its item's transform `device` (its linear part, then the target
  /// scale) into target pixels, as WebKit draws text under a scale, rotation or skew, with its
  /// rectangles in canvas pixels (H71).
  private func rasterizeTransformed(
    key: Key, device: [Float], item: LDTXWebWidgetItem, glyphs: [LDTXWebWidgetGlyph],
    color: WebWidgetColor, tooWide: inout Bool
  ) -> Line? {
    let targetScale = device[4]
    let linear = (
      a: device[0] * targetScale, b: device[1] * targetScale, c: device[2] * targetScale,
      d: device[3] * targetScale
    )
    func map(_ x: Float, _ y: Float) -> SIMD2<Float> {
      SIMD2(linear.a * x + linear.c * y, linear.b * x + linear.d * y)
    }
    // The columns the glyphs' ink can reach (H43) and the item's rows, with room for overhangs,
    // in its CSS pixels from its origin.
    let layout = layout(key: key, item: item, glyphs: glyphs, color: color)
    guard let ink = Self.inkExtent(of: layout.clusters) else { return nil }
    let padding = item.fontSize * 0.5
    let left = Float(ink.lowerBound) - 4 / targetScale
    let right = Float(ink.upperBound) + 4 / targetScale
    let corners = [
      map(left, -padding), map(right, -padding), map(left, item.h + padding),
      map(right, item.h + padding),
    ]
    let phase = SIMD2(Float(key.phaseX), Float(key.phaseY)) / Self.phaseSteps
    let low = corners.reduce(SIMD2(repeating: Float.infinity)) { pointwiseMin($0, $1) } + phase
    let high = corners.reduce(SIMD2(repeating: -Float.infinity)) { pointwiseMax($0, $1) } + phase
    guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite else { return nil }
    let floorLow = low.rounded(.down)
    let width = Int((high.x - floorLow.x).rounded(.up)) + 1
    let height = Int((high.y - floorLow.y).rounded(.up)) + 1
    guard width > 0, height > 0 else { return nil }
    guard width <= Self.maximumDimension, height <= Self.maximumDimension,
      width * height <= Self.maximumArea
    else {
      tooWide = true
      return nil
    }
    // The texture's top-left corner, on a whole target pixel.
    let origin = Self.deviceOrigin(item: item, targetScale: targetScale).rounded(.down) + floorLow
    let rect = SIMD4(
      origin.x / targetScale, origin.y / targetScale, Float(width) / targetScale,
      Float(height) / targetScale)
    // Glyphs are laid out with x to the right and y up from the baseline, which WebKit lands on
    // whole device pixels in layout, before the transform, by its position in the page rather
    // than in the item (H72).
    let baseline =
      ((item.y + item.h - Float(layout.descent)) * targetScale).rounded() / targetScale - item.y
    let offset = phase - floorLow
    let transform = CGAffineTransform(
      a: CGFloat(linear.a), b: CGFloat(-linear.b), c: CGFloat(-linear.c), d: CGFloat(linear.d),
      tx: CGFloat(offset.x + linear.c * baseline),
      ty: CGFloat(Float(height) - offset.y - linear.d * baseline))
    let layers = Layers(width: width, height: height, transform: transform, fill: layout.fill)
    layers.strokeWidth = CGFloat(Float(bitPattern: key.strokeBits))
    layers.smooths = !key.unsmoothed
    // Glyph origins stay quantized under a scale but not under a rotation or skew.
    layers.quantizes = linear.b == 0 && linear.c == 0
    for cluster in layout.clusters {
      Self.draw(cluster.runs, in: layers, at: CGPoint(x: CGFloat(cluster.offset), y: 0))
    }
    var line = texturedLine(
      layers: layers, width: width, height: height, rect: rect, scale: targetScale)
    line?.untransformed = true
    return line
  }

  /// The horizontal extent of the ink of `clusters` in CSS pixels from the line's left edge:
  /// every glyph's bounding box at its position, with its impressions and skew. Nil for no
  /// glyphs.
  static func inkExtent(of clusters: [Cluster]) -> ClosedRange<CGFloat>? {
    var low = CGFloat.infinity
    var high = -CGFloat.infinity
    for cluster in clusters {
      for run in cluster.runs where !run.glyphs.isEmpty {
        var bounds = [CGRect](repeating: .zero, count: run.glyphs.count)
        CTFontGetBoundingRectsForGlyphs(
          run.font, .horizontal, run.glyphs, &bounds, run.glyphs.count)
        let first = run.impressions.min() ?? 0
        let last = run.impressions.max() ?? 0
        for (position, box) in zip(run.positions, bounds) where !box.isNull {
          let x = CGFloat(cluster.offset) + position.x
          let skews = [run.skew * (box.minY + position.y), run.skew * (box.maxY + position.y)]
          low = min(low, x + first + box.minX + skews.min()!)
          high = max(high, x + last + box.maxX + skews.max()!)
        }
      }
    }
    return low <= high ? low...high : nil
  }

  /// The pixels of a bitmap of `width` × `height` pixels, `stride` bytes each and top row first,
  /// whose byte at `data` within the pixel is nonzero: the first and last column and row,
  /// inclusive. Nil when there are none.
  static func nonzeroBounds(of data: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int)
    -> (x0: Int, y0: Int, x1: Int, y1: Int)?
  {
    var x0 = width
    var y0 = height
    var x1 = -1
    var y1 = -1
    for row in 0..<height {
      let pixels = data + row * width * stride
      var first = -1
      for column in 0..<width where pixels[column * stride] != 0 {
        first = column
        break
      }
      guard first >= 0 else { continue }
      var last = width - 1
      while pixels[last * stride] == 0 { last -= 1 }
      x0 = min(x0, first)
      x1 = max(x1, last)
      y0 = min(y0, row)
      y1 = row
    }
    return x1 < 0 ? nil : (x0, y0, x1, y1)
  }

  /// The descent WebKit gives `font` (`Font::platformInit`): CoreText's, or the OS/2 typo
  /// descender for a font with a MATH table; Hiragino fonts whose descent is under 3 pixels
  /// with a line gap of at least 3 get a descent of 3, to leave room for underlines.
  /// The horizontal middle of the bounds of the first glyph of `units` from its origin, in the
  /// font that draws it: `font`, or the one CoreText falls back to.
  static func glyphMiddle(of units: [UInt16], in font: CTFont) -> CGFloat {
    let string = String(decoding: units, as: UTF16.self) as CFString
    let drawing = CTFontCreateForString(font, string, CFRange(location: 0, length: units.count))
    var characters = Array(units.prefix(units.count > 1 && UTF16.isLeadSurrogate(units[0]) ? 2 : 1))
    var glyphs = [CGGlyph](repeating: 0, count: characters.count)
    guard CTFontGetGlyphsForCharacters(drawing, &characters, &glyphs, characters.count) else {
      return 0
    }
    return CTFontGetBoundingRectsForGlyphs(drawing, .horizontal, glyphs, nil, 1).midX
  }

  static func descent(of font: CTFont) -> CGFloat {
    var descent = CTFontGetDescent(font)
    var lineGap = CTFontGetLeading(font)
    if let math = CTFontCopyTable(font, CTFontTableTag(kCTFontTableMATH), []),
      CFDataGetLength(math) > 0,
      let os2 = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?,
      os2.count >= 74
    {
      func int16(_ offset: Int) -> CGFloat {
        CGFloat(Int16(bitPattern: UInt16(os2[offset]) << 8 | UInt16(os2[offset + 1])))
      }
      let unitsPerEm = CGFloat(CTFontGetUnitsPerEm(font))
      descent = -int16(70) / unitsPerEm * CTFontGetSize(font)
      lineGap = int16(72) / unitsPerEm * CTFontGetSize(font)
    }
    if descent < 3, lineGap >= 3,
      (CTFontCopyFamilyName(font) as String).hasPrefix("Hiragino")
    {
      descent = 3
    }
    return descent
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

  /// Draws `line` with its baseline origin at `origin` into `context` as WebKit draws it over
  /// the page: each glyph run in its own color, synthetic bold as four impressions (see
  /// `draw(_:at:target:)`).
  static func draw(
    _ line: CTLine, in context: CGContext, at origin: CGPoint, synthesis: Synthesis
  ) {
    draw(runs(of: line, synthesis: synthesis), at: origin) { _, color, offsets in
      color.map { context.setFillColor($0) }
      return offsets.map { ($0, .context(context)) }
    }
  }

  /// Draws `line` with its baseline origin at `origin` into `layers`: color glyphs in their own
  /// colors into the color layer, other glyphs into the coverage.
  static func draw(_ line: CTLine, in layers: Layers, at origin: CGPoint, synthesis: Synthesis) {
    draw(runs(of: line, synthesis: synthesis), in: layers, at: origin)
  }

  /// Draws laid out `runs` with their baseline origin at `origin` into `context`, color glyphs
  /// and others alike, in the context's fill color.
  static func draw(_ runs: [Run], in context: CGContext, at origin: CGPoint) {
    draw(runs, at: origin) { _, _, offsets in offsets.map { ($0, .context(context)) } }
  }

  /// Draws laid out `runs` with their baseline origin at `origin` into `layers`.
  static func draw(_ runs: [Run], in layers: Layers, at origin: CGPoint) {
    draw(runs, at: origin) { run, color, offsets in
      if run.colorGlyphs {
        guard let context = layers.color else { return [] }
        color.map { context.setFillColor($0) }
        return offsets.map { ($0, .context(context)) }
      }
      return offsets.enumerated().map { ($1, .coverage(layers, impression: $0)) }
    }
  }

  /// Where `draw(_:at:target:)` draws an impression: into a context, or into the
  /// coverage of `layers` as impression `impression` of its run.
  private enum Destination {
    case context(CGContext)
    case coverage(Layers, impression: Int)
  }

  /// The glyph runs of `line`, each with the synthesis `draw(_:at:target:)` applies to it.
  static func runs(of line: CTLine, synthesis: Synthesis) -> [Run] {
    var runs: [Run] = []
    for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let attributes = CTRunGetAttributes(run) as NSDictionary
      guard let value = attributes[kCTFontAttributeName as String] else { continue }
      let count = CTRunGetGlyphCount(run)
      guard count > 0 else { continue }
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var positions = [CGPoint](repeating: .zero, count: count)
      CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
      CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
      runs.append(
        makeRun(
          font: value as! CTFont, attributes: attributes, glyphs: glyphs, positions: positions,
          synthesis: synthesis))
    }
    return runs
  }

  /// Whether a cluster's UTF-16 units are all white space, without decoding ASCII (H36).
  static func isWhitespace(_ units: ArraySlice<UInt16>) -> Bool {
    if units.allSatisfy({ $0 < 0x80 }) {
      return units.allSatisfy { $0 == 0x20 || (0x09...0x0D).contains($0) }
    }
    return String(decoding: units, as: UTF16.self).allSatisfy(\.isWhitespace)
  }

  /// The runs of each cluster in `ranges` (UTF-16 ranges of the line's text, in order) taken
  /// from `line`, with positions from the cluster's first glyph, as a line of the cluster alone
  /// would place them. Glyphs of text outside every range are left out.
  static func clusterRuns(of line: CTLine, ranges: [Range<Int>], synthesis: Synthesis) -> [[Run]] {
    // The cluster of each UTF-16 index, or -1.
    var cluster = [Int](repeating: -1, count: ranges.last?.upperBound ?? 0)
    for (index, range) in ranges.enumerated() {
      for unit in range { cluster[unit] = index }
    }
    let piece = { (unit: CFIndex) -> Int? in
      unit >= 0 && unit < cluster.count && cluster[unit] >= 0 ? cluster[unit] : nil
    }
    var runs = [[Run]](repeating: [], count: ranges.count)
    var origins = [CGFloat?](repeating: nil, count: ranges.count)
    for ctRun in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
      let attributes = CTRunGetAttributes(ctRun) as NSDictionary
      guard let value = attributes[kCTFontAttributeName as String] else { continue }
      let font = value as! CTFont
      let count = CTRunGetGlyphCount(ctRun)
      guard count > 0 else { continue }
      var glyphs = [CGGlyph](repeating: 0, count: count)
      var positions = [CGPoint](repeating: .zero, count: count)
      var indices = [CFIndex](repeating: 0, count: count)
      CTRunGetGlyphs(ctRun, CFRange(location: 0, length: 0), &glyphs)
      CTRunGetPositions(ctRun, CFRange(location: 0, length: 0), &positions)
      CTRunGetStringIndices(ctRun, CFRange(location: 0, length: 0), &indices)
      var start = 0
      while start < count {
        guard let index = piece(indices[start]) else {
          start += 1
          continue
        }
        var end = start + 1
        while end < count, piece(indices[end]) == index { end += 1 }
        let origin = origins[index] ?? positions[start].x
        origins[index] = origin
        runs[index].append(
          makeRun(
            font: font, attributes: attributes, glyphs: Array(glyphs[start..<end]),
            positions: positions[start..<end].map { CGPoint(x: $0.x - origin, y: $0.y) },
            synthesis: synthesis))
        start = end
      }
    }
    return runs
  }

  private static func makeRun(
    font: CTFont, attributes: NSDictionary, glyphs: [CGGlyph], positions: [CGPoint],
    synthesis: Synthesis
  ) -> Run {
    Run(
      font: font, glyphs: glyphs, positions: positions,
      color: attributes[kCTForegroundColorAttributeName as String].map { $0 as! CGColor },
      skew: synthesis.oblique(font) ? syntheticObliqueSkew : 0,
      impressions: synthesis.bold(font)
        ? syntheticBoldImpressions.map { $0 * CTFontGetSize(font) / 36 } : [0],
      colorGlyphs: CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs))
  }

  /// Draws each glyph run of a line with its baseline origin at `origin`, synthesizing bold and
  /// oblique per run as WebKit does: an oblique run is skewed by the text matrix, and a bold run
  /// is drawn at 0, d / 2 (twice) and d to the right, where d is the font size / 36. WebKit's
  /// source draws only 0 and d (`FontCascadeCoreText.cpp`), but the WebKit in macOS draws the
  /// two-impression run twice, the second time d / 2 over; pixel fits matched that at every size
  /// from 12px to 48px, with Core Graphics snapping each impression to the device pixel grid in
  /// both. Advances are unchanged; cluster positions come from WebKit. `target` gets a run,
  /// its color and its impression offsets, and returns where to draw each impression.
  ///
  /// The line's origin goes into the glyph positions given to `CTFontDrawGlyphs`, not into the
  /// text matrix: a fractional translation in the text matrix resamples a color bitmap glyph
  /// such as an emoji, so it would land a fraction of a pixel off WebKit's. Outline glyphs come
  /// out the same either way.
  private static func draw(
    _ runs: [Run], at origin: CGPoint,
    target: (Run, CGColor?, [CGFloat]) -> [(CGFloat, Destination)]
  ) {
    for run in runs {
      for (offset, destination) in target(run, run.color, run.impressions) {
        // The baseline stays in the text matrix, because the matrix skews the positions too.
        // It falls on a whole device pixel, so it does not resample bitmaps.
        let matrix = CGAffineTransform(a: 1, b: 0, c: run.skew, d: 1, tx: 0, ty: origin.y)
        let placed = run.positions.map { CGPoint(x: $0.x + origin.x + offset, y: $0.y) }
        let font = run.font
        let glyphs = run.glyphs
        switch destination {
        case .context(let context):
          context.textMatrix = matrix
          CTFontDrawGlyphs(font, glyphs, placed, glyphs.count, context)
          context.textMatrix = .identity
        case .coverage(let layers, let impression):
          layers.add(font, glyphs: glyphs, at: placed, textMatrix: matrix, impression: impression)
        }
      }
    }
  }

  /// The bitmaps a line is drawn into: its coverage, and a premultiplied RGBA layer for color
  /// glyphs, made on first use.
  ///
  /// The coverage is drawn with the opaque text color `fill`. Core Graphics' font smoothing,
  /// which WebKit leaves on, thickens glyphs by the luminance of their color, light text the
  /// most, and it does so in an alpha-only bitmap as over an opaque page. Pixel fits against
  /// WebKit matched this coverage on gray, blue, white and black at 12px to 32px.
  ///
  /// Core Graphics composites each glyph over the page on its own, so where glyphs overlap, as
  /// synthetic bold impressions, touching serifs, italics and combining marks do, the page is
  /// rounded once per glyph. The coverage therefore keeps every glyph apart: `coverage()` draws
  /// each glyph on its own in WebKit's order, a run of glyphs in one font at a time and each run
  /// one impression at a time, and slice k holds, at each pixel, the k-th glyph drawn over it.
  /// Past `maximumSlices`, further glyphs are merged into the last slice as an alpha-only bitmap
  /// merges them.
  final class Layers {
    /// The most slices a line gets, which bounds its texture and its compositing work where
    /// glyphs pile up, such as text with many stacked combining marks. Synthetic bold takes four.
    static let maximumSlices = 8

    private struct Draw {
      var font: CTFont
      var glyphs: [CGGlyph]
      var positions: [CGPoint]
      var textMatrix: CGAffineTransform
      var impression: Int
    }

    private let width: Int
    private let height: Int
    private let transform: CGAffineTransform
    private let fill: CGColor
    private let rasters: GlyphRasters?
    /// Whether glyph origins are quantized to subpixel positions, as WebKit draws text without
    /// a rotation or skew (H71).
    var quantizes = true
    /// The width glyphs are stroked with in user space, or zero to fill them (H153). Without
    /// font smoothing, the fill under a stroke of that width instead (H166).
    var strokeWidth: CGFloat = 0
    /// Whether glyphs are drawn with font smoothing (H153).
    var smooths = true
    private var draws: [Draw] = []
    private var colorLayer: CGContext?

    /// Layers the size of a line's texture, with user space mapped by `transform`, whose
    /// coverage is drawn with `fill`. Glyphs are drawn through `rasters` when given.
    init(
      width: Int, height: Int, transform: CGAffineTransform, fill: CGColor,
      rasters: GlyphRasters? = nil
    ) {
      self.width = width
      self.height = height
      self.transform = transform
      self.fill = fill
      self.rasters = rasters
    }

    /// Adds `glyphs` at `positions` under `textMatrix` as impression `impression` of their run
    /// to the coverage.
    func add(
      _ font: CTFont, glyphs: [CGGlyph], at positions: [CGPoint], textMatrix: CGAffineTransform,
      impression: Int
    ) {
      draws.append(
        Draw(
          font: font, glyphs: glyphs, positions: positions, textMatrix: textMatrix,
          impression: impression))
    }

    /// Draws the glyphs added so far and returns the coverage slices, top row first; empty when
    /// no glyph was added.
    func coverage() -> [[UInt8]] {
      // The slices one after another, `slices.count` of them allocated and `slices.used`
      // written, so each glyph is composited through one buffer (H37).
      var slices = Slices()
      var depth = [UInt8](repeating: 0, count: width * height)
      var last: (CTFont, CGAffineTransform, GlyphRasters.Style)?
      // WebKit draws a run of glyphs in one font one impression after another, so draws are
      // grouped into runs of the same font and ordered by impression within each.
      for draw in Self.paintOrder(draws, font: \.font, impression: \.impression) {
        let style = rasters.map { style(of: draw, in: $0, last: &last) }
        for (glyph, position) in zip(draw.glyphs, draw.positions) {
          self.draw(
            draw.font, glyph: glyph, at: position, textMatrix: draw.textMatrix, style: style,
            into: &slices, depth: &depth)
        }
      }
      let plane = width * height
      return (0..<slices.used).map { Array(slices.storage[$0 * plane..<($0 + 1) * plane]) }
    }

    /// Coverage slices stored one after another: `count` allocated, `used` written to.
    struct Slices {
      var storage: [UInt8] = []
      var count = 0
      var used = 0
    }

    /// `draws` in the order WebKit draws them: a run of draws in one font one impression after
    /// another, each impression in the order it was added.
    static func paintOrder<Draw>(
      _ draws: [Draw], font: (Draw) -> CTFont, impression: (Draw) -> Int
    ) -> [Draw] {
      var ordered: [Draw] = []
      ordered.reserveCapacity(draws.count)
      var start = 0
      while start < draws.count {
        var end = start + 1
        while end < draws.count, CFEqual(font(draws[end]), font(draws[start])) { end += 1 }
        ordered += draws[start..<end].enumerated().sorted {
          (impression($0.element), $0.offset) < (impression($1.element), $1.offset)
        }.map(\.element)
        start = end
      }
      return ordered
    }

    private func draw(
      _ font: CTFont, glyph: CGGlyph, at position: CGPoint, textMatrix: CGAffineTransform,
      style: GlyphRasters.Style?, into slices: inout Slices, depth: inout [UInt8]
    ) {
      let origin = position.applying(textMatrix).applying(transform)
      let raster: GlyphRasters.Raster?
      // Integer device offsets of the glyph's raster, bottom-up.
      let shiftX: Int
      let shiftY: Int
      if let rasters, let style {
        let key = GlyphRasters.Key(style: style, glyph: glyph, origin: origin)
        shiftX = key.shiftX
        shiftY = key.shiftY
        raster = rasters.raster(for: key) {
          Self.rasterize(
            font, glyph: glyph, at: position, textMatrix: textMatrix, transform: transform,
            fill: fill, shiftX: key.shiftX, shiftY: key.shiftY)
        }
      } else {
        shiftX = Int(origin.x.rounded(.down))
        shiftY = Int(origin.y.rounded(.down))
        raster = Self.rasterize(
          font, glyph: glyph, at: position, textMatrix: textMatrix, transform: transform,
          fill: fill, shiftX: shiftX, shiftY: shiftY, quantizes: quantizes,
          strokeWidth: strokeWidth, smooths: smooths)
      }
      guard let raster else { return }
      let x0 = raster.x + shiftX
      let y0 = raster.y + shiftY
      let top = height - (y0 + raster.height)
      let rows = max(0, -top)..<max(max(0, -top), min(raster.height, height - top))
      let columns = max(0, -x0)..<max(max(0, -x0), min(raster.width, width - x0))
      guard !rows.isEmpty, !columns.isEmpty else { return }
      // A glyph deepens each pixel by at most one slice, so the slice after the last one used
      // is the last it can need.
      let plane = width * height
      let needed = min(slices.used + 1, Self.maximumSlices)
      if slices.count < needed {
        slices.storage.append(contentsOf: repeatElement(0, count: (needed - slices.count) * plane))
        slices.count = needed
      }
      var used = slices.used
      let rasterWidth = raster.width
      let width = self.width
      raster.bytes.withUnsafeBufferPointer { source in
        depth.withUnsafeMutableBufferPointer { depth in
          slices.storage.withUnsafeMutableBufferPointer { storage in
            for row in rows {
              let sourceRow = row * rasterWidth
              let pixelRow = (top + row) * width + x0
              for column in columns {
                let value = source[sourceRow + column]
                guard value > 0 else { continue }
                let pixel = pixelRow + column
                let slice = Int(depth[pixel])
                if slice < Self.maximumSlices {
                  storage[slice * plane + pixel] = value
                  depth[pixel] += 1
                  used = max(used, slice + 1)
                } else {
                  let index = (slice - 1) * plane + pixel
                  let last = Int(storage[index])
                  storage[index] = UInt8(last + (Int(value) * (255 - last) + 127) / 255)
                }
              }
            }
          }
        }
      }
      slices.used = used
    }

    /// The interned style of `draw`'s glyphs. Consecutive runs mostly share a font and text
    /// matrix, so `last` keeps the previous one to skip the lookup.
    private func style(
      of draw: Draw, in rasters: GlyphRasters,
      last: inout (CTFont, CGAffineTransform, GlyphRasters.Style)?
    ) -> GlyphRasters.Style {
      let matrix = draw.textMatrix
      if let (font, previous, style) = last, CFEqual(font, draw.font), previous.a == matrix.a,
        previous.b == matrix.b, previous.c == matrix.c, previous.d == matrix.d
      {
        return style
      }
      let style = rasters.style(
        font: draw.font, transform: transform, textMatrix: matrix, fill: fill)
      last = (draw.font, matrix, style)
      return style
    }

    /// Draws one glyph on its own, with its device position moved by (-shiftX, -shiftY) whole
    /// pixels so its pixel phase is unchanged. The raster's origin is relative to that shift.
    static func rasterize(
      _ font: CTFont, glyph: CGGlyph, at position: CGPoint, textMatrix: CGAffineTransform,
      transform: CGAffineTransform, fill: CGColor, shiftX: Int, shiftY: Int,
      quantizes: Bool = true, strokeWidth: CGFloat = 0, smooths: Bool = true
    ) -> GlyphRasters.Raster? {
      var glyph = glyph
      var position = position
      var box = CGRect.zero
      CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, &box, 1)
      guard !box.isNull, box.width > 0, box.height > 0 else { return nil }
      // The glyph's device pixels with room for antialiasing and font smoothing; the device
      // origin is the bottom left.
      let device = box.offsetBy(dx: position.x, dy: position.y).applying(textMatrix)
        .applying(transform).offsetBy(dx: CGFloat(-shiftX), dy: CGFloat(-shiftY))
        .insetBy(dx: -4, dy: -4)
        .insetBy(dx: -strokeWidth * abs(transform.a), dy: -strokeWidth * abs(transform.d))
      let x0 = Int(device.minX.rounded(.down))
      let y0 = Int(device.minY.rounded(.down))
      let x1 = Int(device.maxX.rounded(.up))
      let y1 = Int(device.maxY.rounded(.up))
      guard x1 > x0, y1 > y0,
        let scratch = configure(
          CGContext(
            data: nil, width: x1 - x0, height: y1 - y0, bitsPerComponent: 8,
            bytesPerRow: x1 - x0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue))
      else { return nil }
      // Moved by whole pixels, the glyph lands on the same pixel phase as in the line.
      scratch.setShouldSubpixelQuantizeFonts(quantizes)
      scratch.translateBy(x: CGFloat(-x0 - shiftX), y: CGFloat(-y0 - shiftY))
      scratch.concatenate(transform)
      scratch.setFillColor(fill)
      if !smooths { scratch.setShouldSmoothFonts(false) }
      if strokeWidth > 0 {
        scratch.setStrokeColor(fill)
        scratch.setLineWidth(strokeWidth)
        scratch.setTextDrawingMode(.stroke)
      }
      scratch.textMatrix = textMatrix
      CTFontDrawGlyphs(font, &glyph, &position, 1, scratch)
      guard let data = scratch.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
      let width = x1 - x0
      let height = y1 - y0
      if strokeWidth > 0, !smooths {
        // WebKit fills and strokes a glyph in one call, where Core Graphics covers a pixel by
        // the stroke and gives the fill only what the two together cover beyond it: the fill
        // under a stroke s, of the union u, is (u - s) / (1 - s), rounded up, as WebKit's pixels
        // measured (H166).
        let stroke = Array(UnsafeBufferPointer(start: data, count: width * height))
        data.update(repeating: 0, count: width * height)
        scratch.setTextDrawingMode(.fillStroke)
        CTFontDrawGlyphs(font, &glyph, &position, 1, scratch)
        let union = UnsafeBufferPointer(start: data, count: width * height)
        let bytes = (0..<(width * height)).map { i -> UInt8 in
          let s = Int(stroke[i])
          let u = max(Int(union[i]), s)
          guard s < 255 else { return 0 }
          return UInt8((Double((u - s) * 255) / Double(255 - s)).rounded(.up))
        }
        return GlyphRasters.Raster(x: x0, y: y0, width: width, height: height, bytes: bytes)
      }
      return GlyphRasters.Raster(
        x: x0, y: y0, width: width, height: height,
        bytes: Array(UnsafeBufferPointer(start: data, count: width * height)))
    }

    /// The color glyph layer, or nil if it can't be made.
    var color: CGContext? {
      if let colorLayer { return colorLayer }
      colorLayer = Self.configure(
        CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue))
      colorLayer?.concatenate(transform)
      return colorLayer
    }

    private static func configure(_ context: CGContext?) -> CGContext? {
      context?.setShouldAntialias(true)
      context?.setShouldSubpixelPositionFonts(true)
      context?.setAllowsFontSubpixelPositioning(true)
      return context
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
    // `ui-monospace`, `ui-serif` and `ui-rounded` are the system font in its monospaced, serif
    // and rounded designs, as WebKit's `createSystemDesignFont` makes them (H223, H224).
    let design: NSFontDescriptor.SystemDesign?
    switch name.lowercased() {
    case "system-ui", "-apple-system", "blinkmacsystemfont", "ui-sans-serif":
      design = nil
    case "ui-monospace":
      design = .monospaced
    case "ui-serif":
      design = .serif
    case "ui-rounded":
      design = .rounded
    default:
      guard let family = defaultFamilies[name.lowercased()] else { return nil }
      return installedFont(family, size: size, weight: weight, italic: italic).map {
        ResolvedFont(font: $0)
      }
    }
    guard let base = CTFontCreateUIFontForLanguage(.system, size, nil) else { return nil }
    var descriptor = CTFontCopyFontDescriptor(base)
    var traits: [CFString: Any] = [:]
    if let design {
      guard let designed = (descriptor as NSFontDescriptor).withDesign(design) else { return nil }
      descriptor = designed as CTFontDescriptor
      // The design travels in the traits the weight and slant join.
      traits =
        (CTFontDescriptorCopyAttribute(descriptor, kCTFontTraitsAttribute) as? [CFString: Any])
        ?? [:]
      traits[kCTFontSymbolicTrait] = nil
    }
    traits[kCTFontWeightTrait] = cssWeight(weight)
    if italic { traits[kCTFontSymbolicTrait] = CTFontSymbolicTraits.traitItalic.rawValue }
    var font = styled(descriptor, traits: traits, size: size)
    // WebKit's `preparePlatformFont` sets a variable system font's weight axis to the CSS weight
    // itself, between the named instances the traits match (H211).
    let wght = 0x7767_6874
    let axes = (CTFontCopyVariationAxes(font) as? [[CFString: Any]]) ?? []
    if axes.contains(where: { ($0[kCTFontVariationAxisIdentifierKey] as? Int) == wght }) {
      let variation = [kCTFontVariationAttribute: [wght: Double(weight == 0 ? 400 : weight)]]
      font = CTFontCreateCopyWithAttributes(
        font, size, nil, CTFontDescriptorCreateWithAttributes(variation as CFDictionary))
    }
    return ResolvedFont(font: font, systemCascade: cascadeNames(font))
  }

  /// WebKit's default families on macOS for the other generic families.
  private static let defaultFamilies = [
    "sans-serif": "Helvetica", "serif": "Times", "monospace": "Courier",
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

/// Glyph coverage rasters keyed by everything Core Graphics draws them from. Core Graphics
/// moves a glyph by whole device pixels and draws it from one of n bitmaps per pixel, where n
/// falls with the font's device size (docs/web-widget-display-list.md, H10), so a key holds the
/// glyph's bin, not its exact position, and a raster is reused wherever the glyph lands in
/// the same bin. Confined to the renderer queue.
final class GlyphRasters {
  struct Raster {
    /// The bottom-left pixel relative to the key's shift, bottom-up.
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    /// Coverage, top row first.
    var bytes: [UInt8]
  }

  /// What a glyph's raster depends on besides the glyph and its position: the font, the
  /// device transform, the text matrix without its translation, and the fill color.
  private struct StyleKey: Hashable {
    var font: CTFont
    var transform: SIMD4<Double>
    var textMatrix: SIMD4<Double>
    var fill: [CGFloat]

    static func == (lhs: StyleKey, rhs: StyleKey) -> Bool {
      lhs.transform == rhs.transform && lhs.textMatrix == rhs.textMatrix && lhs.fill == rhs.fill
        && CFEqual(lhs.font, rhs.font)
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(transform)
      hasher.combine(textMatrix)
      hasher.combine(fill)
      hasher.combine(CFHash(font))
    }
  }

  /// An interned style and its horizontal bins. Ids are never reused, so a key made with an id
  /// names one style for the life of the process, also after the style table is cleared.
  struct Style {
    var id: Int
    var bins: Int
  }

  struct Key: Hashable {
    var style: Int
    var glyph: CGGlyph
    /// The bin of the device x within its pixel, and the exact fraction of the device y.
    var binX: Int
    var fractionY: CGFloat
    /// Whole device pixels the raster is moved by.
    var shiftX: Int
    var shiftY: Int

    init(style: Style, glyph: CGGlyph, origin: CGPoint) {
      self.style = style.id
      self.glyph = glyph
      let x = origin.x + 1.0 / 1024
      shiftX = Int(x.rounded(.down))
      binX = min(
        style.bins - 1, Int(((x - CGFloat(shiftX)) * CGFloat(style.bins)).rounded(.down)))
      shiftY = Int(origin.y.rounded(.down))
      fractionY = origin.y - CGFloat(shiftY)
    }

    // Shift is where the raster goes, not what it looks like.
    static func == (lhs: Key, rhs: Key) -> Bool {
      lhs.style == rhs.style && lhs.glyph == rhs.glyph && lhs.binX == rhs.binX
        && lhs.fractionY == rhs.fractionY
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(style)
      hasher.combine(glyph)
      hasher.combine(binX)
      hasher.combine(fractionY)
    }
  }

  private var styles: [StyleKey: Style] = [:]
  private var nextStyle = 0

  /// The interned style of glyphs of `font` drawn under `textMatrix` and `transform` in `fill`.
  func style(
    font: CTFont, transform: CGAffineTransform, textMatrix: CGAffineTransform, fill: CGColor
  ) -> Style {
    let key = StyleKey(
      font: font, transform: SIMD4(transform.a, transform.b, transform.c, transform.d),
      textMatrix: SIMD4(textMatrix.a, textMatrix.b, textMatrix.c, textMatrix.d),
      fill: fill.components ?? [])
    if let style = styles[key] { return style }
    if styles.count >= Self.entryLimit { styles.removeAll() }
    let size = CTFontGetSize(font) * max(abs(transform.a), abs(transform.d))
    let style = Style(id: nextStyle, bins: Self.bins(deviceSize: size))
    nextStyle += 1
    styles[key] = style
    return style
  }

  /// How many horizontal positions per device pixel Core Graphics draws a glyph of `deviceSize`
  /// pixels at.
  static func bins(deviceSize: CGFloat) -> Int {
    guard deviceSize > 0 else { return 1 }
    return min(5, max(1, Int((100.0 / 3 / deviceSize).rounded(.up))))
  }

  static let entryLimit = 16_384
  private var rasters: [Key: Raster?] = [:]
  private(set) var rasterizedCount = 0

  var count: Int { rasters.count }

  /// The raster for `key`, drawn by `make` the first time. A raster is relative to its key's
  /// shift, so the one drawn at another shift in the same bin is reused as is.
  func raster(for key: Key, make: () -> Raster?) -> Raster? {
    if let raster = rasters[key] { return raster }
    if rasters.count >= Self.entryLimit { rasters.removeAll() }
    rasterizedCount += 1
    let raster = make()
    rasters[key] = raster
    return raster
  }
}

/// One R8 texture holding glyph rasters for the GPU, packed in shelves. When it is full, a new
/// texture replaces it and lines drawn from the old one are drawn again; the old texture lives
/// on while anything still draws from it. Confined to the renderer queue.
/// Color glyph rasters for lines drawn from the atlas, in an RGBA texture of premultiplied
/// color. Core Graphics draws a color bitmap glyph at any fractional horizontal position as one
/// bitmap shifted by whole device pixels (docs/web-widget-display-list.md, H38 and H39), so a
/// glyph is drawn once at a whole-pixel origin and keeps the fraction of a pixel past which
/// Core Graphics moves it one pixel further. Vertically it is resampled, but a line's baseline
/// falls on a whole device pixel. A glyph whose bitmap changes with its horizontal position,
/// such as an outline color glyph, gets no slot, and its line is drawn whole.
final class ColorGlyphAtlas {
  static let size = 1_024
  private let device: MTLDevice
  private(set) var texture: MTLTexture?

  struct Slot {
    var texels: SIMD4<Float>
    /// The raster's bottom-left pixel relative to the glyph's whole-pixel origin.
    var x: Int
    var y: Int
    /// The fraction of a device pixel at and past which the glyph lands one pixel to the right.
    var jumpX: CGFloat
  }

  /// A glyph drawn at a whole-pixel origin, and where it jumps; nil when it is not snapped.
  struct Raster {
    var x: Int
    var y: Int
    var width: Int
    var height: Int
    /// Premultiplied RGBA, top row first.
    var bytes: [UInt8]
    var jumpX: CGFloat
  }

  private struct Key: Hashable {
    var style: Int
    var glyph: CGGlyph
  }

  private var slots: [Key: Slot?] = [:]
  private var x = 0
  private var y = 0
  private var shelfHeight = 0

  init(device: MTLDevice) {
    self.device = device
  }

  /// The whole-pixel shift of a glyph whose origin falls at device coordinate `value`.
  static func shift(_ value: CGFloat, jump: CGFloat) -> Int {
    let whole = value.rounded(.down)
    return Int(whole) + (value - whole >= jump ? 1 : 0)
  }

  /// The slot of the glyph `glyph` in style `style`, drawn by `make` the first time; nil for a
  /// glyph that is not snapped or does not fit.
  func slot(style: Int, glyph: CGGlyph, make: () -> Raster?) -> Slot? {
    let key = Key(style: style, glyph: glyph)
    if let slot = slots[key] { return slot }
    guard let raster = make(), raster.width <= Self.size, raster.height <= Self.size else {
      slots[key] = .some(nil)
      return nil
    }
    if x + raster.width > Self.size {
      x = 0
      y += shelfHeight
      shelfHeight = 0
    }
    if texture == nil || y + raster.height > Self.size {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: Self.size, height: Self.size, mipmapped: false)
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let fresh = device.makeTexture(descriptor: descriptor) else { return nil }
      texture = fresh
      slots.removeAll()
      x = 0
      y = 0
      shelfHeight = 0
    }
    guard let texture else { return nil }
    if raster.width > 0, raster.height > 0 {
      raster.bytes.withUnsafeBytes {
        texture.replace(
          region: MTLRegionMake2D(x, y, raster.width, raster.height), mipmapLevel: 0,
          withBytes: $0.baseAddress!, bytesPerRow: raster.width * 4)
      }
    }
    let slot = Slot(
      texels: SIMD4(Float(x), Float(y), Float(raster.width), Float(raster.height)),
      x: raster.x, y: raster.y, jumpX: raster.jumpX)
    slots[key] = slot
    x += raster.width
    shelfHeight = max(shelfHeight, raster.height)
    return slot
  }

  /// `glyph` drawn as the color layer draws it under `transform`, at a whole-pixel origin, with
  /// the fraction past which it jumps right found by bisection; nil if a fractional horizontal
  /// origin changes its bitmap beyond a whole-pixel shift.
  static func rasterize(
    _ font: CTFont, glyph: CGGlyph, transform: CGAffineTransform, fill: CGColor
  ) -> Raster? {
    var bounds = CGRect.zero
    var glyph = glyph
    CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, &bounds, 1)
    let device = bounds.applying(transform)
    let padding = 4
    let width = Int(device.width.rounded(.up)) + 2 * padding + 2
    let height = Int(device.height.rounded(.up)) + 2 * padding + 2
    guard width > 0, height > 0, width <= 4_096, height <= 4_096 else { return nil }
    // The device origin inside the bitmap, a whole pixel left of and below the glyph's bounds.
    let originX = padding - Int(device.minX.rounded(.down))
    let originY = padding - Int(device.minY.rounded(.down))
    let inverse = transform.inverted()
    // The glyph's bitmap and its bottom-left pixel relative to the origin, drawn at a
    // fractional offset from it.
    func draw(_ fx: CGFloat, _ fy: CGFloat) -> (x: Int, y: Int, w: Int, h: Int, bytes: [UInt8])? {
      guard
        let context = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return nil }
      context.setShouldAntialias(true)
      context.setShouldSubpixelPositionFonts(true)
      context.setAllowsFontSubpixelPositioning(true)
      context.concatenate(transform)
      context.setFillColor(fill)
      // As the color layer draws: the baseline in the text matrix, the rest in the position.
      let target = CGPoint(x: CGFloat(originX) + fx, y: CGFloat(originY) + fy).applying(inverse)
      context.textMatrix = CGAffineTransform(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: target.y)
      var position = CGPoint(x: target.x, y: 0)
      CTFontDrawGlyphs(font, &glyph, &position, 1, context)
      guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
      var minX = width
      var maxX = -1
      var minRow = height
      var maxRow = -1
      for row in 0..<height {
        for column in 0..<width where data[(row * width + column) * 4 + 3] > 0 {
          minX = min(minX, column)
          maxX = max(maxX, column)
          minRow = min(minRow, row)
          maxRow = max(maxRow, row)
        }
      }
      guard maxX >= 0 else { return (0, 0, 0, 0, []) }
      var bytes: [UInt8] = []
      bytes.reserveCapacity((maxX - minX + 1) * (maxRow - minRow + 1) * 4)
      for row in minRow...maxRow {
        let start = (row * width + minX) * 4
        bytes += UnsafeBufferPointer(start: data + start, count: (maxX - minX + 1) * 4)
      }
      // Rows are top first; y counts from the bottom.
      return (
        minX - originX, height - 1 - maxRow - originY, maxX - minX + 1, maxRow - minRow + 1, bytes
      )
    }
    guard let reference = draw(0, 0) else { return nil }
    // The fraction at and past which the glyph lands one pixel to the right, if every position
    // in between gives the reference bitmap shifted by 0 or 1 pixel.
    var low: CGFloat = 0
    var high: CGFloat = 1
    for _ in 0..<16 {
      let middle = (low + high) / 2
      guard let drawn = draw(middle, 0), drawn.bytes == reference.bytes,
        drawn.w == reference.w, drawn.h == reference.h, drawn.y == reference.y
      else { return nil }
      switch drawn.x - reference.x {
      case 0: low = middle
      case 1: high = middle
      default: return nil
      }
    }
    return Raster(
      x: reference.x, y: reference.y, width: reference.w, height: reference.h,
      bytes: reference.bytes, jumpX: high)
  }
}

final class GlyphAtlas {
  static let size = 2_048
  private let device: MTLDevice
  private(set) var texture: MTLTexture?
  /// Where a raster sits in the texture, and its bottom-left pixel relative to its key's shift.
  struct Slot {
    var texels: SIMD4<Float>
    var x: Int
    var y: Int
  }

  private var slots: [GlyphRasters.Key: Slot] = [:]
  private var x = 0
  private var y = 0
  private var shelfHeight = 0

  init(device: MTLDevice) {
    self.device = device
  }

  var count: Int { slots.count }

  /// The slot of the raster for `key`, if it was uploaded.
  func cachedSlot(for key: GlyphRasters.Key) -> Slot? {
    slots[key]
  }

  /// The slot holding `raster`, uploading it the first time. Nil if it can't fit.
  func slot(for key: GlyphRasters.Key, raster: GlyphRasters.Raster) -> Slot? {
    if let slot = slots[key] { return slot }
    guard raster.width <= Self.size, raster.height <= Self.size else { return nil }
    if x + raster.width > Self.size {
      x = 0
      y += shelfHeight
      shelfHeight = 0
    }
    if texture == nil || y + raster.height > Self.size {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .r8Unorm, width: Self.size, height: Self.size, mipmapped: false)
      descriptor.usage = .shaderRead
      descriptor.storageMode = .shared
      guard let fresh = device.makeTexture(descriptor: descriptor) else { return nil }
      texture = fresh
      slots.removeAll()
      x = 0
      y = 0
      shelfHeight = 0
    }
    guard let texture else { return nil }
    raster.bytes.withUnsafeBytes {
      texture.replace(
        region: MTLRegionMake2D(x, y, raster.width, raster.height), mipmapLevel: 0,
        withBytes: $0.baseAddress!, bytesPerRow: raster.width)
    }
    let slot = Slot(
      texels: SIMD4(Float(x), Float(y), Float(raster.width), Float(raster.height)),
      x: raster.x, y: raster.y)
    slots[key] = slot
    x += raster.width
    shelfHeight = max(shelfHeight, raster.height)
    return slot
  }
}

extension WebWidgetTextRasterizer {
  /// Where the glyph outlines of a text item without a scale, rotation or skew cross the band
  /// from `top` to `bottom` in canvas pixels, as the x range in canvas pixels of each glyph's
  /// outline within the band, as WebKit finds where an underline skips ink (H156); nil when the
  /// line can't be laid out.
  func inkRanges(
    for item: LDTXWebWidgetItem, in list: WebWidgetDisplayList, top: Float, bottom: Float,
    targetScale: Float
  ) -> (ranges: [ClosedRange<Float>], fontHeight: Float)? {
    guard let text = list.string(item.source), !text.isEmpty, item.fontSize.isFinite,
      item.fontSize > 0, item.w > 0, item.h > 0, item.m.0 == 1, item.m.1 == 0, item.m.2 == 0,
      item.m.3 == 1, let colorString = list.string(item.fill), let color = color(colorString),
      color.alpha > 0
    else { return nil }
    let glyphs = Array(list.glyphs[Int(item.glyphStart)..<Int(item.glyphStart + item.glyphCount)])
    let key = Key(
      text: text, fontFamily: list.string(item.fontFamily) ?? "",
      fontSizeBits: item.fontSize.bitPattern, fontWeight: item.fontWeight,
      italic: item.italic != 0, letterSpacingBits: item.letterSpacing.bitPattern,
      wordSpacingBits: item.wordSpacing.bitPattern, color: colorString, scaleExponent: 0,
      offsets: item.typeset != 0
        ? nil : glyphs.map { Int32(((($0.x - item.x) * 64).rounded()).clamped(to: -1e9...1e9)) },
      heightBits: item.h.bitPattern, phaseX: 0, phaseY: 0, aligned: false,
      tabular: item.tabular != 0, tabularWidthBits: item.tabular != 0 ? item.w.bitPattern : 0,
      smallCaps: item.smallCaps != 0,
      uprightWidthBits: item.upright != 0 ? item.w.bitPattern : 0)
    let layout = layout(key: key, item: item, glyphs: glyphs, color: color)
    // The baseline on the nearest whole target pixel, as the line is drawn.
    let baseline =
      ((item.m.5 + item.y + item.h - Float(layout.descent)) * targetScale).rounded() / targetScale
    let left = item.m.4 + item.x
    var ranges: [ClosedRange<Float>] = []
    for cluster in layout.clusters {
      for run in cluster.runs where !run.colorGlyphs {
        for (glyph, position) in zip(run.glyphs, run.positions) {
          var transform = CGAffineTransform(
            a: 1, b: 0, c: -run.skew, d: -1,
            tx: CGFloat(left + cluster.offset) + position.x, ty: CGFloat(baseline))
          guard let path = CTFontCreatePathForGlyph(run.font, glyph, &transform),
            let range = Self.band(of: path, top: CGFloat(top), bottom: CGFloat(bottom))
          else { continue }
          ranges.append(Float(range.lowerBound)...Float(range.upperBound))
        }
      }
    }
    return (ranges, Float(Self.height(of: layout.font.font)))
  }

  /// The height WebKit gives `font` (`FontMetrics::height`): its ascent, which Times, Helvetica
  /// and Courier raise by 15% of the ascent and descent rounded (`Font::platformInit`), and its
  /// descent.
  static func height(of font: CTFont) -> CGFloat {
    let ascent = CTFontGetAscent(font)
    let descent = descent(of: font)
    let family = CTFontCopyFamilyName(font) as String
    let raise =
      ["Times", "Helvetica", "Courier"].contains(family) ? ((ascent + descent) * 0.15).rounded() : 0
    return ascent + raise + descent
  }

  /// The x range of a path's outline between `top` and `bottom`, as WebKit's
  /// `findPathIntersections` finds it: each element a straight line from its start to its end
  /// point, whose crossings of the two lines and whose starts between them count; nil when none
  /// does.
  static func band(of path: CGPath, top: CGFloat, bottom: CGFloat) -> ClosedRange<CGFloat>? {
    var low = CGFloat.infinity
    var high = -CGFloat.infinity
    var current = CGPoint.zero
    var start = CGPoint.zero
    func update(_ x: CGFloat) {
      low = min(low, x)
      high = max(high, x)
    }
    func line(to point: CGPoint) {
      for y in [top, bottom]
      where (current.y < y && point.y > y) || (current.y > y && point.y < y) {
        update(current.x + (y - current.y) * (point.x - current.x) / (point.y - current.y))
      }
      if current.y >= top && current.y <= bottom { update(current.x) }
      current = point
    }
    path.applyWithBlock { element in
      let e = element.pointee
      switch e.type {
      case .moveToPoint:
        start = e.points[0]
        current = start
      case .addLineToPoint: line(to: e.points[0])
      case .addQuadCurveToPoint: line(to: e.points[1])
      case .addCurveToPoint: line(to: e.points[2])
      case .closeSubpath: line(to: start)
      @unknown default: break
      }
    }
    return low <= high ? low...high : nil
  }
}
