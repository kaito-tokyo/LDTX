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

  public init() {}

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
  init(payload: String, byteLength: Int, strings: [String]) throws {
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
    try self.init(bytes: bytes[0..<byteLength], strings: strings)
  }

  init(bytes: ArraySlice<UInt8>, strings: [String]) throws {
    var header = LDTXWebWidgetWireHeader()
    let status = bytes.withUnsafeBufferPointer { b in
      ldtx_web_widget_wire_read_header(b.baseAddress, b.count, &header)
    }
    guard status == 0, strings.count < Int(LDTX_WEB_WIDGET_NO_STRING) else {
      throw WebWidgetWireError.malformedPayload
    }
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
    list.canvasColor =
      header.canvasColor == LDTX_WEB_WIDGET_NO_STRING
      ? nil : strings[Int(header.canvasColor)]
    self.list = list
    self.frames = frames
  }
}
