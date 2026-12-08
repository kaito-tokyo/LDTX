// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWebWidget
import LDTXWebWidgetWire
import Testing

/// Builds wire payloads the way capture.js does.
private struct WireWriter {
  var bytes: [UInt8] = []

  mutating func u8(_ v: UInt8) { bytes.append(v) }
  mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { bytes += $0 } }
  mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { bytes += $0 } }
  mutating func f32(_ v: Float) { u32(v.bitPattern) }
  mutating func geometry(
    m: [Float] = [1, 0, 0, 1, 0, 0], x: Float, y: Float, w: Float, h: Float, opacity: Float = 1
  ) {
    for v in m { f32(v) }
    f32(x)
    f32(y)
    f32(w)
    f32(h)
    f32(opacity)
  }

  /// An item's geometry followed by its flags and, when given, its clip, the clip's radii and
  /// its own corner radii.
  mutating func itemGeometry(
    m: [Float] = [1, 0, 0, 1, 0, 0], x: Float, y: Float, w: Float, h: Float, clip: [Float]? = nil,
    radii: [Float]? = nil, corners: [Float]? = nil, flags: UInt8 = 0
  ) {
    geometry(m: m, x: x, y: y, w: w, h: h)
    u8((clip == nil ? 0 : radii == nil ? 1 : 3) | (corners == nil ? 0 : 4) | flags)
    for v in clip ?? [] { f32(v) }
    for v in radii ?? [] { f32(v) }
    for v in corners ?? [] { f32(v) }
  }

  mutating func header(
    items: UInt32, glyphs: UInt32, frames: UInt32, canvasColor: UInt32 = LDTX_WEB_WIDGET_NO_STRING
  ) {
    u32(LDTX_WEB_WIDGET_WIRE_MAGIC)
    u32(LDTX_WEB_WIDGET_WIRE_VERSION)
    u32(items)
    u32(glyphs)
    u32(frames)
    u32(canvasColor)
  }

  mutating func box(
    x: Float, y: Float, fill: UInt32, border: UInt32 = LDTX_WEB_WIDGET_NO_STRING, flags: UInt8 = 0,
    blend: UInt8 = 1, radiusY: Float = 0
  ) {
    u8(UInt8(LDTXWebWidgetItemKindBox.rawValue))
    itemGeometry(x: x, y: y, w: 10, h: 20, flags: flags)
    u32(fill)
    f32(4)
    f32(radiusY)
    f32(1)
    u32(border)
    if flags & 64 != 0 { u8(blend) }
  }

  mutating func group(count: UInt32, opacity: Float = 0.5) {
    u8(UInt8(LDTXWebWidgetItemKindGroup.rawValue))
    geometry(x: 0, y: 0, w: 0, h: 0, opacity: opacity)
    u8(0)
    u32(count)
  }

  mutating func gradient(
    stops: UInt32, line: [Float] = [0, 10, 40, 10], flags: UInt8 = 0, composite: UInt8 = 0
  ) {
    u8(UInt8(LDTXWebWidgetItemKindGradient.rawValue))
    geometry(x: 0, y: 0, w: 40, h: 20)
    u8(flags)
    u32(stops)
    for v in line { f32(v) }
    u8(composite)
  }

  mutating func shadow(
    color: UInt32, background: UInt32 = 0, values: [Float] = [6, 4, 4, 0], radiusY: Float = 0
  ) {
    u8(UInt8(LDTXWebWidgetItemKindShadow.rawValue))
    itemGeometry(x: 8, y: 8, w: 60, h: 30)
    u32(color)
    u32(background)
    for v in values { f32(v) }
    f32(radiusY)
  }

  mutating func blurredBox(fill: UInt32, deviation: Float) {
    u8(UInt8(LDTXWebWidgetItemKindBlur.rawValue))
    itemGeometry(x: 8, y: 8, w: 40, h: 20)
    u32(fill)
    f32(deviation)
  }

  mutating func text(
    family: UInt32, fill: UInt32, line: UInt32, glyphs: [(Float, UInt8)], style: UInt8 = 0,
    marks: UInt8 = 0, letterSpacing: Float = 0, wordSpacing: Float = 0, blur: Float? = nil,
    stroke: Float? = nil
  ) {
    u8(UInt8(LDTXWebWidgetItemKindText.rawValue))
    itemGeometry(x: 1, y: 2, w: 30, h: 16)
    u32(family)
    f32(16)
    u16(700)
    u8(style)
    u8(marks)
    f32(letterSpacing)
    f32(wordSpacing)
    if let blur { f32(blur) }
    if let stroke { f32(stroke) }
    u32(fill)
    u32(line)
    u32(UInt32(glyphs.count))
    for (x, length) in glyphs {
      f32(x)
      u8(length)
    }
  }
}

/// A delta as capture.js writes it, for a list of `items` items and `frames` frames.
private func delta(
  items: UInt32, frames: UInt32, changedItems: [(UInt32, [Float], Float)],
  changedFrames: [(UInt32, [Float], Float)] = [], version: UInt32 = LDTX_WEB_WIDGET_WIRE_VERSION
) -> [UInt8] {
  var w = WireWriter()
  w.u32(LDTX_WEB_WIDGET_WIRE_DELTA_MAGIC)
  w.u32(version)
  w.u32(items)
  w.u32(frames)
  w.u32(UInt32(changedItems.count))
  w.u32(UInt32(changedFrames.count))
  for (index, m, opacity) in changedItems + changedFrames {
    w.u32(index)
    for v in m { w.f32(v) }
    w.f32(opacity)
  }
  return w.bytes
}

/// A list of two boxes and one frame.
private func twoBoxes() throws -> WebWidgetFrameCapture {
  var w = WireWriter()
  w.header(items: 2, glyphs: 0, frames: 1)
  w.geometry(x: 0, y: 0, w: 100, h: 100)
  w.u8(1)
  w.box(x: 3, y: 4, fill: 0)
  w.box(x: 5, y: 6, fill: 0)
  return try decode(w, ["red"])
}

private func decode(_ w: WireWriter, _ strings: [String]) throws -> WebWidgetFrameCapture {
  try WebWidgetFrameCapture(bytes: w.bytes[...], strings: strings)
}

@Suite struct WireTests {
  @Test func decodesItemsGlyphsAndFrames() throws {
    var w = WireWriter()
    w.header(items: 2, glyphs: 2, frames: 1, canvasColor: 0)
    w.geometry(m: [2, 0, 0, 2, 5, 6], x: 10, y: 20, w: 300, h: 200, opacity: 0.5)
    w.u8(1)
    w.box(x: 3, y: 4, fill: 0)
    w.text(family: 1, fill: 0, line: 2, glyphs: [(1, 1), (9, 2)])
    let strings = ["rgb(1, 2, 3)", "Helvetica", "a😀"]
    let capture = try decode(w, strings)

    #expect(capture.list.canvasColor == "rgb(1, 2, 3)")
    #expect(capture.list.items.count == 2)
    let box = capture.list.items[0]
    #expect(box.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue))
    #expect(box.x == 3 && box.y == 4 && box.radius == 4 && box.borderWidth == 1)
    #expect(capture.list.string(box.fill) == "rgb(1, 2, 3)")
    #expect(capture.list.string(box.border) == nil)
    let text = capture.list.items[1]
    #expect(text.fontWeight == 700 && text.glyphStart == 0 && text.glyphCount == 2)
    #expect(capture.list.string(text.source) == "a😀")
    #expect(capture.list.glyphs.map(\.x) == [1, 9])
    #expect(capture.frames.count == 1)
    #expect(capture.frames[0].visible == 1 && capture.frames[0].opacity == 0.5)
  }

  @Test func decodesPayloadPackedIntoUTF16() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.box(x: 7, y: 8, fill: 0)
    // An odd byte count is padded with one zero byte, as capture.js does.
    var padded = w.bytes
    w.u8(0)
    if padded.count % 2 == 1 { padded.append(0) }
    let units = stride(from: 0, to: padded.count, by: 2).map {
      UInt16(padded[$0]) | UInt16(padded[$0 + 1]) << 8
    }
    let payload = String(utf16CodeUnits: units, count: units.count)
    let capture = try WebWidgetFrameCapture(
      payload: payload, byteLength: w.bytes.count - 1, strings: ["red"])
    #expect(capture.list.items.first?.x == 7)
  }

  @Test func rejectsMalformedPayloads() throws {
    var valid = WireWriter()
    valid.header(items: 1, glyphs: 0, frames: 0)
    valid.box(x: 0, y: 0, fill: 0)
    #expect(throws: Never.self) { try decode(valid, ["red"]) }

    var magic = valid
    magic.bytes[0] ^= 0xff
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(magic, ["red"]) }

    var truncated = valid
    truncated.bytes.removeLast()
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(truncated, ["red"]) }

    var trailing = valid
    trailing.u8(0)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(trailing, ["red"]) }

    // String index 0 with an empty table.
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(valid, []) }

    var huge = WireWriter()
    huge.header(items: .max, glyphs: 0, frames: 0)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(huge, []) }

    var nan = WireWriter()
    nan.header(items: 1, glyphs: 0, frames: 0)
    nan.u8(0)
    nan.itemGeometry(x: .nan, y: 0, w: 1, h: 1)
    nan.u32(0)
    nan.f32(0)
    nan.f32(0)
    nan.u32(0)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(nan, ["red"]) }

    var kind = WireWriter()
    kind.header(items: 1, glyphs: 0, frames: 0)
    kind.u8(9)
    kind.itemGeometry(x: 0, y: 0, w: 1, h: 1)
    kind.u32(0)
    kind.f32(0)
    kind.f32(0)
    kind.u32(0)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(kind, ["red"]) }

    // Unknown flags and a clip of negative size.
    // Radii without a clip, a gradient both radial and conic, a clip of negative size and a negative radius.
    for (flags, clip) in [
      (UInt8(2), [Float]()), (192, []), (1, [0, 0, -1, 1]), (3, [0, 0, 1, 1, 0, 0, -1, 0]),
      (4, [0, -1, 0, 0]),
    ] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.u8(UInt8(LDTXWebWidgetItemKindBox.rawValue))
      bad.geometry(x: 0, y: 0, w: 1, h: 1)
      bad.u8(flags)
      for v in clip { bad.f32(v) }
      bad.u32(0)
      bad.f32(0)
      bad.f32(0)
      bad.f32(0)
      bad.u32(0)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["red"]) }
    }
  }

  @Test func decodesItemClips() throws {
    var w = WireWriter()
    w.header(items: 2, glyphs: 0, frames: 0)
    w.u8(UInt8(LDTXWebWidgetItemKindImage.rawValue))
    w.itemGeometry(x: 0, y: 0, w: 60, h: 40, clip: [8, 4.5, 40, 24], radii: [6, 0, 2.5, 0])
    w.u32(0)
    w.f32(0)
    w.u8(UInt8(LDTXWebWidgetItemKindBox.rawValue))
    w.itemGeometry(x: 3, y: 4, w: 10, h: 20, corners: [0, 12, 4, 8])
    w.u32(1)
    w.f32(12)
    w.f32(0)
    w.f32(0)
    w.u32(LDTX_WEB_WIDGET_NO_STRING)
    let capture = try decode(w, ["https://widget.invalid/a.png", "red"])
    let image = capture.list.items[0]
    let box = capture.list.items[1]
    #expect(
      image.hasClip == 1
        && [image.clip.0, image.clip.1, image.clip.2, image.clip.3] == [8, 4.5, 40, 24])
    #expect(
      [image.clipRadii.0, image.clipRadii.1, image.clipRadii.2, image.clipRadii.3] == [
        6, 0, 2.5, 0,
      ])
    #expect(box.hasClip == 0)
    #expect([box.radii.0, box.radii.1, box.radii.2, box.radii.3] == [0, 12, 4, 8])
  }

  @Test func decodesMiteredAndLayeredBorders() throws {
    var w = WireWriter()
    w.header(items: 3, glyphs: 0, frames: 0)
    for flags in [UInt8(8), 16, 0] {
      w.u8(UInt8(LDTXWebWidgetItemKindBox.rawValue))
      w.geometry(x: 0, y: 0, w: 60, h: 40)
      // Bit 3: a border painted as four mitered sides (H120); bit 4: a translucent border
      // painted in a layer over a background sent apart (H121).
      w.u8(flags)
      w.u32(0)
      w.f32(0)
      w.f32(0)
      w.f32(2)
      w.u32(0)
      // A mitered border's right, bottom and left colors (H140).
      if flags == 8 { for color: UInt32 in [1, 2, 0] { w.u32(color) } }
    }
    let capture = try decode(w, ["blue", "red", "green"])
    #expect(capture.list.items.map(\.mitered) == [1, 0, 0])
    #expect(capture.list.items.map(\.layered) == [0, 1, 0])
    let sides = capture.list.items[0].sideColors
    #expect([sides.0, sides.1, sides.2] == [1, 2, 0])
    let none = capture.list.items[1].sideColors
    #expect([none.0, none.1, none.2] == Array(repeating: LDTX_WEB_WIDGET_NO_STRING, count: 3))

    // A mitered border without its side colors, or with a missing one, is malformed.
    for sides: [UInt32] in [[], [1, 2, LDTX_WEB_WIDGET_NO_STRING]] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.u8(UInt8(LDTXWebWidgetItemKindBox.rawValue))
      bad.geometry(x: 0, y: 0, w: 60, h: 40)
      bad.u8(8)
      bad.u32(0)
      bad.f32(0)
      bad.f32(0)
      bad.f32(2)
      bad.u32(0)
      for color in sides { bad.u32(color) }
      #expect(throws: WebWidgetWireError.malformedPayload) {
        try decode(bad, ["blue", "red", "green"])
      }
    }
  }

  @Test func decodesGroups() throws {
    var w = WireWriter()
    w.header(items: 5, glyphs: 0, frames: 0)
    w.group(count: 4, opacity: 0.6)
    w.box(x: 1, y: 2, fill: 0)
    w.group(count: 2)
    w.box(x: 3, y: 4, fill: 0)
    w.box(x: 5, y: 6, fill: 0)
    let items = try decode(w, ["red"]).list.items
    #expect(items.map(\.kind) == [3, 0, 3, 0, 0])
    #expect(items[0].glyphCount == 4 && items[0].opacity == 0.6)
    #expect(items[2].glyphCount == 2 && items[2].opacity == 0.5)
  }

  @Test func decodesGradients() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.gradient(stops: 0, line: [40, 10, 0, 10.5])
    let capture = try decode(w, ["rgb(0, 0, 255) 0;rgb(255, 220, 0) 1"])
    let item = capture.list.items[0]
    #expect(item.kind == UInt8(LDTXWebWidgetItemKindGradient.rawValue))
    #expect(capture.list.string(item.source) == "rgb(0, 0, 255) 0;rgb(255, 220, 0) 1")
    #expect(
      [item.gradient.0, item.gradient.1, item.gradient.2, item.gradient.3] == [40, 10, 0, 10.5])
    #expect(item.blend == 0)
  }

  @Test func decodesTiledImages() throws {
    // Flag bit 5 on an image: its box filled in tiles, the first tile's rect following (H200).
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.u8(UInt8(LDTXWebWidgetItemKindImage.rawValue))
    w.itemGeometry(x: 0, y: 0, w: 60, h: 40, flags: 32)
    w.u32(0)
    w.f32(0)
    for v: Float in [0, 0, 20, 10] { w.f32(v) }
    let item = try decode(w, ["a.png"]).list.items[0]
    #expect(item.tiled == 1)
    #expect(
      [item.gradient.0, item.gradient.1, item.gradient.2, item.gradient.3] == [0, 0, 20, 10])
    // A tile of no size is rejected.
    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.u8(UInt8(LDTXWebWidgetItemKindImage.rawValue))
    bad.itemGeometry(x: 0, y: 0, w: 60, h: 40, flags: 32)
    bad.u32(0)
    bad.f32(0)
    for v: Float in [0, 0, 0, 10] { bad.f32(v) }
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["a.png"]) }
  }

  @Test func decodesSourceInGradients() throws {
    // A composite byte of 1 draws the gradient source in, into its group's layer (H196).
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.gradient(stops: 0, composite: 1)
    #expect(try decode(w, ["rgb(0, 0, 255) 0"]).list.items.map(\.blend) == [3])
    // 2 draws it destination in, as a mask (H199).
    var mask = WireWriter()
    mask.header(items: 1, glyphs: 0, frames: 0)
    mask.gradient(stops: 0, composite: 2)
    #expect(try decode(mask, ["rgb(0, 0, 255) 0"]).list.items.map(\.blend) == [4])
    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.gradient(stops: 0, composite: 3)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["rgb(0, 0, 255) 0"]) }
  }

  @Test func decodesTiledGradients() throws {
    var w = WireWriter()
    w.header(items: 4, glyphs: 0, frames: 0)
    // Bit 5: a gradient WebKit paints through a pattern of its box as a tile (H123); bit 6: a
    // radial gradient, its line its center and radii (H124); bit 7: a conic one, its line its
    // center and starting angle (H125).
    w.gradient(stops: 0, flags: 32)
    w.gradient(stops: 0)
    w.gradient(stops: 0, line: [20, 10, 30, 15], flags: 64)
    w.gradient(stops: 0, line: [20, 10, 0.5, 0], flags: 128)
    let capture = try decode(w, ["rgb(0, 0, 255) 0;rgb(255, 220, 0) 1"])
    #expect(capture.list.items.map(\.tiled) == [1, 0, 0, 0])
    #expect(capture.list.items.map(\.radial) == [0, 0, 1, 0])
    #expect(capture.list.items.map(\.conic) == [0, 0, 0, 1])
  }

  @Test func decodesMultipliedBoxes() throws {
    var w = WireWriter()
    w.header(items: 4, glyphs: 0, frames: 0)
    // Bit 6 marks a box that blends in the mode that follows it, multiplying (H150) or
    // screening (H177), and a gradient that is radial.
    w.box(x: 0, y: 0, fill: 0, flags: 64)
    w.box(x: 0, y: 0, fill: 0, flags: 64, blend: 2)
    w.box(x: 0, y: 0, fill: 0)
    w.gradient(stops: 1, line: [20, 10, 30, 15], flags: 64)
    let items = try decode(w, ["rgb(255, 0, 0)", "rgb(0, 0, 255) 0;rgb(255, 220, 0) 1"]).list.items
    #expect(items.map(\.blend) == [1, 2, 0, 0])
    #expect(items.map(\.radial) == [0, 0, 0, 1])
    // Any other mode is refused.
    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.box(x: 0, y: 0, fill: 0, flags: 64, blend: 3)
    #expect(throws: (any Error).self) { try decode(bad, ["rgb(255, 0, 0)"]) }
  }

  @Test func decodesDashedBorders() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // A rounded dashed border's color, radius and width (H208).
    w.u8(UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue))
    w.itemGeometry(x: 0, y: 0, w: 64, h: 30)
    w.u32(0)
    w.u32(1)
    w.f32(8)
    w.f32(2)
    w.u8(1)
    let capture = try decode(w, ["blue", "rgb(240, 240, 200)"])
    let border = capture.list.items[0]
    #expect(capture.list.string(border.border) == "rgb(240, 240, 200)")
    #expect(border.kind == UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue))
    #expect(border.radius == 8 && border.borderWidth == 2 && border.dotted == 1)

    // A radius no wider than the border, no border, or another style is malformed.
    for (radius, width, style): (Float, Float, UInt8) in [(2, 2, 0), (8, 0, 0), (8, 2, 2)] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.u8(UInt8(LDTXWebWidgetItemKindDashedBorder.rawValue))
      bad.itemGeometry(x: 0, y: 0, w: 64, h: 30)
      bad.u32(0)
      bad.u32(LDTX_WEB_WIDGET_NO_STRING)
      bad.f32(radius)
      bad.f32(width)
      bad.u8(style)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["blue"]) }
    }
  }

  @Test func decodesRings() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // A rounded border's color, background and side widths, kept in the shadow (H217).
    w.u8(UInt8(LDTXWebWidgetItemKindRing.rawValue))
    w.itemGeometry(x: 0, y: 0, w: 64, h: 30)
    w.u32(0)
    w.u32(1)
    for width: Float in [0, 0, 0, 4] { w.f32(width) }
    let capture = try decode(w, ["red", "rgb(240, 240, 240)"])
    let ring = capture.list.items[0]
    #expect(ring.kind == UInt8(LDTXWebWidgetItemKindRing.rawValue))
    #expect(capture.list.string(ring.fill) == "red")
    #expect(capture.list.string(ring.border) == "rgb(240, 240, 240)")
    #expect([ring.shadow.0, ring.shadow.1, ring.shadow.2, ring.shadow.3] == [0, 0, 0, 4])

    // A negative width or no color is malformed.
    for (fill, width): (UInt32, Float) in [(0, -1), (LDTX_WEB_WIDGET_NO_STRING, 4)] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.u8(UInt8(LDTXWebWidgetItemKindRing.rawValue))
      bad.itemGeometry(x: 0, y: 0, w: 64, h: 30)
      bad.u32(fill)
      bad.u32(LDTX_WEB_WIDGET_NO_STRING)
      for side: Float in [0, 0, 0, width] { bad.f32(side) }
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["red"]) }
    }
  }

  @Test func decodesPaths() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // A polygon's fill and vertices (H207).
    w.u8(UInt8(LDTXWebWidgetItemKindPath.rawValue))
    w.itemGeometry(x: 0, y: 0, w: 60, h: 30)
    w.u32(0)
    w.u32(1)
    let capture = try decode(w, ["red", "0 0 60 15 0 30"])
    let path = capture.list.items[0]
    #expect(path.kind == UInt8(LDTXWebWidgetItemKindPath.rawValue))
    #expect(capture.list.string(path.fill) == "red")
    #expect(capture.list.string(path.source) == "0 0 60 15 0 30")

    // A path without its vertices is malformed.
    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.u8(UInt8(LDTXWebWidgetItemKindPath.rawValue))
    bad.itemGeometry(x: 0, y: 0, w: 60, h: 30)
    bad.u32(0)
    bad.u32(LDTX_WEB_WIDGET_NO_STRING)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["red"]) }
  }

  @Test func decodesEllipticalCorners() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // Every corner's vertical radius beside the horizontal one (H206).
    w.box(x: 0, y: 0, fill: 0, radiusY: 1.5)
    let box = try decode(w, ["red"]).list.items[0]
    #expect(box.radius == 4 && box.radiusY == 1.5)

    // A negative vertical radius is malformed.
    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.box(x: 0, y: 0, fill: 0, radiusY: -1)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["red"]) }
  }

  @Test func decodesBoxesSkippingInk() throws {
    var w = WireWriter()
    w.header(items: 2, glyphs: 0, frames: 0)
    // Bit 5 marks a box that is an underline skipping the next text item's ink (H156).
    w.box(x: 0, y: 0, fill: 0, flags: 32)
    w.box(x: 0, y: 0, fill: 0)
    let items = try decode(w, ["rgb(255, 0, 0)"]).list.items
    #expect(items.map(\.skipsInk) == [1, 0])
    #expect(items.map(\.tiled) == [0, 0])
  }

  @Test func decodesWaves() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // A wavy underline's color, step and control points' distance (H155).
    w.u8(UInt8(LDTXWebWidgetItemKindWave.rawValue))
    w.itemGeometry(x: 0, y: 20, w: 100, h: 1.5)
    w.u32(0)
    w.f32(4.5)
    w.f32(1.875)
    let items = try decode(w, ["rgb(200, 0, 0)"]).list.items
    #expect(items.map(\.kind) == [UInt8(LDTXWebWidgetItemKindWave.rawValue)])
    #expect(items[0].fill == 0 && items[0].shadow.0 == 4.5 && items[0].shadow.1 == 1.875)

    for (step, amplitude): (Float, Float) in [(0, 1), (4, -1), (.nan, 1), (4, 1001)] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.u8(UInt8(LDTXWebWidgetItemKindWave.rawValue))
      bad.itemGeometry(x: 0, y: 20, w: 100, h: 1.5)
      bad.u32(0)
      bad.f32(step)
      bad.f32(amplitude)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["x"]) }
    }
  }

  @Test func decodesEllipticalShadows() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    // A shadow's vertical corner radius (H212).
    w.shadow(color: 0, radiusY: 12)
    #expect(try decode(w, ["black"]).list.items[0].radiusY == 12)

    var bad = WireWriter()
    bad.header(items: 1, glyphs: 0, frames: 0)
    bad.shadow(color: 0, radiusY: -1)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["black"]) }
  }

  @Test func decodesInsetShadows() throws {
    var w = WireWriter()
    w.header(items: 2, glyphs: 0, frames: 0)
    // Bit 6 marks a shadow that is inset inside its box (H152).
    for flags: UInt8 in [64, 0] {
      w.u8(UInt8(LDTXWebWidgetItemKindShadow.rawValue))
      w.itemGeometry(x: 0, y: 0, w: 10, h: 20, flags: flags)
      w.u32(0)
      w.u32(1)
      for v: Float in [6, 1, 2, 3] { w.f32(v) }
      w.f32(0)
    }
    let items = try decode(w, ["rgb(0, 0, 160)", "rgb(255, 255, 200)"]).list.items
    #expect(items.map(\.inner) == [1, 0])
    #expect(items.map(\.radial) == [0, 0])
    #expect(items.map(\.blend) == [0, 0])
  }

  @Test func rejectsGradientsWithoutStopsOrALine() throws {
    var missing = WireWriter()
    missing.header(items: 1, glyphs: 0, frames: 0)
    missing.gradient(stops: LDTX_WEB_WIDGET_NO_STRING)
    #expect(throws: WebWidgetWireError.self) { try decode(missing, ["red 0;blue 1"]) }
    var infinite = WireWriter()
    infinite.header(items: 1, glyphs: 0, frames: 0)
    infinite.gradient(stops: 0, line: [0, 0, .infinity, 0])
    #expect(throws: WebWidgetWireError.self) { try decode(infinite, ["red 0;blue 1"]) }
    var short = WireWriter()
    short.header(items: 1, glyphs: 0, frames: 0)
    short.gradient(stops: 0, line: [0, 0, 1])
    #expect(throws: WebWidgetWireError.self) { try decode(short, ["red 0;blue 1"]) }
  }

  @Test func decodesShadows() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.shadow(color: 0, background: 1, values: [6, -3, 5, 2.5])
    let capture = try decode(w, ["rgba(0, 0, 0, 0.5)", "rgb(0, 0, 255)"])
    let item = capture.list.items[0]
    #expect(item.kind == UInt8(LDTXWebWidgetItemKindShadow.rawValue))
    #expect(capture.list.string(item.fill) == "rgba(0, 0, 0, 0.5)")
    #expect(capture.list.string(item.border) == "rgb(0, 0, 255)")
    #expect([item.shadow.0, item.shadow.1, item.shadow.2, item.shadow.3] == [6, -3, 5, 2.5])
  }

  @Test func rejectsShadowsWithoutColorsOrWithANegativeBlur() throws {
    var missing = WireWriter()
    missing.header(items: 1, glyphs: 0, frames: 0)
    missing.shadow(color: LDTX_WEB_WIDGET_NO_STRING)
    #expect(throws: WebWidgetWireError.self) { try decode(missing, ["red"]) }
    var background = WireWriter()
    background.header(items: 1, glyphs: 0, frames: 0)
    background.shadow(color: 0, background: LDTX_WEB_WIDGET_NO_STRING)
    #expect(throws: WebWidgetWireError.self) { try decode(background, ["red"]) }
    var negative = WireWriter()
    negative.header(items: 1, glyphs: 0, frames: 0)
    negative.shadow(color: 0, values: [-1, 0, 0, 0])
    #expect(throws: WebWidgetWireError.self) { try decode(negative, ["red"]) }
  }

  @Test func decodesBlurredBoxes() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.blurredBox(fill: 0, deviation: 2.5)
    let capture = try decode(w, ["rgb(0, 0, 255)"])
    let item = capture.list.items[0]
    #expect(item.kind == UInt8(LDTXWebWidgetItemKindBlur.rawValue))
    #expect(capture.list.string(item.fill) == "rgb(0, 0, 255)")
    #expect(item.shadow.0 == 2.5)

    for (fill, deviation) in [
      (LDTX_WEB_WIDGET_NO_STRING, 2.5), (0, 0), (0, -1), (0, .nan), (0, 1001),
    ] as [(UInt32, Float)] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.blurredBox(fill: fill, deviation: deviation)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["red"]) }
    }
  }

  @Test func rejectsGroupsPastTheListOrTheirGroup() throws {
    // A group longer than the items after it.
    var past = WireWriter()
    past.header(items: 2, glyphs: 0, frames: 0)
    past.group(count: 2)
    past.box(x: 0, y: 0, fill: 0)
    #expect(throws: WebWidgetWireError.self) { try decode(past, ["red"]) }
    // A nested group ending after the group holding it.
    var crossing = WireWriter()
    crossing.header(items: 4, glyphs: 0, frames: 0)
    crossing.group(count: 2)
    crossing.box(x: 0, y: 0, fill: 0)
    crossing.group(count: 1)
    crossing.box(x: 0, y: 0, fill: 0)
    #expect(throws: WebWidgetWireError.self) { try decode(crossing, ["red"]) }
  }

  @Test func embeddingMultipliesOnlyTheOpacityOutsideGroups() throws {
    var child = WireWriter()
    child.header(items: 4, glyphs: 0, frames: 0)
    child.group(count: 2, opacity: 0.5)
    child.box(x: 0, y: 0, fill: 0)
    child.box(x: 0, y: 0, fill: 0)
    child.box(x: 0, y: 0, fill: 0)
    let childList = try decode(child, ["red"]).list
    var embedding = LDTXWebWidgetFrameEmbedding()
    embedding.m = (1, 0, 0, 1, 0, 0)
    embedding.w = 100
    embedding.h = 50
    embedding.opacity = 0.5
    embedding.visible = 1
    var list = WebWidgetDisplayList()
    list.embed(childList, at: embedding)
    #expect(list.items.map(\.opacity) == [0.25, 1, 1, 0.5])
  }

  @Test func appliesDeltasToMapsAndOpacity() throws {
    var capture = try twoBoxes()
    let bytes = delta(
      items: 2, frames: 1, changedItems: [(1, [0, 1, -1, 0, 7, 8], 0.25)],
      changedFrames: [(0, [2, 0, 0, 2, 0, 0], 0.5)])
    #expect(WebWidgetFrameCapture.isDelta(bytes[...]))
    try capture.apply(delta: bytes[...])
    let (first, second) = (capture.list.items[0], capture.list.items[1])
    #expect([first.m.0, first.m.3, first.m.4] == [1, 1, 0] && first.opacity == 1)
    #expect([second.m.0, second.m.1, second.m.2, second.m.4, second.m.5] == [0, 1, -1, 7, 8])
    #expect(second.opacity == 0.25 && second.x == 5 && second.y == 6)
    #expect(capture.frames[0].m.0 == 2 && capture.frames[0].opacity == 0.5)
  }

  @Test func rejectsMalformedDeltasWithoutChangingTheList() throws {
    let identity: [Float] = [1, 0, 0, 1, 0, 0]
    let moved: [Float] = [1, 0, 0, 1, 9, 9]
    var truncated = delta(items: 2, frames: 1, changedItems: [(0, moved, 1)])
    truncated.removeLast()
    var extra = delta(items: 2, frames: 1, changedItems: [(0, moved, 1)])
    extra.append(0)
    let cases: [[UInt8]] = [
      // A later entry is out of range, so the valid first entry must not be applied either.
      delta(items: 2, frames: 1, changedItems: [(0, moved, 1), (2, identity, 1)]),
      delta(items: 2, frames: 1, changedItems: [(0, moved, 1)], changedFrames: [(1, identity, 1)]),
      delta(items: 2, frames: 1, changedItems: [(0, moved, .nan)]),
      delta(items: 2, frames: 1, changedItems: [(0, [1, 0, 0, 1, .infinity, 0], 1)]),
      delta(items: 3, frames: 1, changedItems: [(0, moved, 1)]),
      delta(items: 2, frames: 0, changedItems: [(0, moved, 1)]),
      delta(items: 2, frames: 1, changedItems: [(0, moved, 1)], version: 1),
      truncated, extra, [],
    ]
    for bytes in cases {
      var capture = try twoBoxes()
      #expect(throws: WebWidgetWireError.malformedPayload) { try capture.apply(delta: bytes[...]) }
      #expect(capture.list.items.allSatisfy { $0.m.4 == 0 && $0.opacity == 1 })
      #expect(capture.frames[0].opacity == 1)
    }
  }

  @Test func decodesTextStyleBits() throws {
    var w = WireWriter()
    w.header(items: 7, glyphs: 0, frames: 0)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 1)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 2)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 3, letterSpacing: -1.5, wordSpacing: 4)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 10)
    // Bit 4 strokes the line by the width that follows, bit 5 fills it without smoothing (H153).
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 18, stroke: 0.5)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 34)
    // Bit 6 sets an upright cluster of vertical text (H187).
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 66)
    let items = try decode(w, ["x"]).list.items
    #expect(items.map(\.italic) == [1, 0, 1, 0, 0, 0, 0])
    #expect(items.map(\.typeset) == [0, 1, 1, 1, 1, 1, 1])
    #expect(items.map(\.tabular) == [0, 0, 0, 1, 0, 0, 0])
    #expect(items.map(\.shadow.1) == [0, 0, 0, 0, 0.5, 0, 0])
    #expect(items.map(\.unsmoothed) == [0, 0, 0, 0, 0, 1, 0])
    #expect(items.map(\.upright) == [0, 0, 0, 0, 0, 0, 1])
    #expect(items.map(\.letterSpacing) == [0, 0, -1.5, 0, 0, 0, 0])
    #expect(items.map(\.wordSpacing) == [0, 0, 4, 0, 0, 0, 0])

    for stroke: Float in [0, -1, .nan, 1001] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.text(family: 0, fill: 0, line: 0, glyphs: [], style: 16, stroke: stroke)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["x"]) }
    }

    // Bit 7 sets small capitals (H189); every style byte is now defined.
    var small = WireWriter()
    small.header(items: 1, glyphs: 0, frames: 0)
    small.text(family: 0, fill: 0, line: 0, glyphs: [], style: 130)
    let smallItems = try decode(small, ["x"]).list.items
    #expect(smallItems.map(\.smallCaps) == [1])
    #expect(smallItems.map(\.upright) == [0])

    // A marks byte of 1 makes an emphasis mark (H195); others are rejected.
    var mark = WireWriter()
    mark.header(items: 1, glyphs: 0, frames: 0)
    mark.text(family: 0, fill: 0, line: 0, glyphs: [], marks: 1)
    #expect(try decode(mark, ["x"]).list.items.map(\.emphasis) == [1])
    var badMark = WireWriter()
    badMark.header(items: 1, glyphs: 0, frames: 0)
    badMark.text(family: 0, fill: 0, line: 0, glyphs: [], marks: 2)
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(badMark, ["x"]) }
  }

  @Test func decodesTextShadowBlur() throws {
    var w = WireWriter()
    w.header(items: 2, glyphs: 0, frames: 0)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 4, wordSpacing: 2, blur: 3.5)
    w.text(family: 0, fill: 0, line: 0, glyphs: [], style: 0)
    let items = try decode(w, ["x"]).list.items
    #expect(items.map(\.shadow.0) == [3.5, 0])
    #expect(items.map(\.wordSpacing) == [2, 0])
    #expect(items[0].fill == 0 && items[0].source == 0)

    for blur: Float in [0, -1, .nan, 1001] {
      var bad = WireWriter()
      bad.header(items: 1, glyphs: 0, frames: 0)
      bad.text(family: 0, fill: 0, line: 0, glyphs: [], style: 4, blur: blur)
      #expect(throws: WebWidgetWireError.malformedPayload) { try decode(bad, ["x"]) }
    }
  }

  @Test func defaultLimits() {
    let limits = WebWidgetCaptureLimits()
    #expect(limits.maximumItemCount == 20_000)
    #expect(limits.maximumGlyphCount == 200_000)
    #expect(limits.maximumStringTableByteCount == 8 * 1024 * 1024)
  }

  @Test func rejectsHeaderCountsOverTheLimitsBeforeDecoding() throws {
    // The items are not decodable (unknown kind), so only a check of the header counts made
    // before decoding can report captureTooLarge instead of malformedPayload.
    var items = WireWriter()
    items.header(items: 3, glyphs: 0, frames: 0)
    for _ in 0..<3 { items.bytes += [UInt8](repeating: 0xff, count: 46) }
    var limits = WebWidgetCaptureLimits(maximumItemCount: 2)
    #expect(throws: WebWidgetError.captureTooLarge) {
      try WebWidgetFrameCapture(bytes: items.bytes[...], strings: [], limits: limits)
    }
    limits.maximumItemCount = 3
    #expect(throws: WebWidgetWireError.malformedPayload) {
      try WebWidgetFrameCapture(bytes: items.bytes[...], strings: [], limits: limits)
    }

    var glyphs = WireWriter()
    glyphs.header(items: 0, glyphs: 3, frames: 0)
    glyphs.bytes += [UInt8](repeating: 0xff, count: 15)
    #expect(throws: WebWidgetError.captureTooLarge) {
      try WebWidgetFrameCapture(
        bytes: glyphs.bytes[...], strings: [], limits: .init(maximumGlyphCount: 2))
    }
  }

  @Test func countsTheStringTableInUTF16Bytes() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 0, frames: 0)
    w.box(x: 0, y: 0, fill: 0)
    // "a😀" is three UTF-16 code units: six bytes.
    let strings = ["red", "a😀"]
    let atLimit = WebWidgetCaptureLimits(maximumStringTableByteCount: 12)
    let capture = try WebWidgetFrameCapture(bytes: w.bytes[...], strings: strings, limits: atLimit)
    #expect(capture.list.stringTableByteCount == 12)
    #expect(throws: WebWidgetError.captureTooLarge) {
      try WebWidgetFrameCapture(
        bytes: w.bytes[...], strings: strings, limits: .init(maximumStringTableByteCount: 11))
    }
    // The packed payload path rejects the table before copying the payload.
    #expect(throws: WebWidgetError.captureTooLarge) {
      try WebWidgetFrameCapture(
        payload: "", byteLength: 0, strings: strings,
        limits: .init(maximumStringTableByteCount: 11))
    }
  }

  @Test func checksTheMergedListAgainstTheLimits() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 1, frames: 0)
    w.text(family: 0, fill: 0, line: 0, glyphs: [(0, 1)])
    let limits = WebWidgetCaptureLimits(
      maximumItemCount: 1, maximumGlyphCount: 1, maximumStringTableByteCount: 2)
    var list = try WebWidgetFrameCapture(bytes: w.bytes[...], strings: ["x"], limits: limits).list
    #expect(throws: Never.self) { try list.check(limits) }
    var embedding = LDTXWebWidgetFrameEmbedding()
    embedding.m = (1, 0, 0, 1, 0, 0)
    embedding.visible = 1
    list.embed(list, at: embedding)
    #expect(list.stringTableByteCount == 4)
    #expect(throws: WebWidgetError.captureTooLarge) { try list.check(limits) }
  }

  @Test func rejectsGlyphCountsThatDisagreeWithHeader() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 3, frames: 0)
    w.text(family: 0, fill: 0, line: 0, glyphs: [(0, 1), (1, 1)])
    w.f32(0)
    w.u8(0)  // room for the third glyph the header claims
    #expect(throws: WebWidgetWireError.malformedPayload) { try decode(w, ["ab"]) }
  }

  @Test func rejectsGlyphsLongerThanTheirLine() throws {
    var w = WireWriter()
    w.header(items: 1, glyphs: 2, frames: 0)
    w.text(family: 0, fill: 0, line: 0, glyphs: [(0, 1), (1, 2)])
    #expect(throws: WebWidgetWireError.glyphsExceedLine(item: 0)) { try decode(w, ["ab"]) }
  }

  @Test func embedsChildFrameInParentSpace() throws {
    var parent = WireWriter()
    parent.header(items: 1, glyphs: 0, frames: 0)
    parent.box(x: 0, y: 0, fill: 0)
    var list = try decode(parent, ["red"]).list

    var child = WireWriter()
    child.header(items: 2, glyphs: 1, frames: 0)
    child.box(x: 3, y: 4, fill: 0)
    child.text(family: 1, fill: 0, line: 1, glyphs: [(2, 1)])
    let childList = try decode(child, ["blue", "x"]).list

    var embedding = LDTXWebWidgetFrameEmbedding()
    embedding.m = (2, 0, 0, 2, 10, 20)
    embedding.x = 5
    embedding.y = 6
    embedding.w = 100
    embedding.h = 50
    embedding.opacity = 0.5
    embedding.visible = 1
    list.embed(childList, at: embedding)

    #expect(list.items.count == 3)
    #expect(list.strings == ["red", "blue", "x"])
    let box = list.items[1]
    // Child space → parent: translate by the content box, then the parent's transform.
    #expect([box.m.0, box.m.1, box.m.2, box.m.3, box.m.4, box.m.5] == [2, 0, 0, 2, 20, 32])
    #expect(box.opacity == 0.5)
    #expect(box.hasClip == 1)
    #expect([box.clip.0, box.clip.1, box.clip.2, box.clip.3] == [20, 32, 200, 100])
    #expect(list.string(box.fill) == "blue")
    let text = list.items[2]
    #expect(list.string(text.source) == "x" && list.string(text.fontFamily) == "x")
    #expect(text.glyphStart == 0 && list.glyphs.count == 1)
    #expect(list.items[0].hasClip == 0)
  }

  @Test func nestedClipsIntersect() throws {
    var child = WireWriter()
    child.header(items: 1, glyphs: 0, frames: 0)
    child.box(x: 0, y: 0, fill: 0)
    var inner = try decode(child, ["red"]).list
    var e = LDTXWebWidgetFrameEmbedding()
    e.m = (1, 0, 0, 1, 0, 0)
    e.x = 10
    e.y = 10
    e.w = 50
    e.h = 50
    e.opacity = 1
    e.visible = 1
    var outer = WebWidgetDisplayList()
    outer.embed(inner, at: e)
    inner = outer
    var top = WebWidgetDisplayList()
    var e2 = e
    e2.x = 30
    e2.y = 0
    e2.w = 40
    e2.h = 40
    top.embed(inner, at: e2)
    let clip = top.items[0].clip
    // Inner clip (10, 10, 50, 50) moves to (40, 10, 50, 50); the outer box is (30, 0, 40, 40).
    #expect([clip.0, clip.1, clip.2, clip.3] == [40, 10, 30, 30])
  }
}
