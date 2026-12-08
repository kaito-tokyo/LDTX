// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWebWidgetWire
import Testing

/// The bytes of a record as it travels: the C structure as it is in memory.
private func bytes<T>(_ record: T) -> [UInt8] {
  withUnsafeBytes(of: record) { Array($0) }
}

/// One section of a message.
private struct Section {
  var tag: LDTXWebWidgetTag
  var records: [[UInt8]]
  /// For a patch section, the index of each record.
  var indices: [UInt32]? = nil
  /// The table's length after the section; by default what the records make it.
  var length: UInt32? = nil
  var recordSize: UInt16? = nil
}

/// Builds a message as the capture would.
private struct Message {
  var flags: UInt16 = 0
  var canvasColor: UInt32 = 0xFFFF_FFFF
  var frameCount: UInt32 = 0
  var generation: UInt32 = 1
  var base: UInt32 = 0
  var version: UInt16 = UInt16(LDTX_WEB_WIDGET_TABLES_VERSION)
  var sections: [Section] = []

  var bytes: [UInt8] {
    var out: [UInt8] = []
    func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out += $0 } }
    func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out += $0 } }
    u32(LDTX_WEB_WIDGET_TABLES_MAGIC)
    u16(version)
    u16(flags)
    u32(canvasColor)
    u32(frameCount)
    u32(generation)
    u32(base)
    u32(UInt32(sections.count))
    for s in sections {
      let patch = s.indices != nil
      let size = UInt16(
        s.records.first?.count ?? Int(ldtx_web_widget_tables_record_size(s.tag.rawValue)))
      u16(UInt16(s.tag.rawValue) | (patch ? UInt16(LDTX_WEB_WIDGET_TABLES_PATCH) : 0))
      u16(s.recordSize ?? size + (patch ? 4 : 0))
      u32(UInt32(s.records.count))
      // A patch section's length depends on the held list, so its tests give it.
      precondition(!patch || s.length != nil)
      u32(s.length ?? UInt32(s.records.count + 1))
      for (i, r) in s.records.enumerated() {
        if let indices = s.indices { u32(indices[i]) }
        out += r
      }
    }
    return out
  }
}

/// A list held as LDTX holds it, in buffers grown to what each message measures.
private final class Held {
  var tables = LDTXWebWidgetTables()
  var limits = LDTXWebWidgetTablesLimits(maximumItemCount: 20_000, maximumGlyphCount: 200_000)
  /// When set, every table gets exactly this capacity instead of what the message needs.
  var fixedCapacity: UInt32?

  deinit {
    storages { tables in
      for table in tables { free(table.records) }
    }
  }

  func storages<R>(_ body: (UnsafeMutableBufferPointer<LDTXWebWidgetTableStorage>) -> R) -> R {
    withUnsafeMutableBytes(of: &tables.tables) {
      body($0.bindMemory(to: LDTXWebWidgetTableStorage.self))
    }
  }

  func length(_ table: LDTXWebWidgetTable) -> UInt32 {
    storages { $0[Int(table.rawValue)].length }
  }

  func record<T>(_ table: LDTXWebWidgetTable, _ index: Int, as type: T.Type) -> T {
    storages {
      $0[Int(table.rawValue)].records.load(fromByteOffset: index * MemoryLayout<T>.size, as: T.self)
    }
  }

  @discardableResult
  func apply(_ message: Message, strings: UInt32 = 8) -> Bool {
    let data = message.bytes
    var measure = LDTXWebWidgetTablesMeasure()
    let measured = data.withUnsafeBufferPointer {
      ldtx_web_widget_tables_measure($0.baseAddress, $0.count, &tables, limits, &measure)
    }
    // Grow every table to the measured length, as the host would, before applying.
    let lengths = withUnsafeBytes(of: &measure.lengths) { Array($0.bindMemory(to: UInt32.self)) }
    storages { storage in
      for t in 0..<Int(LDTXWebWidgetTableCount.rawValue) {
        let tag = tagOf(LDTXWebWidgetTable(UInt32(t)))
        let size = Int(ldtx_web_widget_tables_record_size(tag))
        let capacity = fixedCapacity ?? max(storage[t].capacity, measured == 0 ? lengths[t] : 1, 1)
        guard capacity != storage[t].capacity else { continue }
        let records = calloc(Int(capacity), size)!
        if let old = storage[t].records {
          memcpy(records, old, Int(min(storage[t].length, capacity)) * size)
          free(old)
        }
        storage[t].records = records
        storage[t].capacity = capacity
      }
    }
    return data.withUnsafeBufferPointer {
      ldtx_web_widget_tables_apply($0.baseAddress, $0.count, strings, limits, &tables)
    } == 0
  }
}

private let allTags: [(LDTXWebWidgetTag, Int)] = [
  (LDTXWebWidgetTagTranslate, 8), (LDTXWebWidgetTagAffine, 24), (LDTXWebWidgetTagProjective, 64),
  (LDTXWebWidgetTagClip, 28), (LDTXWebWidgetTagRadii, 32), (LDTXWebWidgetTagPlacement, 12),
  (LDTXWebWidgetTagFont, 12), (LDTXWebWidgetTagStops, 8), (LDTXWebWidgetTagPoints, 8),
  (LDTXWebWidgetTagGlyphs, 8), (LDTXWebWidgetTagFill, 28), (LDTXWebWidgetTagInkSkippingLine, 28),
  (LDTXWebWidgetTagBorder, 40), (LDTXWebWidgetTagDashedBorder, 40),
  (LDTXWebWidgetTagSideBorder, 64), (LDTXWebWidgetTagRing, 48), (LDTXWebWidgetTagImage, 44),
  (LDTXWebWidgetTagTextLine, 56), (LDTXWebWidgetTagTextShadow, 56),
  (LDTXWebWidgetTagEmphasisMark, 36), (LDTXWebWidgetTagGradient, 48),
  (LDTXWebWidgetTagShadow, 48), (LDTXWebWidgetTagInsetShadow, 44),
  (LDTXWebWidgetTagBlurredFill, 28), (LDTXWebWidgetTagWave, 32), (LDTXWebWidgetTagPolygon, 32),
  (LDTXWebWidgetTagFrameEmbed, 28), (LDTXWebWidgetTagOrder, 12),
]

private func tagOf(_ table: LDTXWebWidgetTable) -> UInt32 {
  allTags.first { ldtx_web_widget_tables_table($0.0.rawValue) == table }!.0.rawValue
}

private func place(
  _ placement: UInt32 = 0, x: Float = 0, y: Float = 0, w: Float = 10, h: Float = 10
)
  -> LDTXWebWidgetPlace
{
  LDTXWebWidgetPlace(placement: placement, x: x, y: y, w: w, h: h)
}

private func fill(_ color: UInt32 = 0xFF00_00FF, placement: UInt32 = 0, x: Float = 0) -> [UInt8] {
  var r = LDTXWebWidgetFill()
  r.place = place(placement, x: x)
  r.color = color
  return bytes(r)
}

private func draw(_ tag: LDTXWebWidgetTag, first: UInt32, count: UInt32, composite: UInt8 = 0)
  -> [UInt8]
{
  bytes(
    LDTXWebWidgetRun(
      op: UInt8(LDTXWebWidgetOrderDraw.rawValue), tag: UInt8(tag.rawValue), composite: composite,
      reserved: 0, first: first, count: count))
}

private func beginGroup(_ placement: UInt32 = 0) -> [UInt8] {
  bytes(
    LDTXWebWidgetRun(
      op: UInt8(LDTXWebWidgetOrderBeginGroup.rawValue), tag: 0, composite: 0, reserved: 0,
      first: placement, count: 0))
}

private let endGroup = bytes(
  LDTXWebWidgetRun(
    op: UInt8(LDTXWebWidgetOrderEndGroup.rawValue), tag: 0, composite: 0, reserved: 0, first: 0,
    count: 0))

private func translate(_ tx: Float, _ ty: Float) -> [UInt8] {
  bytes(LDTXWebWidgetTranslate(tx: tx, ty: ty))
}

private func placement(transform: UInt32 = 0, clip: UInt32 = 0, opacity: Float = 1) -> [UInt8] {
  bytes(LDTXWebWidgetPlacement(transform: transform, clip: clip, opacity: opacity))
}

private func clip(parent: UInt32) -> [UInt8] {
  bytes(LDTXWebWidgetClip(transform: 0, parent: parent, x: 0, y: 0, w: 10, h: 10, radii: 0))
}

/// Two fills, the second translated, drawn in one run.
private func twoFills() -> Message {
  Message(
    canvasColor: 0x8040_2010,
    sections: [
      Section(tag: LDTXWebWidgetTagTranslate, records: [translate(5, 6)]),
      Section(tag: LDTXWebWidgetTagPlacement, records: [placement(transform: 1, opacity: 0.5)]),
      Section(tag: LDTXWebWidgetTagFill, records: [fill(), fill(0x1122_3344, placement: 1, x: 3)]),
      Section(
        tag: LDTXWebWidgetTagOrder, records: [draw(LDTXWebWidgetTagFill, first: 1, count: 2)]),
    ])
}

@Suite struct WireTablesTests {
  @Test func recordSizesArePairedWithTheVersion() {
    // Changing a record size changes the version (docs/web-widget-wire-format.md).
    #expect(LDTX_WEB_WIDGET_TABLES_VERSION == 16)
    for (tag, size) in allTags {
      #expect(Int(ldtx_web_widget_tables_record_size(tag.rawValue)) == size, "\(tag)")
      #expect(size % 4 == 0)
    }
    #expect(ldtx_web_widget_tables_record_size(0x0B) == 0)
    #expect(ldtx_web_widget_tables_table(0x0B) == LDTXWebWidgetTableCount)
    let layouts: [Int] = [
      MemoryLayout<LDTXWebWidgetTranslate>.size, MemoryLayout<LDTXWebWidgetAffine>.size,
      MemoryLayout<LDTXWebWidgetProjective>.size, MemoryLayout<LDTXWebWidgetClip>.size,
      MemoryLayout<LDTXWebWidgetRadii>.size, MemoryLayout<LDTXWebWidgetPlacement>.size,
      MemoryLayout<LDTXWebWidgetFont>.size, MemoryLayout<LDTXWebWidgetStop>.size,
      MemoryLayout<LDTXWebWidgetPoint>.size, MemoryLayout<LDTXWebWidgetGlyph>.size,
      MemoryLayout<LDTXWebWidgetFill>.size, MemoryLayout<LDTXWebWidgetInkSkippingLine>.size,
      MemoryLayout<LDTXWebWidgetBorder>.size, MemoryLayout<LDTXWebWidgetDashedBorder>.size,
      MemoryLayout<LDTXWebWidgetSideBorder>.size, MemoryLayout<LDTXWebWidgetRing>.size,
      MemoryLayout<LDTXWebWidgetImage>.size, MemoryLayout<LDTXWebWidgetTextLine>.size,
      MemoryLayout<LDTXWebWidgetTextLine>.size, MemoryLayout<LDTXWebWidgetEmphasisMark>.size,
      MemoryLayout<LDTXWebWidgetGradient>.size, MemoryLayout<LDTXWebWidgetShadow>.size,
      MemoryLayout<LDTXWebWidgetInsetShadow>.size, MemoryLayout<LDTXWebWidgetBlurredFill>.size,
      MemoryLayout<LDTXWebWidgetWave>.size, MemoryLayout<LDTXWebWidgetPolygon>.size,
      MemoryLayout<LDTXWebWidgetFrameEmbed>.size, MemoryLayout<LDTXWebWidgetRun>.size,
    ]
    #expect(layouts == allTags.map(\.1))
  }

  @Test func appliesAFullMessage() {
    let held = Held()
    #expect(held.apply(twoFills()))
    #expect(held.tables.generation == 1 && held.tables.canvasColor == 0x8040_2010)
    #expect(held.length(LDTXWebWidgetTableFill) == 3)
    #expect(held.length(LDTXWebWidgetTableAffine) == 1)
    // Record 0 holds each table's default.
    #expect(
      held.record(LDTXWebWidgetTablePlacement, 0, as: LDTXWebWidgetPlacement.self).opacity == 1)
    let second = held.record(LDTXWebWidgetTableFill, 2, as: LDTXWebWidgetFill.self)
    #expect(second.color == 0x1122_3344 && second.place.placement == 1 && second.place.x == 3)
    let placed = held.record(LDTXWebWidgetTablePlacement, 1, as: LDTXWebWidgetPlacement.self)
    #expect(placed.transform == 1 && placed.opacity == 0.5)
    #expect(held.record(LDTXWebWidgetTableTranslate, 1, as: LDTXWebWidgetTranslate.self).ty == 6)
  }

  @Test func appliesTextLinesWithFontsAndGlyphs() {
    var font = LDTXWebWidgetFont()
    font.family = 0
    font.size = 16
    font.weight = 700
    font.style = UInt8(LDTXWebWidgetFontItalic)
    var line = LDTXWebWidgetTextLine()
    line.place = place(w: 30, h: 16)
    line.font = 1
    line.color = 0xFF00_0000
    line.text = 1
    line.glyphFirst = 1
    line.glyphCount = 2
    line.mode = UInt8(LDTXWebWidgetTextTypeset)
    var underline = LDTXWebWidgetInkSkippingLine()
    underline.place = place(y: 14, w: 30, h: 1)
    underline.textLine = 1
    var message = Message()
    message.sections = [
      Section(tag: LDTXWebWidgetTagFont, records: [bytes(font)]),
      Section(
        tag: LDTXWebWidgetTagGlyphs,
        records: [
          bytes(LDTXWebWidgetGlyph(x: 1, length: 1, reserved: (0, 0, 0))),
          bytes(LDTXWebWidgetGlyph(x: 9, length: 2, reserved: (0, 0, 0))),
        ]),
      Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)]),
      Section(tag: LDTXWebWidgetTagInkSkippingLine, records: [bytes(underline)]),
      Section(
        tag: LDTXWebWidgetTagOrder,
        records: [
          draw(LDTXWebWidgetTagTextLine, first: 1, count: 1),
          draw(LDTXWebWidgetTagInkSkippingLine, first: 1, count: 1),
        ]),
    ]
    let held = Held()
    #expect(held.apply(message, strings: 2))
    let read = held.record(LDTXWebWidgetTableTextLine, 1, as: LDTXWebWidgetTextLine.self)
    #expect(read.glyphCount == 2 && read.mode == 1)
    #expect(held.record(LDTXWebWidgetTableGlyphs, 2, as: LDTXWebWidgetGlyph.self).length == 2)
    #expect(held.record(LDTXWebWidgetTableFont, 1, as: LDTXWebWidgetFont.self).weight == 700)

    // The text is a string, checked against the string count.
    #expect(!Held().apply(message, strings: 1))
    // A text line needs a font, and a glyph run inside the pool.
    var noFont = message
    line.font = 0
    noFont.sections[2] = Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)])
    #expect(!Held().apply(noFont, strings: 2))
    var outside = message
    line.font = 1
    line.glyphCount = 3
    outside.sections[2] = Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)])
    #expect(!Held().apply(outside, strings: 2))
    var emptyRun = message
    line.glyphCount = 0
    emptyRun.sections[2] = Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)])
    #expect(!Held().apply(emptyRun, strings: 2))
    line.glyphFirst = 0
    emptyRun.sections[2] = Section(tag: LDTXWebWidgetTagTextLine, records: [bytes(line)])
    #expect(Held().apply(emptyRun, strings: 2))
  }

  @Test func rejectsMalformedMessages() {
    #expect(Held().apply(twoFills()))
    func rejects(_ change: (inout Message) -> Void, _ comment: Comment) {
      var message = twoFills()
      change(&message)
      #expect(!Held().apply(message), comment)
    }
    rejects({ $0.version = 15 }, "version")
    rejects({ $0.flags = 2 }, "unknown flag")
    rejects({ $0.generation = 0 }, "generation 0")
    rejects({ $0.base = 1 }, "a base in a full message")
    rejects(
      {
        $0.sections.append(Section(tag: LDTXWebWidgetTag(rawValue: 0x0B), records: [[0, 0, 0, 0]]))
      }, "unknown tag")
    rejects({ $0.sections.append($0.sections[0]) }, "a table twice")
    rejects({ $0.sections[2].recordSize = 32 }, "record size")
    rejects({ $0.sections[2].length = 4 }, "length")
    rejects(
      {
        $0.sections[2].indices = [1, 2]
        $0.sections[2].length = 3
      }, "a patch in a full message")
    rejects({ $0.sections[0].records[0] = translate(.nan, 0) }, "a float not finite")
    rejects({ $0.sections[1].records[0] = placement(opacity: 1.5) }, "opacity")
    rejects({ $0.sections[1].records[0] = placement(transform: 2) }, "a transform out of range")
    rejects({ $0.sections[1].records[0] = placement(transform: 1 << 28) }, "affine index 0")
    rejects({ $0.sections[1].records[0] = placement(transform: 3 << 28) }, "transform type")
    rejects({ $0.sections[2].records[1] = fill(placement: 2) }, "a placement out of range")
    rejects(
      { m in
        var r = LDTXWebWidgetFrameEmbed()
        r.place = place()
        m.sections.append(Section(tag: LDTXWebWidgetTagFrameEmbed, records: [bytes(r)]))
      }, "a frame out of range")
    rejects(
      { m in
        var r = LDTXWebWidgetBorder()
        r.place = place()
        r.width = -1
        m.sections.append(Section(tag: LDTXWebWidgetTagBorder, records: [bytes(r)]))
      }, "a negative width")
    rejects(
      { m in
        var r = LDTXWebWidgetBorder()
        r.place = place()
        r.reserved.1 = 1
        m.sections.append(Section(tag: LDTXWebWidgetTagBorder, records: [bytes(r)]))
      }, "a padding byte")

    var trailing = twoFills().bytes
    trailing.append(0)
    let held = Held()
    #expect(
      !trailing.withUnsafeBufferPointer { b in
        var measure = LDTXWebWidgetTablesMeasure()
        return ldtx_web_widget_tables_measure(b.baseAddress, b.count, nil, held.limits, &measure)
          == 0
      })
  }

  @Test func appliesDeltas() {
    let held = Held()
    #expect(held.apply(twoFills()))
    var delta = Message(flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), generation: 2, base: 1)
    delta.sections = [
      // Moves the second fill's element and appends a third fill under a new translation.
      Section(
        tag: LDTXWebWidgetTagTranslate, records: [translate(7, 8), translate(1, 1)],
        indices: [1, 2],
        length: 3),
      Section(
        tag: LDTXWebWidgetTagPlacement, records: [placement(transform: 2)], indices: [2], length: 3),
      Section(tag: LDTXWebWidgetTagFill, records: [fill(placement: 2)], indices: [3], length: 4),
      Section(
        tag: LDTXWebWidgetTagOrder, records: [draw(LDTXWebWidgetTagFill, first: 1, count: 3)]),
    ]
    #expect(held.apply(delta))
    #expect(held.tables.generation == 2)
    #expect(
      held.length(LDTXWebWidgetTableFill) == 4 && held.length(LDTXWebWidgetTableTranslate) == 3)
    #expect(held.record(LDTXWebWidgetTableTranslate, 1, as: LDTXWebWidgetTranslate.self).tx == 7)
    #expect(held.record(LDTXWebWidgetTableFill, 2, as: LDTXWebWidgetFill.self).color == 0x1122_3344)
    #expect(held.record(LDTXWebWidgetTableOrder, 1, as: LDTXWebWidgetRun.self).count == 3)

    // A delta that only animates keeps the Order it does not send.
    var move = Message(flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), generation: 3, base: 2)
    move.sections = [
      Section(tag: LDTXWebWidgetTagTranslate, records: [translate(0, 0)], indices: [2], length: 3)
    ]
    #expect(held.apply(move))
    #expect(held.length(LDTXWebWidgetTableOrder) == 2)
  }

  @Test func rejectsMalformedDeltasWithoutChangingTheList() {
    let held = Held()
    #expect(held.apply(twoFills()))
    func delta(_ sections: [Section], base: UInt32 = 1, frameCount: UInt32 = 0) -> Message {
      Message(
        flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), frameCount: frameCount, generation: 2,
        base: base, sections: sections)
    }
    let patch = Section(
      tag: LDTXWebWidgetTagTranslate, records: [translate(9, 9)], indices: [1], length: 2)
    #expect(!held.apply(delta([patch], base: 7)), "another base")
    #expect(!held.apply(delta([patch], frameCount: 1)), "another frame count")
    #expect(
      !held.apply(delta([Section(tag: LDTXWebWidgetTagTranslate, records: [translate(9, 9)])])),
      "a plain section other than the Order")
    #expect(
      !held.apply(
        delta([
          Section(
            tag: LDTXWebWidgetTagFill, records: [fill(), fill()], indices: [2, 1], length: 3)
        ])),
      "indices that decrease")
    #expect(
      !held.apply(
        delta([Section(tag: LDTXWebWidgetTagFill, records: [fill()], indices: [4], length: 5)])),
      "a gap")
    #expect(
      !held.apply(
        delta([
          Section(tag: LDTXWebWidgetTagFill, records: [fill()], indices: [3], length: 3)
        ])), "a length that disagrees")
    // The last section is valid on its own, but the first is not, so nothing applies.
    #expect(
      !held.apply(
        delta([
          Section(
            tag: LDTXWebWidgetTagFill, records: [fill(placement: 9)], indices: [1], length: 3),
          patch,
        ])), "a bad record")
    #expect(held.tables.generation == 1)
    #expect(held.record(LDTXWebWidgetTableTranslate, 1, as: LDTXWebWidgetTranslate.self).tx == 5)
    #expect(held.record(LDTXWebWidgetTableFill, 1, as: LDTXWebWidgetFill.self).place.placement == 0)
    #expect(held.length(LDTXWebWidgetTableFill) == 3)

    // A delta needs a held list.
    #expect(!Held().apply(delta([patch])))
  }

  @Test func appendsToPoolsOnly() {
    let point = bytes(LDTXWebWidgetPoint(x: 0, y: 0))
    var polygon = LDTXWebWidgetPolygon()
    polygon.place = place()
    polygon.pointFirst = 1
    polygon.pointCount = 3
    let held = Held()
    #expect(
      held.apply(
        Message(sections: [
          Section(tag: LDTXWebWidgetTagPoints, records: [point, point, point]),
          Section(tag: LDTXWebWidgetTagPolygon, records: [bytes(polygon)]),
        ])))
    func delta(_ indices: [UInt32]) -> Message {
      Message(
        flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), generation: 2, base: 1,
        sections: [
          Section(
            tag: LDTXWebWidgetTagPoints, records: indices.map { _ in point }, indices: indices,
            length: max(4, indices.last! + 1))
        ])
    }
    #expect(!held.apply(delta([2])), "a pool record replaced")
    #expect(held.apply(delta([4, 5])))
    #expect(held.length(LDTXWebWidgetTablePoints) == 6)

    polygon.pointCount = 2
    #expect(
      !Held().apply(
        Message(sections: [
          Section(tag: LDTXWebWidgetTagPoints, records: [point, point]),
          Section(tag: LDTXWebWidgetTagPolygon, records: [bytes(polygon)]),
        ])), "a polygon of 2 points")
  }

  @Test func checksGradientStops() {
    func message(_ offsets: [Float]) -> Message {
      var gradient = LDTXWebWidgetGradient()
      gradient.place = place()
      gradient.stopFirst = offsets.isEmpty ? 0 : 1
      gradient.stopCount = UInt32(offsets.count)
      gradient.shape = UInt8(LDTXWebWidgetGradientConic.rawValue)
      return Message(sections: [
        Section(
          tag: LDTXWebWidgetTagStops,
          records: offsets.map { bytes(LDTXWebWidgetStop(color: 0xFFFF_FFFF, offset: $0)) }),
        Section(tag: LDTXWebWidgetTagGradient, records: [bytes(gradient)]),
      ])
    }
    #expect(Held().apply(message([0, 0.5, 0.5, 1])))
    #expect(!Held().apply(message([0, 1, 0.5])), "offsets that decrease")
    #expect(!Held().apply(message([])), "no stops")
  }

  @Test func checksTheOrder() {
    func order(_ runs: [[UInt8]]) -> Message {
      var message = twoFills()
      message.sections[3] = Section(tag: LDTXWebWidgetTagOrder, records: runs)
      return message
    }
    let fills = draw(LDTXWebWidgetTagFill, first: 1, count: 2)
    let sourceIn = draw(
      LDTXWebWidgetTagFill, first: 2, count: 1,
      composite: UInt8(LDTXWebWidgetCompositeSourceIn.rawValue))
    #expect(Held().apply(order([beginGroup(1), fills, sourceIn, endGroup])))
    #expect(!Held().apply(order([sourceIn])), "source in outside a group")
    #expect(!Held().apply(order([beginGroup(), fills])), "a group not ended")
    #expect(!Held().apply(order([endGroup])), "an end without a group")
    #expect(
      !Held().apply(order([draw(LDTXWebWidgetTagFill, first: 2, count: 2)])), "past the table")
    #expect(!Held().apply(order([draw(LDTXWebWidgetTagFill, first: 1, count: 0)])), "an empty run")
    #expect(!Held().apply(order([draw(LDTXWebWidgetTagFont, first: 1, count: 1)])), "not content")
    #expect(!Held().apply(order([draw(LDTXWebWidgetTagFill, first: 1, count: 1, composite: 5)])))
    #expect(!Held().apply(order([beginGroup(2), endGroup])), "a group's placement out of range")
    let deep = Int(LDTX_WEB_WIDGET_MAXIMUM_GROUP_DEPTH)
    #expect(
      Held().apply(
        order(Array(repeating: beginGroup(), count: deep) + Array(repeating: endGroup, count: deep))
      ))
    #expect(
      !Held().apply(
        order(
          Array(repeating: beginGroup(), count: deep + 1)
            + Array(repeating: endGroup, count: deep + 1))))
  }

  @Test func checksClipChains() {
    func chain(_ depth: Int) -> Message {
      Message(sections: [
        Section(tag: LDTXWebWidgetTagClip, records: (0..<depth).map { clip(parent: UInt32($0)) })
      ])
    }
    let maximum = Int(LDTX_WEB_WIDGET_MAXIMUM_CLIP_DEPTH)
    #expect(Held().apply(chain(maximum)))
    #expect(!Held().apply(chain(maximum + 1)))

    // A patch can make a cycle through clips it does not send.
    let held = Held()
    #expect(held.apply(chain(2)))
    let cycle = Message(
      flags: UInt16(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA), generation: 2, base: 1,
      sections: [
        Section(tag: LDTXWebWidgetTagClip, records: [clip(parent: 2)], indices: [1], length: 3)
      ])
    #expect(!held.apply(cycle))
  }

  @Test func checksLimitsAndCapacity() {
    let held = Held()
    held.limits.maximumItemCount = 1
    #expect(!held.apply(twoFills()), "two content records over a limit of one")

    let small = Held()
    small.fixedCapacity = 2
    #expect(!small.apply(twoFills()), "a table that cannot hold the message")
    #expect(small.tables.generation == 0)
  }
}
