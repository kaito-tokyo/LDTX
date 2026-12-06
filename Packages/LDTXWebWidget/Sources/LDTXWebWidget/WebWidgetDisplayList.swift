// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
public import LDTXWebWidgetWire

/// One output frame of a web widget: flat item and glyph arrays in canvas pixels, ready to copy
/// into GPU buffers, and the string table their indices refer to.
public struct WebWidgetDisplayList: Sendable {
  /// Items in paint order, child frames' items after their parent's.
  public internal(set) var items: [LDTXWebWidgetItem] = []
  public internal(set) var glyphs: [LDTXWebWidgetGlyph] = []
  public internal(set) var strings: [String] = []
  /// The top frame's canvas background as a CSS color, if any.
  public internal(set) var canvasColor: String?
  /// The size of `strings` in bytes, counted as two bytes per UTF-16 code unit.
  public internal(set) var stringTableByteCount = 0

  public init() {}

  /// Makes a display list directly, as for drawing fixed lists in tests. String indices must be
  /// valid for `strings`, and glyph ranges for `glyphs`.
  public init(
    items: [LDTXWebWidgetItem], glyphs: [LDTXWebWidgetGlyph] = [], strings: [String] = [],
    canvasColor: String? = nil
  ) {
    self.items = items
    self.glyphs = glyphs
    self.strings = strings
    self.canvasColor = canvasColor
    stringTableByteCount = WebWidgetCaptureLimits.byteCount(of: strings)
  }

  /// The string at `index`, or nil for `LDTX_WEB_WIDGET_NO_STRING`.
  public func string(_ index: UInt32) -> String? {
    index == LDTX_WEB_WIDGET_NO_STRING ? nil : strings[Int(index)]
  }

  /// Appends a child frame's list in the space of its iframe in this list's frame.
  mutating func embed(_ child: WebWidgetDisplayList, at embedding: LDTXWebWidgetFrameEmbedding) {
    var childItems = child.items
    var embedding = embedding
    childItems.withUnsafeMutableBufferPointer { buffer in
      ldtx_web_widget_items_embed(
        buffer.baseAddress, buffer.count, &embedding, UInt32(strings.count), UInt32(glyphs.count))
    }
    items += childItems
    glyphs += child.glyphs
    strings += child.strings
    stringTableByteCount += child.stringTableByteCount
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
  case glyphsExceedLine(item: Int)
}

/// A decoded frame capture: the frame's own display list and where each of its iframes sits.
struct WebWidgetFrameCapture {
  var list: WebWidgetDisplayList
  var frames: [LDTXWebWidgetFrameEmbedding]

  /// Decodes a capture.js payload: `byteLength` bytes packed into UTF-16 code units.
  /// The string table is checked against `limits` before the payload is copied.
  init(
    payload: String, byteLength: Int, strings: [String],
    limits: WebWidgetCaptureLimits = .init()
  ) throws {
    let stringBytes = WebWidgetCaptureLimits.byteCount(of: strings)
    guard stringBytes <= limits.maximumStringTableByteCount else {
      throw WebWidgetError.captureTooLarge
    }
    try self.init(
      bytes: Self.bytes(payload: payload, byteLength: byteLength), strings: strings,
      limits: limits, stringBytes: stringBytes)
  }

  /// The `byteLength` bytes packed into a capture.js payload's UTF-16 code units.
  static func bytes(payload: String, byteLength: Int) throws -> ArraySlice<UInt8> {
    let units = payload.utf16.count
    guard byteLength >= 0, byteLength <= units * 2, byteLength + 1 >= units * 2 else {
      throw WebWidgetWireError.malformedPayload
    }
    var bytes = [UInt8](repeating: 0, count: units * 2)
    bytes.withUnsafeMutableBytes { raw in
      (payload as NSString).getCharacters(
        raw.baseAddress!.assumingMemoryBound(to: unichar.self),
        range: NSRange(location: 0, length: units))
    }
    return bytes[0..<byteLength]
  }

  /// Whether `bytes` is a delta rather than a whole list.
  static func isDelta(_ bytes: ArraySlice<UInt8>) -> Bool {
    bytes.withUnsafeBufferPointer { ldtx_web_widget_wire_is_delta($0.baseAddress, $0.count) != 0 }
  }

  /// Applies a delta made against this capture: new maps and opacity for some items and
  /// frames. On malformed input nothing changes.
  mutating func apply(delta bytes: ArraySlice<UInt8>) throws {
    let status = bytes.withUnsafeBufferPointer { b in
      list.items.withUnsafeMutableBufferPointer { i in
        frames.withUnsafeMutableBufferPointer { f in
          ldtx_web_widget_wire_apply_delta(
            b.baseAddress, b.count, i.baseAddress, i.count, f.baseAddress, f.count)
        }
      }
    }
    guard status == 0 else { throw WebWidgetWireError.malformedPayload }
  }

  /// Decodes a wire payload. Header counts and the string table are checked against `limits`
  /// before any array is allocated for them.
  init(
    bytes: ArraySlice<UInt8>, strings: [String], limits: WebWidgetCaptureLimits = .init(),
    stringBytes: Int? = nil
  ) throws {
    let stringBytes = stringBytes ?? WebWidgetCaptureLimits.byteCount(of: strings)
    var header = LDTXWebWidgetWireHeader()
    let status = bytes.withUnsafeBufferPointer { b in
      ldtx_web_widget_wire_read_header(b.baseAddress, b.count, &header)
    }
    guard status == 0, strings.count < Int(LDTX_WEB_WIDGET_NO_STRING) else {
      throw WebWidgetWireError.malformedPayload
    }
    guard
      limits.admits(
        itemCount: Int(header.itemCount), glyphCount: Int(header.glyphCount),
        stringTableByteCount: stringBytes)
    else { throw WebWidgetError.captureTooLarge }
    var items = [LDTXWebWidgetItem](repeating: .init(), count: Int(header.itemCount))
    var glyphs = [LDTXWebWidgetGlyph](repeating: .init(), count: Int(header.glyphCount))
    var frames = [LDTXWebWidgetFrameEmbedding](repeating: .init(), count: Int(header.frameCount))
    let decoded = bytes.withUnsafeBufferPointer { b in
      items.withUnsafeMutableBufferPointer { i in
        glyphs.withUnsafeMutableBufferPointer { g in
          frames.withUnsafeMutableBufferPointer { f in
            ldtx_web_widget_wire_decode(
              b.baseAddress, b.count, UInt32(strings.count), i.baseAddress, i.count, g.baseAddress,
              g.count, f.baseAddress, f.count)
          }
        }
      }
    }
    guard decoded == 0 else { throw WebWidgetWireError.malformedPayload }
    // Renderers slice each line's text by glyph lengths, so the lengths must fit the line.
    for (index, item) in items.enumerated()
    where item.kind == UInt8(LDTXWebWidgetItemKindText.rawValue) {
      let units =
        item.source == LDTX_WEB_WIDGET_NO_STRING
        ? 0 : strings[Int(item.source)].utf16.count
      var total = 0
      for glyph in glyphs[Int(item.glyphStart)..<Int(item.glyphStart + item.glyphCount)] {
        total += Int(glyph.length)
      }
      guard total <= units else { throw WebWidgetWireError.glyphsExceedLine(item: index) }
    }
    var list = WebWidgetDisplayList()
    list.items = items
    list.glyphs = glyphs
    list.strings = strings
    list.stringTableByteCount = stringBytes
    list.canvasColor =
      header.canvasColor == LDTX_WEB_WIDGET_NO_STRING
      ? nil : strings[Int(header.canvasColor)]
    self.list = list
    self.frames = frames
  }
}
