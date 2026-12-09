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
  init?(tag: UInt8, index: Int, tables: WebWidgetTables) {
    func radii(_ index: UInt32) -> [Float] {
      let r = tables.records(LDTXWebWidgetTableRadii, as: LDTXWebWidgetRadii.self)[Int(index)].r
      return [r.0, r.1, r.2, r.3, r.4, r.5, r.6, r.7]
    }
    func record<T>(_ table: LDTXWebWidgetTable, _ type: T.Type) -> T {
      tables.records(table, as: type)[index]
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
    default:
      return nil
    }
    width = place.w
    height = place.h
  }
}
