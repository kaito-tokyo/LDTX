// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWebWidgetWire

/// What an item of kind paint draws, in its box's own CSS pixels: the box spans (0, 0) to
/// (`width`, `height`), and positions are relative to its top left corner, so that the same
/// painting at another place is the same value. Colors are the wire's RGBA. Radii are those of
/// `LDTXWebWidgetRadii`.
public struct WebWidgetPaint: Hashable, Sendable {
  public enum Shape: Hashable, Sendable {
    /// A border dashed, or dotted, of one width and color over `background`.
    case dashedBorder(radii: [Float], width: Float, color: UInt32, background: UInt32, dotted: Bool)
    /// A border whose top, right, bottom and left sides have their own widths and colors,
    /// meeting on their corners' diagonals, over `background`.
    case sideBorder(radii: [Float], widths: [Float], colors: [UInt32], background: UInt32)
    /// A gradient filling the box. `geometry` is a linear gradient's start and end, a radial
    /// one's center and horizontal and vertical radius, or a conic one's center and starting
    /// angle in radians.
    case gradient(shape: LDTXWebWidgetGradientShape, geometry: [Float], stops: [Stop])
    /// The box's outer shadow, outside the box, over which `background` fills the box.
    case shadow(
      radii: [Float], color: UInt32, background: UInt32, blur: Float, dx: Float, dy: Float,
      spread: Float)
    /// A shadow inside the box.
    case insetShadow(
      radii: [Float], color: UInt32, blur: Float, dx: Float, dy: Float, spread: Float)
    /// The box filled with one color and blurred by a standard deviation of `deviation`.
    case blurredFill(color: UInt32, deviation: Float)
    /// A wavy line along the box's middle, as thick as the box, with a step and amplitude.
    case wave(color: UInt32, step: Float, amplitude: Float)
    /// A polygon filled under the nonzero rule.
    case polygon(color: UInt32, points: [SIMD2<Float>])
    /// A line of text filled in one color, or stroked `stroke` wide when that is not 0, and
    /// blurred by a Gaussian of standard deviation `blur` / 2 when that is not 0: a stroked
    /// text line, or a text shadow.
    case text(Text, color: UInt32, stroke: Float, blur: Float)
    /// A line filling the box, cut where the glyphs of `text` cross it.
    case inkSkippingLine(color: UInt32, text: Text)
    /// `mark`, one glyph in its font, centered over the first glyph of `cluster` in the font at
    /// twice the size, its baseline the font's descent above the box's bottom.
    case emphasisMark(mark: String, cluster: String, font: Font, color: UInt32)
  }

  public struct Font: Hashable, Sendable {
    public var family: String
    public var size: Float
    public var weight: UInt16
    public var italic: Bool

    public init(family: String, size: Float, weight: UInt16, italic: Bool) {
      self.family = family
      self.size = size
      self.weight = weight
      self.italic = italic
    }
  }

  /// A line of text, its box relative to the painting's.
  public struct Text: Hashable, Sendable {
    public var text: String
    public var font: Font
    public var letterSpacing: Float
    public var wordSpacing: Float
    /// Each cluster's length in UTF-16 code units.
    public var lengths: [Int]
    /// Each cluster's offset from the line's left edge as WebKit laid it out, or nil for a
    /// typeset line, which LDTX lays out.
    public var offsets: [Float]?
    /// The line's box: its glyphs' baseline lies its font's descent above the bottom.
    public var x: Float
    public var y: Float
    public var width: Float
    public var height: Float

    public init(
      text: String, font: Font, letterSpacing: Float = 0, wordSpacing: Float = 0,
      lengths: [Int], offsets: [Float]?, x: Float = 0, y: Float = 0, width: Float,
      height: Float
    ) {
      self.text = text
      self.font = font
      self.letterSpacing = letterSpacing
      self.wordSpacing = wordSpacing
      self.lengths = lengths
      self.offsets = offsets
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }
  }

  public struct Stop: Hashable, Sendable {
    public var color: UInt32
    public var offset: Float

    public init(color: UInt32, offset: Float) {
      self.color = color
      self.offset = offset
    }
  }

  public var shape: Shape
  public var width: Float
  public var height: Float

  public init(_ shape: Shape, width: Float, height: Float) {
    self.shape = shape
    self.width = width
    self.height = height
  }

  /// The painting of record `index` of the table of `tag`, or nil for other tags.
  init?(tag: UInt8, index: Int, tables: WebWidgetTables, strings: [String]) {
    func radii(_ index: UInt32) -> [Float] {
      let r = tables.records(LDTXWebWidgetTableRadii, as: LDTXWebWidgetRadii.self)[Int(index)].r
      return [r.0, r.1, r.2, r.3, r.4, r.5, r.6, r.7]
    }
    func record<T>(_ table: LDTXWebWidgetTable, _ type: T.Type) -> T {
      tables.records(table, as: type)[index]
    }
    func font(_ index: UInt32) -> Font {
      let f = tables.records(LDTXWebWidgetTableFont, as: LDTXWebWidgetFont.self)[Int(index)]
      return Font(
        family: strings[Int(f.family)], size: f.size, weight: f.weight,
        italic: f.style & UInt8(LDTXWebWidgetFontItalic) != 0)
    }
    // A line's text and glyphs, its box relative to `origin`.
    func text(_ r: LDTXWebWidgetTextLine, from origin: LDTXWebWidgetPlace) -> Text {
      let glyphs = tables.records(LDTXWebWidgetTableGlyphs, as: LDTXWebWidgetGlyph.self)[
        Int(r.glyphFirst)..<Int(r.glyphFirst + r.glyphCount)]
      return Text(
        text: strings[Int(r.text)], font: font(r.font), letterSpacing: r.letterSpacing,
        wordSpacing: r.wordSpacing, lengths: glyphs.map { Int($0.length) },
        offsets: r.mode & UInt8(LDTXWebWidgetTextTypeset) != 0
          ? nil : glyphs.map { $0.x - r.place.x },
        x: r.place.x - origin.x, y: r.place.y - origin.y, width: r.place.w, height: r.place.h)
    }
    let place: LDTXWebWidgetPlace
    switch UInt32(tag) {
    case LDTXWebWidgetTagDashedBorder.rawValue:
      let r = record(LDTXWebWidgetTableDashedBorder, LDTXWebWidgetDashedBorder.self)
      place = r.place
      shape = .dashedBorder(
        radii: radii(r.radii), width: r.width, color: r.color, background: r.background,
        dotted: r.dotted != 0)
    case LDTXWebWidgetTagSideBorder.rawValue:
      let r = record(LDTXWebWidgetTableSideBorder, LDTXWebWidgetSideBorder.self)
      place = r.place
      shape = .sideBorder(
        radii: radii(r.radii), widths: [r.widths.0, r.widths.1, r.widths.2, r.widths.3],
        colors: [r.colors.0, r.colors.1, r.colors.2, r.colors.3], background: r.background)
    case LDTXWebWidgetTagRing.rawValue:
      let r = record(LDTXWebWidgetTableRing, LDTXWebWidgetRing.self)
      place = r.place
      shape = .sideBorder(
        radii: radii(r.radii), widths: [r.widths.0, r.widths.1, r.widths.2, r.widths.3],
        colors: Array(repeating: r.color, count: 4), background: r.background)
    case LDTXWebWidgetTagGradient.rawValue:
      let r = record(LDTXWebWidgetTableGradient, LDTXWebWidgetGradient.self)
      place = r.place
      let stops = tables.records(LDTXWebWidgetTableStops, as: LDTXWebWidgetStop.self)
      let g = r.geometry
      let geometry: [Float] =
        switch UInt32(r.shape) {
        case LDTXWebWidgetGradientLinear.rawValue:
          [g.0 - place.x, g.1 - place.y, g.2 - place.x, g.3 - place.y]
        default: [g.0 - place.x, g.1 - place.y, g.2, g.3]
        }
      shape = .gradient(
        shape: LDTXWebWidgetGradientShape(UInt32(r.shape)), geometry: geometry,
        stops: stops[Int(r.stopFirst)..<Int(r.stopFirst + r.stopCount)].map {
          Stop(color: $0.color, offset: $0.offset)
        })
    case LDTXWebWidgetTagShadow.rawValue:
      let r = record(LDTXWebWidgetTableShadow, LDTXWebWidgetShadow.self)
      place = r.place
      shape = .shadow(
        radii: radii(r.radii), color: r.color, background: r.background, blur: r.blur, dx: r.dx,
        dy: r.dy, spread: r.spread)
    case LDTXWebWidgetTagInsetShadow.rawValue:
      let r = record(LDTXWebWidgetTableInsetShadow, LDTXWebWidgetInsetShadow.self)
      place = r.place
      shape = .insetShadow(
        radii: radii(r.radii), color: r.color, blur: r.blur, dx: r.dx, dy: r.dy, spread: r.spread)
    case LDTXWebWidgetTagBlurredFill.rawValue:
      let r = record(LDTXWebWidgetTableBlurredFill, LDTXWebWidgetBlurredFill.self)
      place = r.place
      shape = .blurredFill(color: r.color, deviation: r.deviation)
    case LDTXWebWidgetTagWave.rawValue:
      let r = record(LDTXWebWidgetTableWave, LDTXWebWidgetWave.self)
      place = r.place
      shape = .wave(color: r.color, step: r.step, amplitude: r.amplitude)
    case LDTXWebWidgetTagPolygon.rawValue:
      let r = record(LDTXWebWidgetTablePolygon, LDTXWebWidgetPolygon.self)
      place = r.place
      let points = tables.records(LDTXWebWidgetTablePoints, as: LDTXWebWidgetPoint.self)
      shape = .polygon(
        color: r.color,
        points: points[Int(r.pointFirst)..<Int(r.pointFirst + r.pointCount)].map {
          SIMD2($0.x - place.x, $0.y - place.y)
        })
    case LDTXWebWidgetTagTextLine.rawValue, LDTXWebWidgetTagTextShadow.rawValue:
      let shadow = UInt32(tag) == LDTXWebWidgetTagTextShadow.rawValue
      let r = record(
        shadow ? LDTXWebWidgetTableTextShadow : LDTXWebWidgetTableTextLine,
        LDTXWebWidgetTextLine.self)
      place = r.place
      shape = .text(
        text(r, from: place), color: r.color, stroke: shadow ? 0 : r.strokeOrBlur,
        blur: shadow ? r.strokeOrBlur : 0)
    case LDTXWebWidgetTagInkSkippingLine.rawValue:
      let r = record(LDTXWebWidgetTableInkSkippingLine, LDTXWebWidgetInkSkippingLine.self)
      place = r.place
      let line = tables.records(LDTXWebWidgetTableTextLine, as: LDTXWebWidgetTextLine.self)[
        Int(r.textLine)]
      shape = .inkSkippingLine(color: r.color, text: text(line, from: place))
    case LDTXWebWidgetTagEmphasisMark.rawValue:
      let r = record(LDTXWebWidgetTableEmphasisMark, LDTXWebWidgetEmphasisMark.self)
      place = r.place
      shape = .emphasisMark(
        mark: strings[Int(r.mark)], cluster: strings[Int(r.cluster)], font: font(r.font),
        color: r.color)
    default:
      return nil
    }
    width = place.w
    height = place.h
  }
}
