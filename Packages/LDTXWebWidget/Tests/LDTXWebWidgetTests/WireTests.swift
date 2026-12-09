// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWebWidget
import LDTXWebWidgetWire
import Testing

/// `bytes` as capture.js sends them: two bytes per UTF-16 code unit.
private func payload(_ bytes: [UInt8]) -> String {
  let units = stride(from: 0, to: bytes.count, by: 2).map {
    UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
  }
  return String(utf16CodeUnits: units, count: units.count)
}

private func place(_ placement: UInt32, _ x: Float, _ y: Float, _ w: Float, _ h: Float)
  -> LDTXWebWidgetPlace
{
  LDTXWebWidgetPlace(placement: placement, x: x, y: y, w: w, h: h)
}

private func run(_ tag: LDTXWebWidgetTag, _ first: UInt32, _ count: UInt32 = 1) -> [UInt8] {
  bytes(
    LDTXWebWidgetRun(
      op: UInt8(LDTXWebWidgetOrderDraw.rawValue), tag: UInt8(tag.rawValue), composite: 0,
      reserved: 0, first: first, count: count))
}

/// The floats of a C array imported as a tuple.
private func floats<T>(_ tuple: T) -> [Float] {
  Mirror(reflecting: tuple).children.map { $0.value as! Float }
}

private let red: UInt32 = 0xFF00_00FF
private let blue: UInt32 = 0x80FF_0000

/// A list of every type LDTX draws, in an order that is not the tables' order: a text line in
/// a translated placement, a fill, an iframe, a bordered box under a clipped placement and an
/// image. Strings: 0 the family, 1 the line, 2 the image.
private var everyType: Message {
  var radii = LDTXWebWidgetRadii()
  radii.r = (4, 5, 6, 7, 8, 9, 10, 11)
  var font = LDTXWebWidgetFont()
  font.family = 0
  font.size = 16
  font.weight = 700
  font.style = UInt8(LDTXWebWidgetFontItalic)
  var line = LDTXWebWidgetTextLine()
  line.place = place(1, 2, 3, 40, 20)
  line.font = 1
  line.color = blue
  line.text = 1
  line.glyphFirst = 1
  line.glyphCount = 2
  line.letterSpacing = 1.5
  line.mode = UInt8(LDTXWebWidgetTextTypeset)
  var border = LDTXWebWidgetBorder()
  border.place = place(2, 0, 0, 30, 30)
  border.radii = 1
  border.width = 2
  border.color = red
  border.background = blue
  var image = LDTXWebWidgetImage()
  image.place = place(0, 5, 5, 10, 10)
  image.source = 2
  image.radii = 1
  var frame = LDTXWebWidgetFrameEmbed()
  frame.place = place(0, 100, 0, 50, 50)
  frame.frame = 1
  frame.visible = 1
  var clip = LDTXWebWidgetClip()
  clip.x = 1
  clip.y = 2
  clip.w = 3
  clip.h = 4
  clip.transform = 1 << LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT | 1
  return Message(
    canvasColor: red, frameCount: 2,
    sections: [
      Section(
        tag: LDTXWebWidgetTagTranslate, records: [bytes(LDTXWebWidgetTranslate(tx: 10, ty: 20))]),
      Section(
        tag: LDTXWebWidgetTagAffine,
        records: [bytes(LDTXWebWidgetAffine(a: 0, b: 1, c: -1, d: 0, e: 0, f: 0))]),
      Section(tag: LDTXWebWidgetTagClip, records: [bytes(clip)]),
      Section(tag: LDTXWebWidgetTagRadii, records: [bytes(radii)]),
      Section(
        tag: LDTXWebWidgetTagPlacement,
        records: [
          bytes(LDTXWebWidgetPlacement(transform: 1, clip: 0, opacity: 0.5)),
          bytes(LDTXWebWidgetPlacement(transform: 0, clip: 1, opacity: 1)),
        ]),
      Section(tag: LDTXWebWidgetTagFont, records: [bytes(font)]),
      Section(
        tag: LDTXWebWidgetTagGlyphs,
        records: [
          bytes(LDTXWebWidgetGlyph(x: 2, length: 1, reserved: (0, 0, 0))),
          bytes(LDTXWebWidgetGlyph(x: 9, length: 2, reserved: (0, 0, 0))),
        ]),
      Section(
        tag: LDTXWebWidgetTagFill,
        records: [bytes(LDTXWebWidgetFill(place: place(0, 1, 2, 3, 4), color: red, radii: 0))]),
      Section(tag: LDTXWebWidgetTagBorder, records: [bytes(border)]),
      Section(tag: LDTXWebWidgetTagImage, records: [bytes(image)]),
      Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)]),
      Section(tag: LDTXWebWidgetTagFrameEmbed, records: [bytes(frame)]),
      Section(
        tag: LDTXWebWidgetTagOrder,
        records: [
          run(LDTXWebWidgetTagTextLine, 1), run(LDTXWebWidgetTagFill, 1),
          run(LDTXWebWidgetTagFrameEmbed, 1), run(LDTXWebWidgetTagBorder, 1),
          run(LDTXWebWidgetTagImage, 1),
        ]),
    ])
}

private let everyTypeStrings = ["Helvetica", "abc", "https://example.com/a.png"]

/// Records that LDTX paints, in an order that is not the tables': a polygon, a gradient, a side
/// border and a shadow, and an iframe after them.
private var paintTypes: Message {
  var radii = LDTXWebWidgetRadii()
  radii.r = (4, 4, 4, 4, 4, 4, 4, 4)
  var gradient = LDTXWebWidgetGradient()
  gradient.place = place(0, 10, 20, 40, 30)
  gradient.geometry = (10, 20, 50, 20)
  gradient.stopFirst = 1
  gradient.stopCount = 2
  gradient.shape = UInt8(LDTXWebWidgetGradientLinear.rawValue)
  var polygon = LDTXWebWidgetPolygon()
  polygon.place = place(0, 5, 5, 10, 10)
  polygon.color = red
  polygon.pointFirst = 1
  polygon.pointCount = 3
  var side = LDTXWebWidgetSideBorder()
  side.place = place(0, 0, 0, 30, 30)
  side.radii = 1
  side.widths = (1, 2, 3, 4)
  side.colors = (red, blue, red, blue)
  var shadow = LDTXWebWidgetShadow()
  shadow.place = place(0, 0, 0, 30, 30)
  shadow.color = blue
  shadow.blur = 4
  shadow.dx = 1
  shadow.dy = 2
  shadow.spread = 3
  var frame = LDTXWebWidgetFrameEmbed()
  frame.place = place(0, 100, 0, 50, 50)
  frame.visible = 1
  return Message(
    frameCount: 1,
    sections: [
      Section(tag: LDTXWebWidgetTagRadii, records: [bytes(radii)]),
      Section(
        tag: LDTXWebWidgetTagStops,
        records: [
          bytes(LDTXWebWidgetStop(color: red, offset: 0)),
          bytes(LDTXWebWidgetStop(color: blue, offset: 1)),
        ]),
      Section(
        tag: LDTXWebWidgetTagPoints,
        records: [
          bytes(LDTXWebWidgetPoint(x: 5, y: 5)), bytes(LDTXWebWidgetPoint(x: 15, y: 5)),
          bytes(LDTXWebWidgetPoint(x: 5, y: 15)),
        ]),
      Section(tag: LDTXWebWidgetTagSideBorder, records: [bytes(side)]),
      Section(tag: LDTXWebWidgetTagGradient, records: [bytes(gradient)]),
      Section(tag: LDTXWebWidgetTagShadow, records: [bytes(shadow)]),
      Section(tag: LDTXWebWidgetTagPolygon, records: [bytes(polygon)]),
      Section(tag: LDTXWebWidgetTagFrameEmbed, records: [bytes(frame)]),
      Section(
        tag: LDTXWebWidgetTagOrder,
        records: [
          run(LDTXWebWidgetTagPolygon, 1), run(LDTXWebWidgetTagGradient, 1),
          run(LDTXWebWidgetTagSideBorder, 1), run(LDTXWebWidgetTagShadow, 1),
          run(LDTXWebWidgetTagFrameEmbed, 1),
        ]),
    ])
}

/// Text records that LDTX paints, in paint order: a blurred text shadow of a typeset line, an
/// underline that skips the ink of a stroked line, the line and an emphasis mark. Strings: 0 the
/// family, 1 the line, 2 the mark, 3 its cluster.
private var textTypes: Message {
  var font = LDTXWebWidgetFont()
  font.family = 0
  font.size = 16
  font.weight = 400
  var markFont = font
  markFont.size = 8
  var line = LDTXWebWidgetTextLine()
  line.place = place(0, 10, 20, 30, 24)
  line.font = 1
  line.color = red
  line.text = 1
  line.glyphFirst = 1
  line.glyphCount = 2
  line.strokeOrBlur = 2
  var shadow = line
  shadow.place = place(0, 13, 22, 30, 24)
  shadow.color = blue
  shadow.strokeOrBlur = 4
  shadow.mode = UInt8(LDTXWebWidgetTextTypeset)
  var mark = LDTXWebWidgetEmphasisMark()
  mark.place = place(0, 12, 10, 8, 10)
  mark.font = 2
  mark.color = blue
  mark.mark = 2
  mark.cluster = 3
  let underline = LDTXWebWidgetInkSkippingLine(
    place: place(0, 10, 40, 30, 2), color: blue, textLine: 1)
  return Message(
    frameCount: 0,
    sections: [
      Section(tag: LDTXWebWidgetTagFont, records: [bytes(font), bytes(markFont)]),
      Section(
        tag: LDTXWebWidgetTagGlyphs,
        records: [
          bytes(LDTXWebWidgetGlyph(x: 12, length: 1, reserved: (0, 0, 0))),
          bytes(LDTXWebWidgetGlyph(x: 20, length: 1, reserved: (0, 0, 0))),
        ]),
      Section(tag: LDTXWebWidgetTagInkSkippingLine, records: [bytes(underline)]),
      Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)]),
      Section(tag: LDTXWebWidgetTagTextShadow, records: [bytes(shadow)]),
      Section(tag: LDTXWebWidgetTagEmphasisMark, records: [bytes(mark)]),
      Section(
        tag: LDTXWebWidgetTagOrder,
        records: [
          run(LDTXWebWidgetTagTextShadow, 1), run(LDTXWebWidgetTagInkSkippingLine, 1),
          run(LDTXWebWidgetTagTextLine, 1), run(LDTXWebWidgetTagEmphasisMark, 1),
        ]),
    ])
}

@Suite struct WireTests {
  @Test func resolvesEveryTypeInItsOrder() throws {
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(everyType.bytes), strings: everyTypeStrings)
    let list = capture.list
    #expect(list.canvasColor == red)
    #expect(capture.frameCount == 2)
    #expect(capture.visibleFrames == [1])
    let kinds: [LDTXWebWidgetItemKind] = [
      LDTXWebWidgetItemKindText, LDTXWebWidgetItemKindBox, LDTXWebWidgetItemKindFrame,
      LDTXWebWidgetItemKindBox, LDTXWebWidgetItemKindImage,
    ]
    #expect(list.items.map(\.kind) == kinds.map { UInt8($0.rawValue) })

    let text = list.items[0]
    #expect([text.m.0, text.m.1, text.m.2, text.m.3, text.m.4, text.m.5] == [1, 0, 0, 1, 10, 20])
    #expect(text.opacity == 0.5 && text.fill == blue && text.fontSize == 16)
    #expect(text.fontWeight == 700 && text.italic != 0 && text.typeset != 0)
    #expect(text.letterSpacing == 1.5 && list.string(text.source) == "abc")
    #expect(list.string(text.fontFamily) == "Helvetica")
    #expect(
      list.glyphs[Int(text.glyphStart)..<Int(text.glyphStart + text.glyphCount)].map(\.x) == [2, 9])

    let fill = list.items[1]
    #expect(
      fill.fill == red && fill.border == 0 && floats(fill.radii) == [0, 0, 0, 0, 0, 0, 0, 0]
        && fill.hasClip == 0)
    #expect([fill.x, fill.y, fill.w, fill.h] == [1, 2, 3, 4] && fill.opacity == 1)

    let frame = list.items[2]
    #expect(frame.source == 1 && frame.visible != 0 && frame.x == 100)

    // The clip is its rectangle under its quarter turn: (1, 2, 3, 4) to (-6, 1, 4, 3).
    let border = list.items[3]
    #expect(border.fill == blue && border.border == red && border.borderWidth == 2)
    #expect(floats(border.radii) == [4, 5, 6, 7, 8, 9, 10, 11] && border.hasClip != 0)
    #expect([border.clip.0, border.clip.1, border.clip.2, border.clip.3] == [-6, 1, 4, 3])

    let image = list.items[4]
    #expect(list.string(image.source) == "https://example.com/a.png" && image.radii.0 == 4)
  }

  @Test func resolvesPaintRecordsIntoPaintings() throws {
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(paintTypes.bytes), strings: [])
    let list = capture.list
    let paint = UInt8(LDTXWebWidgetItemKindPaint.rawValue)
    #expect(
      list.items.map(\.kind) == [
        paint, paint, paint, paint, UInt8(LDTXWebWidgetItemKindFrame.rawValue),
      ])
    #expect(list.items.prefix(4).map(\.source) == [0, 1, 2, 3])
    #expect(
      list.items.prefix(4).map(\.tag)
        == [
          LDTXWebWidgetTagPolygon, LDTXWebWidgetTagGradient, LDTXWebWidgetTagSideBorder,
          LDTXWebWidgetTagShadow,
        ].map { UInt8($0.rawValue) })
    #expect(
      [list.items[1].x, list.items[1].y, list.items[1].w, list.items[1].h] == [10, 20, 40, 30])
    // Positions are relative to the box.
    #expect(
      list.paints == [
        WebWidgetPaint(
          .polygon(color: red, points: [SIMD2(0, 0), SIMD2(10, 0), SIMD2(0, 10)]), width: 10,
          height: 10),
        WebWidgetPaint(
          .gradient(
            shape: LDTXWebWidgetGradientLinear, geometry: [0, 0, 40, 0],
            stops: [.init(color: red, offset: 0), .init(color: blue, offset: 1)]), width: 40,
          height: 30),
        WebWidgetPaint(
          .sideBorder(
            radii: Array(repeating: 4, count: 8), widths: [1, 2, 3, 4],
            colors: [red, blue, red, blue],
            background: 0), width: 30, height: 30),
        WebWidgetPaint(
          .shadow(
            radii: Array(repeating: 0, count: 8), color: blue, background: 0, blur: 4, dx: 1, dy: 2,
            spread: 3), width: 30, height: 30),
      ])

    // A child frame's paintings follow the parent's, and its items name them there.
    let composed = list.composed([0: list.composed([:])])
    #expect(composed.paints.count == 8 && composed.paints[4...] == list.paints[...])
    #expect(composed.items.map(\.source).prefix(8) == [0, 1, 2, 3, 4, 5, 6, 7])
  }

  @Test func resolvesTextRecordsIntoPaintings() throws {
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(textTypes.bytes), strings: ["Helvetica", "ab", "•", "a"])
    let list = capture.list
    #expect(
      list.items.map(\.kind)
        == Array(repeating: UInt8(LDTXWebWidgetItemKindPaint.rawValue), count: 4))
    let helvetica = WebWidgetPaint.Font(family: "Helvetica", size: 16, weight: 400, italic: false)
    func line(offsets: [Float]?, y: Float = 0) -> WebWidgetPaint.Text {
      WebWidgetPaint.Text(
        text: "ab", font: helvetica, lengths: [1, 1], offsets: offsets, y: y, width: 30, height: 24)
    }
    // Glyph positions and the line's box are relative to each painting's box.
    #expect(
      list.paints == [
        WebWidgetPaint(
          .text(line(offsets: nil), color: blue, stroke: 0, blur: 4), width: 30, height: 24),
        WebWidgetPaint(
          .inkSkippingLine(color: blue, text: line(offsets: [2, 10], y: -20)), width: 30, height: 2),
        WebWidgetPaint(
          .text(line(offsets: [2, 10]), color: red, stroke: 2, blur: 0), width: 30, height: 24),
        WebWidgetPaint(
          .emphasisMark(
            mark: "•", cluster: "a",
            font: .init(family: "Helvetica", size: 8, weight: 400, italic: false), color: blue),
          width: 8, height: 10),
      ])
  }

  /// Fills clipped by a chain of rounded clips: an outer one under a horizontal flip, and an inner
  /// one that shares its top left corner and is cut by its right edge.
  @Test func keepsTheRoundedCornersOfTheIntersection() throws {
    var outerRadii = LDTXWebWidgetRadii()
    outerRadii.r = (1, 2, 3, 4, 5, 6, 7, 8)
    var innerRadii = LDTXWebWidgetRadii()
    innerRadii.r = (9, 9, 9, 9, 9, 9, 9, 9)
    // Under (-2, 0, 0, 1, 100, 0), (10, 0, 40, 30) becomes (0, 0, 80, 30): its top left corner
    // is the top right one on the canvas, at twice the horizontal radius.
    let outer = LDTXWebWidgetClip(
      transform: 1 << LDTX_WEB_WIDGET_TRANSFORM_TYPE_SHIFT | 1, parent: 0, x: 10, y: 0, w: 40,
      h: 30, radii: 1)
    let inner = LDTXWebWidgetClip(transform: 0, parent: 1, x: 0, y: 0, w: 100, h: 20, radii: 2)
    let message = Message(
      canvasColor: 0, frameCount: 0,
      sections: [
        Section(
          tag: LDTXWebWidgetTagAffine,
          records: [bytes(LDTXWebWidgetAffine(a: -2, b: 0, c: 0, d: 1, e: 100, f: 0))]),
        Section(tag: LDTXWebWidgetTagClip, records: [bytes(outer), bytes(inner)]),
        Section(tag: LDTXWebWidgetTagRadii, records: [bytes(outerRadii), bytes(innerRadii)]),
        Section(
          tag: LDTXWebWidgetTagPlacement,
          records: [
            bytes(LDTXWebWidgetPlacement(transform: 0, clip: 1, opacity: 1)),
            bytes(LDTXWebWidgetPlacement(transform: 0, clip: 2, opacity: 1)),
          ]),
        Section(
          tag: LDTXWebWidgetTagFill,
          records: [
            bytes(LDTXWebWidgetFill(place: place(1, 0, 0, 1, 1), color: red, radii: 0)),
            bytes(LDTXWebWidgetFill(place: place(2, 0, 0, 1, 1), color: red, radii: 0)),
          ]),
        Section(tag: LDTXWebWidgetTagOrder, records: [run(LDTXWebWidgetTagFill, 1, 2)]),
      ])
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(message.bytes), strings: [])
    let alone = capture.list.items[0]
    #expect([alone.clip.0, alone.clip.1, alone.clip.2, alone.clip.3] == [0, 0, 80, 30])
    #expect(floats(alone.clipRadii) == [6, 4, 2, 2, 14, 8, 10, 6])
    // Both clips have the intersection's top left corner there, and the larger radii win; the
    // outer clip's top right and the inner clip's bottom left corners are kept, and the others
    // are cut away.
    let nested = capture.list.items[1]
    #expect([nested.clip.0, nested.clip.1, nested.clip.2, nested.clip.3] == [0, 0, 80, 20])
    #expect(floats(nested.clipRadii) == [9, 9, 2, 2, 0, 0, 9, 9])
  }

  @Test func deltasPatchTheHeldTablesAndAppendStrings() throws {
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(everyType.bytes), strings: everyTypeStrings)
    var line = LDTXWebWidgetTextLine()
    line.place = place(1, 0, 0, 40, 20)
    line.font = 1
    line.color = red
    line.text = 3
    line.glyphFirst = 1
    line.glyphCount = 1
    let delta = Message(
      flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), canvasColor: blue, frameCount: 2,
      generation: 2, base: 1,
      sections: [
        Section(
          tag: LDTXWebWidgetTagTranslate, records: [bytes(LDTXWebWidgetTranslate(tx: 7, ty: 8))],
          indices: [1], length: 2),
        Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)], indices: [1], length: 2),
      ])
    try capture.apply(payload: payload(delta.bytes), strings: ["d"])
    let text = capture.list.items[0]
    #expect(text.m.4 == 7 && text.m.5 == 8 && text.fill == red)
    #expect(capture.list.string(text.source) == "d" && capture.list.strings.count == 4)
    #expect(capture.list.canvasColor == blue)
    // A delta against another generation is refused.
    #expect(throws: WebWidgetWireError.malformedPayload) {
      try capture.apply(payload: payload(delta.bytes), strings: [])
    }
  }

  @Test func rejectsGlyphsLongerThanTheirLine() throws {
    var capture = WebWidgetFrameCapture()
    #expect(throws: WebWidgetWireError.glyphsExceedLine(index: 1)) {
      try capture.apply(payload: payload(everyType.bytes), strings: ["Helvetica", "ab", "u"])
    }
  }

  @Test func defaultLimits() {
    let limits = WebWidgetCaptureLimits()
    #expect(limits.maximumItemCount == 20_000)
    #expect(limits.maximumGlyphCount == 200_000)
    #expect(limits.maximumStringTableByteCount == 8 * 1024 * 1024)
  }

  @Test func rejectsMessagesOverTheLimitsAsTooLarge() throws {
    var capture = WebWidgetFrameCapture()
    #expect(throws: WebWidgetError.captureTooLarge) {
      try capture.apply(
        payload: payload(everyType.bytes), strings: everyTypeStrings,
        limits: .init(maximumItemCount: 4))
    }
    #expect(throws: WebWidgetError.captureTooLarge) {
      try capture.apply(
        payload: payload(everyType.bytes), strings: everyTypeStrings,
        limits: .init(maximumGlyphCount: 1))
    }
    // "Helvetica", "abc" and the URL are 37 UTF-16 code units: 74 bytes.
    #expect(throws: WebWidgetError.captureTooLarge) {
      try capture.apply(
        payload: payload(everyType.bytes), strings: everyTypeStrings,
        limits: .init(maximumStringTableByteCount: 73))
    }
    try capture.apply(
      payload: payload(everyType.bytes), strings: everyTypeStrings,
      limits: .init(maximumStringTableByteCount: 74))
    #expect(capture.list.stringTableByteCount == 74)
  }

  @Test func rejectsMalformedPayloads() throws {
    var capture = WebWidgetFrameCapture()
    var message = everyType
    message.version = 15
    #expect(throws: WebWidgetWireError.malformedPayload) {
      try capture.apply(payload: payload(message.bytes), strings: everyTypeStrings)
    }
    #expect(throws: WebWidgetWireError.malformedPayload) {
      try capture.apply(payload: "", strings: [])
    }
    // A string index past the strings sent.
    #expect(throws: WebWidgetWireError.malformedPayload) {
      try capture.apply(payload: payload(everyType.bytes), strings: ["Helvetica", "abc"])
    }
  }

  @Test func composesChildFramesWhereTheirIframesAre() throws {
    var parent = WebWidgetFrameCapture()
    try parent.apply(payload: payload(everyType.bytes), strings: everyTypeStrings)
    var child = WebWidgetFrameCapture()
    try child.apply(payload: payload(everyType.bytes), strings: everyTypeStrings)
    let childList = child.list.composed([:])
    #expect(childList.items.count == 4)
    let list = parent.list.composed([1: childList])
    #expect(list.items.count == 8)
    #expect(list.strings.count == 6 && list.glyphs.count == 6)
    // The child's items follow the parent's fill, where the iframe was.
    let text = list.items[2]
    #expect(text.kind == UInt8(LDTXWebWidgetItemKindText.rawValue))
    #expect(text.m.4 == 110 && text.m.5 == 20)
    #expect([text.clip.0, text.clip.1, text.clip.2, text.clip.3] == [100, 0, 50, 50])
    #expect(list.string(text.source) == "abc" && text.glyphStart == 4)
    // A nested clip is intersected with the iframe's content box.
    let border = list.items[4]
    #expect([border.clip.0, border.clip.1, border.clip.2, border.clip.3] == [100, 1, 0, 3])
    #expect(list.items[5].kind == UInt8(LDTXWebWidgetItemKindImage.rawValue))
    #expect(list.string(list.items[5].source) == "https://example.com/a.png")
    #expect(list.items[6].kind == UInt8(LDTXWebWidgetItemKindBox.rawValue))
  }

  @Test func checksTheComposedListAgainstTheLimits() throws {
    var capture = WebWidgetFrameCapture()
    try capture.apply(payload: payload(everyType.bytes), strings: everyTypeStrings)
    let limits = WebWidgetCaptureLimits(maximumItemCount: 4)
    let child = capture.list.composed([:])
    #expect(throws: Never.self) { try child.check(limits) }
    #expect(throws: WebWidgetError.captureTooLarge) {
      try capture.list.composed([1: child]).check(limits)
    }
  }
}
