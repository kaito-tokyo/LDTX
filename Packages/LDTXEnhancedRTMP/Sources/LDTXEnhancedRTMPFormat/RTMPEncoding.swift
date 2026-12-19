// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// An AMF0 value, as RTMP commands and FLV script data carry it.
public enum AMF0Value: Sendable {
  case number(Double)
  case boolean(Bool)
  case string(String)
  case object([(String, AMF0Value)])
  case ecmaArray([(String, AMF0Value)])
  case strictArray([AMF0Value])
  case null
}

extension AMF0Value: Equatable {
  public static func == (lhs: AMF0Value, rhs: AMF0Value) -> Bool {
    switch (lhs, rhs) {
    case (.number(let lhs), .number(let rhs)): lhs == rhs
    case (.boolean(let lhs), .boolean(let rhs)): lhs == rhs
    case (.string(let lhs), .string(let rhs)): lhs == rhs
    case (.object(let lhs), .object(let rhs)), (.ecmaArray(let lhs), .ecmaArray(let rhs)):
      lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    case (.strictArray(let lhs), .strictArray(let rhs)): lhs == rhs
    case (.null, .null): true
    default: false
    }
  }
}

public enum AMF0Encoder {
  public static func encode(_ values: [AMF0Value]) -> Data {
    values.reduce(into: Data()) { $0.append(encode($1)) }
  }

  public static func encode(_ value: AMF0Value) -> Data {
    var data = Data()
    switch value {
    case .number(let number):
      data.append(0)
      var bits = number.bitPattern.bigEndian
      withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    case .boolean(let value):
      data.append(contentsOf: [1, value ? 1 : 0])
    case .string(let string):
      let bytes = Data(string.utf8)
      data.append(2)
      data.appendUInt16(UInt16(clamping: bytes.count))
      data.append(bytes.prefix(Int(UInt16.max)))
    case .object(let entries):
      data.append(3)
      for (key, value) in entries {
        let bytes = Data(key.utf8)
        data.appendUInt16(UInt16(clamping: bytes.count))
        data.append(bytes.prefix(Int(UInt16.max)))
        data.append(encode(value))
      }
      data.append(contentsOf: [0, 0, 9])
    case .ecmaArray(let entries):
      data.append(8)
      data.appendUInt32(UInt32(clamping: entries.count))
      for (key, value) in entries {
        let bytes = Data(key.utf8)
        data.appendUInt16(UInt16(clamping: bytes.count))
        data.append(bytes.prefix(Int(UInt16.max)))
        data.append(encode(value))
      }
      data.append(contentsOf: [0, 0, 9])
    case .strictArray(let values):
      data.append(10)
      data.appendUInt32(UInt32(clamping: values.count))
      for value in values.prefix(Int(UInt32.max)) { data.append(encode(value)) }
    case .null:
      data.append(5)
    }
    return data
  }
}

public enum AMF0Decoder {
  public static func decode(_ data: Data) -> [AMF0Value]? {
    var offset = 0
    var values: [AMF0Value] = []
    while offset < data.count {
      guard let value = decodeValue(data, offset: &offset) else { return nil }
      values.append(value)
    }
    return values
  }

  private static func decodeValue(_ data: Data, offset: inout Int) -> AMF0Value? {
    guard offset < data.count else { return nil }
    let marker = data[offset]
    offset += 1
    switch marker {
    case 0:
      guard data.count >= offset + 8 else { return nil }
      let bits = data[offset..<(offset + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
      offset += 8
      return .number(Double(bitPattern: bits))
    case 1:
      guard offset < data.count else { return nil }
      defer { offset += 1 }
      return .boolean(data[offset] != 0)
    case 2:
      guard let string = decodeString(data, offset: &offset) else { return nil }
      return .string(string)
    case 3:
      guard let entries = decodeObject(data, offset: &offset) else { return nil }
      return .object(entries)
    case 5, 6:
      return .null
    case 8:
      // The associative count is a hint; the entries end with the object end marker.
      guard data.count >= offset + 4 else { return nil }
      offset += 4
      guard let entries = decodeObject(data, offset: &offset) else { return nil }
      return .ecmaArray(entries)
    case 10:
      guard data.count >= offset + 4 else { return nil }
      let count = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      offset += 4
      // Every value takes at least one byte, which bounds a count that lies.
      guard count <= data.count - offset else { return nil }
      var values: [AMF0Value] = []
      values.reserveCapacity(count)
      for _ in 0..<count {
        guard let value = decodeValue(data, offset: &offset) else { return nil }
        values.append(value)
      }
      return .strictArray(values)
    default:
      return nil
    }
  }

  private static func decodeObject(
    _ data: Data, offset: inout Int
  ) -> [(String, AMF0Value)]? {
    var entries: [(String, AMF0Value)] = []
    while true {
      guard data.count >= offset + 3 else { return nil }
      if data[offset] == 0, data[offset + 1] == 0, data[offset + 2] == 9 {
        offset += 3
        return entries
      }
      guard let key = decodeString(data, offset: &offset),
        let value = decodeValue(data, offset: &offset)
      else { return nil }
      entries.append((key, value))
    }
  }

  private static func decodeString(_ data: Data, offset: inout Int) -> String? {
    guard data.count >= offset + 2 else { return nil }
    let length = Int(data[offset]) << 8 | Int(data[offset + 1])
    offset += 2
    guard data.count >= offset + length,
      let string = String(data: data[offset..<(offset + length)], encoding: .utf8)
    else { return nil }
    offset += length
    return string
  }
}

/// A complete RTMP message reassembled from its chunks.
public struct RTMPMessage: Equatable, Sendable {
  public var typeID: UInt8
  public var streamID: UInt32
  public var timestamp: UInt32
  public var payload: Data

  public init(typeID: UInt8, streamID: UInt32, timestamp: UInt32, payload: Data) {
    self.typeID = typeID
    self.streamID = streamID
    self.timestamp = timestamp
    self.payload = payload
  }
}

/// Reassembles RTMP messages from a received byte stream, following Set Chunk Size.
public struct RTMPChunkDecoder: Sendable {
  private struct ChunkState: Sendable {
    var timestamp: UInt32
    var timestampDelta: UInt32
    var messageLength: Int
    var typeID: UInt8
    var streamID: UInt32
    var usesExtendedTimestamp: Bool
    var payload: Data
  }

  /// Received bytes; those before `readOffset` are already decoded. Offsets are absolute
  /// positions in `buffer`, whose start index is always zero.
  private var buffer = Data()
  private var readOffset = 0
  private var states: [Int: ChunkState] = [:]
  public private(set) var chunkSize = 128

  public init() {}

  public mutating func append(_ data: Data) throws(RTMPFormatError) -> [RTMPMessage] {
    buffer.append(data)
    var messages: [RTMPMessage] = []
    defer { compactBuffer() }
    while let result = try decodeChunk() {
      guard let message = result else { continue }
      if message.typeID == 1, let size = Self.uint32(message.payload, at: 0) {
        let value = Int(size & 0x7FFF_FFFF)
        guard value > 0 else { throw .invalidChunkSize }
        chunkSize = value
      }
      messages.append(message)
    }
    return messages
  }

  private mutating func decodeChunk() throws(RTMPFormatError) -> RTMPMessage?? {
    guard buffer.count > readOffset else { return nil }
    var offset = readOffset
    let first = buffer[offset]
    offset += 1
    let format = Int(first >> 6)
    var chunkStreamID = Int(first & 0x3F)
    if chunkStreamID == 0 {
      guard buffer.count >= offset + 1 else { return nil }
      chunkStreamID = 64 + Int(buffer[offset])
      offset += 1
    } else if chunkStreamID == 1 {
      guard buffer.count >= offset + 2 else { return nil }
      chunkStreamID = 64 + Int(buffer[offset]) + Int(buffer[offset + 1]) * 256
      offset += 2
    }

    let previous = states[chunkStreamID]
    var state: ChunkState
    switch format {
    case 0:
      guard buffer.count >= offset + 11 else { return nil }
      let timestampField = Self.uint24(buffer, at: offset)!
      let length = Int(Self.uint24(buffer, at: offset + 3)!)
      let typeID = buffer[offset + 6]
      let streamID = Self.littleEndianUInt32(buffer, at: offset + 7)!
      offset += 11
      let extended = timestampField == 0x00FF_FFFF
      var timestamp = timestampField
      if extended {
        guard buffer.count >= offset + 4 else { return nil }
        timestamp = Self.uint32(buffer, at: offset)!
        offset += 4
      }
      state = ChunkState(
        timestamp: timestamp, timestampDelta: 0, messageLength: length, typeID: typeID,
        streamID: streamID, usesExtendedTimestamp: extended, payload: Data())
    case 1:
      guard buffer.count >= offset + 7 else { return nil }
      guard let previous else { throw .invalidChunkHeader }
      let deltaField = Self.uint24(buffer, at: offset)!
      let length = Int(Self.uint24(buffer, at: offset + 3)!)
      let typeID = buffer[offset + 6]
      offset += 7
      let extended = deltaField == 0x00FF_FFFF
      var delta = deltaField
      if extended {
        guard buffer.count >= offset + 4 else { return nil }
        delta = Self.uint32(buffer, at: offset)!
        offset += 4
      }
      state = ChunkState(
        timestamp: previous.timestamp &+ delta, timestampDelta: delta, messageLength: length,
        typeID: typeID, streamID: previous.streamID, usesExtendedTimestamp: extended,
        payload: Data())
    case 2:
      guard buffer.count >= offset + 3 else { return nil }
      guard let previous else { throw .invalidChunkHeader }
      let deltaField = Self.uint24(buffer, at: offset)!
      offset += 3
      let extended = deltaField == 0x00FF_FFFF
      var delta = deltaField
      if extended {
        guard buffer.count >= offset + 4 else { return nil }
        delta = Self.uint32(buffer, at: offset)!
        offset += 4
      }
      state = previous
      state.timestamp = previous.timestamp &+ delta
      state.timestampDelta = delta
      state.usesExtendedTimestamp = extended
      state.payload = Data()
    case 3:
      guard let previous else { throw .invalidChunkHeader }
      state = previous
      if previous.payload.count == previous.messageLength {
        state.timestamp = previous.timestamp &+ previous.timestampDelta
        state.payload = Data()
      }
      if state.usesExtendedTimestamp {
        guard buffer.count >= offset + 4 else { return nil }
        offset += 4
      }
    default:
      throw .invalidChunkHeader
    }

    guard state.messageLength >= state.payload.count else {
      throw .invalidChunkLength
    }
    let count = min(chunkSize, state.messageLength - state.payload.count)
    guard buffer.count >= offset + count else { return nil }
    if count > 0 { state.payload.append(buffer[offset..<(offset + count)]) }
    readOffset = offset + count
    states[chunkStreamID] = state
    guard state.payload.count == state.messageLength else { return .some(nil) }
    return .some(
      RTMPMessage(
        typeID: state.typeID, streamID: state.streamID, timestamp: state.timestamp,
        payload: state.payload))
  }

  /// Drops decoded bytes once they are at least half the buffer, so each byte is copied a
  /// bounded number of times however the stream is split.
  private mutating func compactBuffer() {
    if readOffset == buffer.count {
      buffer.removeAll(keepingCapacity: true)
      readOffset = 0
    } else if readOffset >= 4_096, readOffset * 2 >= buffer.count {
      buffer = Data(buffer[readOffset...])
      readOffset = 0
    }
  }

  private static func uint24(_ data: Data, at offset: Int) -> UInt32? {
    guard offset >= 0, data.count >= offset + 3 else { return nil }
    return data[offset..<(offset + 3)].reduce(0) { ($0 << 8) | UInt32($1) }
  }

  private static func uint32(_ data: Data, at offset: Int) -> UInt32? {
    guard offset >= 0, data.count >= offset + 4 else { return nil }
    return data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | UInt32($1) }
  }

  private static func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32? {
    guard offset >= 0, data.count >= offset + 4 else { return nil }
    return UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
      | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
  }
}

/// Splits RTMP messages into chunks: a type 0 header, then type 3 continuations.
public struct RTMPChunkEncoder: Sendable {
  public var chunkSize: Int

  public init(chunkSize: Int = 128) {
    self.chunkSize = chunkSize
  }

  public func encode(
    chunkStreamID: UInt8,
    messageTypeID: UInt8,
    messageStreamID: UInt32,
    timestamp: UInt32,
    payload: Data
  ) throws(RTMPFormatError) -> Data {
    precondition((2...63).contains(chunkStreamID))
    guard payload.count <= 0x00FF_FFFF else {
      throw .messageTooLong
    }
    let usesExtendedTimestamp = timestamp >= 0x00FF_FFFF
    var output = Data()
    var offset = 0
    var first = true
    repeat {
      output.append((first ? 0 : 3) << 6 | chunkStreamID)
      if first {
        output.appendUInt24(usesExtendedTimestamp ? 0x00FF_FFFF : timestamp)
        output.appendUInt24(UInt32(payload.count))
        output.append(messageTypeID)
        output.appendLittleEndianUInt32(messageStreamID)
      }
      if usesExtendedTimestamp { output.appendUInt32(timestamp) }
      let count = min(chunkSize, payload.count - offset)
      if count > 0 { output.append(payload[offset..<(offset + count)]) }
      offset += count
      first = false
    } while offset < payload.count
    return output
  }
}
