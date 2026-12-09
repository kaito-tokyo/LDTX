// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
public import LDTXWebWidgetWire

/// One output frame of a web widget: flat item and glyph arrays in canvas pixels, ready to copy
/// into GPU buffers, and the string table their indices refer to.
public struct WebWidgetDisplayList: Sendable {
  /// Items in paint order, each child frame's items where its iframe is.
  public internal(set) var items: [LDTXWebWidgetItem] = []
  public internal(set) var glyphs: [LDTXWebWidgetGlyph] = []
  public internal(set) var strings: [String] = []
  /// What items of kind paint draw, each at its item's `source`.
  public internal(set) var paints: [WebWidgetPaint] = []
  /// The top frame's canvas background, RGBA as the wire sends colors.
  public internal(set) var canvasColor: UInt32 = 0
  /// The size of `strings` in bytes, counted as two bytes per UTF-16 code unit.
  public internal(set) var stringTableByteCount = 0

  public init() {}

  /// Makes a display list directly, as for drawing fixed lists in tests. String indices must be
  /// valid for `strings`, glyph ranges for `glyphs`, and paint indices for `paints`.
  public init(
    items: [LDTXWebWidgetItem], glyphs: [LDTXWebWidgetGlyph] = [], strings: [String] = [],
    paints: [WebWidgetPaint] = [], canvasColor: UInt32 = 0
  ) {
    self.items = items
    self.glyphs = glyphs
    self.strings = strings
    self.paints = paints
    self.canvasColor = canvasColor
    stringTableByteCount = WebWidgetCaptureLimits.byteCount(of: strings)
  }

  /// The string at `index`, or nil for `LDTX_WEB_WIDGET_NO_STRING`.
  public func string(_ index: UInt32) -> String? {
    index == LDTX_WEB_WIDGET_NO_STRING ? nil : strings[Int(index)]
  }

  /// This list with each item of kind frame replaced by the list of its frame in `children`, in
  /// the space of its iframe, or removed where `children` has none.
  func composed(_ children: [Int: WebWidgetDisplayList]) -> WebWidgetDisplayList {
    guard items.contains(where: { $0.kind == UInt8(LDTXWebWidgetItemKindFrame.rawValue) }) else {
      return self
    }
    var result = self
    result.items = []
    for item in items {
      guard item.kind == UInt8(LDTXWebWidgetItemKindFrame.rawValue) else {
        result.items.append(item)
        continue
      }
      guard let child = children[Int(item.source)] else { continue }
      var childItems = child.items
      var frame = item
      childItems.withUnsafeMutableBufferPointer { buffer in
        ldtx_web_widget_items_embed(
          buffer.baseAddress, buffer.count, &frame, UInt32(result.strings.count),
          UInt32(result.glyphs.count), UInt32(result.paints.count))
      }
      result.items += childItems
      result.glyphs += child.glyphs
      result.paints += child.paints
      result.strings += child.strings
      result.stringTableByteCount += child.stringTableByteCount
    }
    return result
  }

  /// Throws `captureTooLarge` if this list exceeds `limits`.
  func check(_ limits: WebWidgetCaptureLimits) throws {
    guard
      limits.admits(
        itemCount: items.count, glyphCount: glyphs.count, stringTableByteCount: stringTableByteCount
      )
    else { throw WebWidgetError.captureTooLarge }
  }
}

/// Upper bounds on the display list of one output frame. Pages are untrusted input, so a capture
/// beyond these bounds is rejected rather than drawn. The bounds apply to each frame's capture as
/// it is decoded and again to the list merged from a page's frames, including its iframes.
public struct WebWidgetCaptureLimits: Sendable, Equatable {
  /// The most items in a display list.
  public var maximumItemCount: Int
  /// The most glyphs in a display list.
  public var maximumGlyphCount: Int
  /// The largest total size of a display list's string table, counted as two bytes per UTF-16
  /// code unit, the encoding in which the strings arrive from the page.
  public var maximumStringTableByteCount: Int

  public init(
    maximumItemCount: Int = 20_000, maximumGlyphCount: Int = 200_000,
    maximumStringTableByteCount: Int = 8 << 20
  ) {
    self.maximumItemCount = maximumItemCount
    self.maximumGlyphCount = maximumGlyphCount
    self.maximumStringTableByteCount = maximumStringTableByteCount
  }

  func admits(itemCount: Int, glyphCount: Int, stringTableByteCount: Int) -> Bool {
    itemCount <= maximumItemCount && glyphCount <= maximumGlyphCount
      && stringTableByteCount <= maximumStringTableByteCount
  }

  /// The size of `strings` as `WebWidgetDisplayList.stringTableByteCount` counts it.
  static func byteCount(of strings: [String]) -> Int {
    strings.reduce(0) { $0 + $1.utf16.count * 2 }
  }
}

enum WebWidgetWireError: Error, Equatable {
  case malformedPayload
  case glyphsExceedLine(index: Int)
}

/// The tables of one frame's list as LDTX holds them (LDTXWebWidgetTables.h), which each message
/// replaces or patches.
final class WebWidgetTables {
  private(set) var raw = LDTXWebWidgetTables()

  init() {
    for t in 0..<Int(LDTXWebWidgetTableCount.rawValue) { reserve(table: t, length: 1) }
  }

  deinit {
    withUnsafeMutableBytes(of: &raw.tables) { tables in
      for storage in tables.bindMemory(to: LDTXWebWidgetTableStorage.self) {
        free(storage.records)
      }
    }
  }

  /// The records of `table` as `T`, record 0 its default.
  func records<T>(_ table: LDTXWebWidgetTable, as type: T.Type) -> UnsafeBufferPointer<T> {
    let storage = self.storage(Int(table.rawValue))
    return UnsafeBufferPointer(
      start: storage.records?.assumingMemoryBound(to: T.self), count: Int(storage.length))
  }

  private func storage(_ table: Int) -> LDTXWebWidgetTableStorage {
    withUnsafeBytes(of: raw.tables) {
      $0.load(
        fromByteOffset: table * MemoryLayout<LDTXWebWidgetTableStorage>.stride,
        as: LDTXWebWidgetTableStorage.self)
    }
  }

  private func reserve(table: Int, length: UInt32) {
    var storage = storage(table)
    guard storage.records == nil || storage.capacity < length else { return }
    let capacity = max(length, storage.capacity * 2, 1)
    let size = Int(ldtx_web_widget_tables_record_size(Self.tag(of: table)))
    guard let records = realloc(storage.records, Int(capacity) * size) else { fatalError() }
    storage.records = records
    storage.capacity = capacity
    withUnsafeMutableBytes(of: &raw.tables) {
      $0.storeBytes(
        of: storage, toByteOffset: table * MemoryLayout<LDTXWebWidgetTableStorage>.stride,
        as: LDTXWebWidgetTableStorage.self)
    }
  }

  /// The tag of dense table number `table`.
  private static let tags: [UInt32] = (0..<0x31).reduce(
    into: Array(repeating: 0, count: Int(LDTXWebWidgetTableCount.rawValue))
  ) { tags, tag in
    let table = Int(ldtx_web_widget_tables_table(UInt32(tag)).rawValue)
    if table < tags.count { tags[table] = UInt32(tag) }
  }

  private static func tag(of table: Int) -> UInt32 { tags[table] }

  /// Validates and applies a message whose strings bring the string table to `stringCount`.
  /// On malformed input the tables are unchanged.
  func apply(_ bytes: [UInt8], stringCount: Int, limits: WebWidgetCaptureLimits) throws {
    let tablesLimits = LDTXWebWidgetTablesLimits(
      maximumItemCount: UInt32(clamping: limits.maximumItemCount),
      maximumGlyphCount: UInt32(clamping: limits.maximumGlyphCount))
    var measure = LDTXWebWidgetTablesMeasure()
    func measures(_ limits: LDTXWebWidgetTablesLimits) -> Bool {
      bytes.withUnsafeBufferPointer {
        ldtx_web_widget_tables_measure($0.baseAddress, $0.count, &raw, limits, &measure)
      } == 0
    }
    guard measures(tablesLimits) else {
      // A message that is only too large is told apart, before anything is allocated for it.
      let unlimited = LDTXWebWidgetTablesLimits(maximumItemCount: .max, maximumGlyphCount: .max)
      throw measures(unlimited)
        ? WebWidgetError.captureTooLarge : WebWidgetWireError.malformedPayload
    }
    withUnsafeBytes(of: measure.lengths) { lengths in
      for (table, length) in lengths.bindMemory(to: UInt32.self).enumerated() {
        reserve(table: table, length: length)
      }
    }
    guard
      bytes.withUnsafeBufferPointer({
        ldtx_web_widget_tables_apply(
          $0.baseAddress, $0.count, UInt32(clamping: stringCount), tablesLimits, &raw)
      }) == 0
    else { throw WebWidgetWireError.malformedPayload }
  }
}

/// One frame's capture: its tables and strings as the last message left them, and its own list,
/// in which each iframe is an item of kind frame.
struct WebWidgetFrameCapture {
  let tables = WebWidgetTables()
  private(set) var list = WebWidgetDisplayList()

  /// The bytes of a capture.js payload, two per UTF-16 code unit.
  static func bytes(payload: String) -> [UInt8] {
    let units = payload.utf16.count
    var bytes = [UInt8](repeating: 0, count: units * 2)
    bytes.withUnsafeMutableBytes { raw in
      guard units > 0 else { return }
      (payload as NSString).getCharacters(
        raw.baseAddress!.assumingMemoryBound(to: unichar.self),
        range: NSRange(location: 0, length: units))
    }
    return bytes
  }

  /// Applies a capture.js payload: a whole list, whose strings replace those held, or a delta,
  /// whose strings are appended. The string table is checked against `limits` before the payload
  /// is read. A capture that throws is to be discarded.
  mutating func apply(
    payload: String, strings: [String], limits: WebWidgetCaptureLimits = .init()
  ) throws {
    var strings = strings
    var stringBytes = WebWidgetCaptureLimits.byteCount(of: strings)
    let bytes = Self.bytes(payload: payload)
    if bytes.count >= 8, bytes[6] & UInt8(LDTX_WEB_WIDGET_TABLES_FLAG_DELTA) != 0 {
      strings = list.strings + strings
      stringBytes += list.stringTableByteCount
    }
    guard stringBytes <= limits.maximumStringTableByteCount else {
      throw WebWidgetError.captureTooLarge
    }
    try tables.apply(bytes, stringCount: strings.count, limits: limits)
    try resolve(strings: strings, stringBytes: stringBytes)
  }

  /// Resolves the tables into this frame's own list.
  private mutating func resolve(strings: [String], stringBytes: Int) throws {
    // Renderers slice each line's text by glyph lengths, so the lengths must fit the line.
    let glyphs = tables.records(LDTXWebWidgetTableGlyphs, as: LDTXWebWidgetGlyph.self)
    // Text shadows are text lines too.
    let lines =
      Array(tables.records(LDTXWebWidgetTableTextLine, as: LDTXWebWidgetTextLine.self).enumerated())
      .dropFirst()
      + Array(
        tables.records(LDTXWebWidgetTableTextShadow, as: LDTXWebWidgetTextLine.self).enumerated()
      ).dropFirst()
    for (index, line) in lines {
      let units = strings[Int(line.text)].utf16.count
      var total = 0
      for glyph in glyphs[Int(line.glyphFirst)..<Int(line.glyphFirst + line.glyphCount)] {
        total += Int(glyph.length)
      }
      guard total <= units else { throw WebWidgetWireError.glyphsExceedLine(index: index) }
    }
    var raw = tables.raw
    let count = ldtx_web_widget_tables_flatten(&raw, nil, 0)
    var items = [LDTXWebWidgetItem](repeating: .init(), count: count)
    items.withUnsafeMutableBufferPointer {
      _ = ldtx_web_widget_tables_flatten(&raw, $0.baseAddress, $0.count)
    }
    // Items of kind paint name their record, which becomes the list's painting.
    var paints: [WebWidgetPaint] = []
    items = items.compactMap { item in
      guard item.kind == UInt8(LDTXWebWidgetItemKindPaint.rawValue) else { return item }
      guard
        let paint = WebWidgetPaint(
          tag: item.tag, index: Int(item.source), tables: tables, strings: strings)
      else { return nil }
      var item = item
      item.source = UInt32(paints.count)
      paints.append(paint)
      return item
    }
    list = WebWidgetDisplayList()
    list.items = items
    list.paints = paints
    list.glyphs = Array(glyphs)
    list.strings = strings
    list.stringTableByteCount = stringBytes
    list.canvasColor = raw.canvasColor
  }

  /// The number of iframe elements in the frame, hidden ones included.
  var frameCount: Int { Int(tables.raw.frameCount) }

  /// The frames whose iframe is visible, by index.
  var visibleFrames: Set<Int> {
    Set(
      list.items.lazy.filter {
        $0.kind == UInt8(LDTXWebWidgetItemKindFrame.rawValue) && $0.visible != 0
      }.map { Int($0.source) })
  }
}
