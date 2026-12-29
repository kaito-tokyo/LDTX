// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Twitch's Broadcast Performance Metrics: three user-data-unregistered SEI messages (payload
/// type 5) Enhanced Broadcasting sends before every IDR of every track.
///
/// - Timestamps (TS) carries wall-clock times of a frame's stages as RFC 3339 strings.
/// - Session metrics (SM) carries Canvas frame counters for the whole broadcast.
/// - Encoded rendition metrics (ERM) carries the track's encoder counters.
///
/// Counters are differences since the previous IDR of the same track, and zero at its first.
public enum TwitchBroadcastPerformanceMetrics {
  public enum Event: UInt8, Sendable {
    case compositionTime = 1
    case frameEncodeRequest = 2
    case frameEncodeRequestComplete = 3
    case packetInterleaveRequest = 4
  }

  /// Canvas frame counters, cumulative from the start of the broadcast.
  public struct SessionCounters: Equatable, Sendable {
    public var rendered: UInt32
    public var lagged: UInt32
    public var dropped: UInt32
    public var output: UInt32

    public init(rendered: UInt32 = 0, lagged: UInt32 = 0, dropped: UInt32 = 0, output: UInt32 = 0) {
      self.rendered = rendered
      self.lagged = lagged
      self.dropped = dropped
      self.output = output
    }

    func subtracting(_ other: SessionCounters) -> SessionCounters {
      SessionCounters(
        rendered: rendered &- other.rendered, lagged: lagged &- other.lagged,
        dropped: dropped &- other.dropped, output: output &- other.output)
    }
  }

  /// One track's encoder counters, cumulative from the start of the broadcast.
  public struct RenditionCounters: Equatable, Sendable {
    public var input: UInt32
    public var skipped: UInt32
    public var output: UInt32

    public init(input: UInt32 = 0, skipped: UInt32 = 0, output: UInt32 = 0) {
      self.input = input
      self.skipped = skipped
      self.output = output
    }

    func subtracting(_ other: RenditionCounters) -> RenditionCounters {
      RenditionCounters(
        input: input &- other.input, skipped: skipped &- other.skipped,
        output: output &- other.output)
    }
  }

  static let timestampsUUID = uuid("0aecffe752724e2fa62fd19cd61a93b5")
  static let sessionMetricsUUID = uuid("ca60e71c6a8b4388a377151df7bf8ac2")
  static let renditionMetricsUUID = uuid("f1fbc1d5101e4fb5a61eb8ce3c07b8c0")

  /// Insert the three length-prefixed SEIs immediately before the first IDR slice.
  /// VideoToolbox can put its own SEI at the head of the access unit. Keep those NALs
  /// in place, and leave the shared encoder sample untouched for the other destinations.
  public static func inserting(
    _ metrics: Data, into accessUnit: Data, nalUnitHeaderLength: Int
  ) -> Data? {
    // seiNALUnits writes four-byte AVCC lengths.
    guard nalUnitHeaderLength == 4 else { return nil }
    var offset = accessUnit.startIndex
    var firstIDR: Data.Index?
    while offset < accessUnit.endIndex {
      guard accessUnit.endIndex - offset >= 4 else { return nil }
      let length = accessUnit[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
      guard length > 0, length <= accessUnit.endIndex - offset - 4 else { return nil }
      if firstIDR == nil, accessUnit[offset + 4] & 0x1f == 5 { firstIDR = offset }
      offset += 4 + length
    }
    guard let firstIDR else { return nil }
    var result = accessUnit
    result.insert(contentsOf: metrics, at: firstIDR)
    return result
  }

  /// The three SEI NAL units, each with a 4-byte big-endian length prefix as in AVCC samples.
  ///
  /// `timestamps` lists the frame's known stages in order; the packet interleave request time
  /// also stamps the counter messages.
  public static func seiNALUnits(
    timestamps: [(Event, Date)],
    packetInterleaveRequest: Date,
    session: SessionCounters,
    rendition: RenditionCounters
  ) -> Data {
    let stamps = (timestamps + [(.packetInterleaveRequest, packetInterleaveRequest)])
      .map { timestamp($0.1, event: $0.0) }
    let pir = timestamp(packetInterleaveRequest, event: .packetInterleaveRequest)
    return seiNALUnit(
      payload: timestampsUUID + Data([UInt8(stamps.count - 1)]) + stamps.reduce(Data(), +))
      + seiNALUnit(
        payload: counters(
          sessionMetricsUUID, pir: pir,
          [session.rendered, session.lagged, session.dropped, session.output]))
      + seiNALUnit(
        payload: counters(
          renditionMetricsUUID, pir: pir,
          [rendition.input, rendition.skipped, rendition.output]))
  }

  /// A UTC RFC 3339 time with milliseconds, NUL-terminated, after a format byte and the event.
  static func timestamp(_ date: Date, event: Event) -> Data {
    Data([1, event.rawValue]) + Data(rfc3339String(date).utf8) + Data([0])
  }

  static func rfc3339String(_ date: Date) -> String {
    date.formatted(
      Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
  }

  private static func counters(_ uuid: Data, pir: Data, _ values: [UInt32]) -> Data {
    // One timestamp (count - 1 = 0), then the counters tagged from 1.
    var payload = uuid + Data([0]) + pir + Data([UInt8(values.count - 1)])
    for (index, value) in values.enumerated() {
      payload.append(UInt8(index + 1))
      payload.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
    }
    return payload
  }

  /// A user-data-unregistered SEI NAL unit with emulation prevention and a length prefix.
  static func seiNALUnit(payload: Data) -> Data {
    var rbsp = Data([5])
    var size = payload.count
    while size >= 255 {
      rbsp.append(0xFF)
      size -= 255
    }
    rbsp.append(UInt8(size))
    rbsp.append(payload)
    rbsp.append(0x80)
    let nal = Data([0x06]) + emulationPrevented(rbsp)
    return withUnsafeBytes(of: UInt32(nal.count).bigEndian, { Data($0) }) + nal
  }

  static func emulationPrevented(_ rbsp: Data) -> Data {
    var output = Data()
    output.reserveCapacity(rbsp.count + rbsp.count / 64)
    var zeros = 0
    for byte in rbsp {
      if zeros >= 2, byte <= 3 {
        output.append(3)
        zeros = 0
      }
      output.append(byte)
      zeros = byte == 0 ? zeros + 1 : 0
    }
    return output
  }

  private static func uuid(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      data.append(UInt8(hex[index..<next], radix: 16)!)
      index = next
    }
    return data
  }
}

/// Keeps each track's previous counters so every IDR reports the change since the last one.
public struct TwitchBroadcastPerformanceMetricsTracker: Sendable {
  private var previousSession: [Int: TwitchBroadcastPerformanceMetrics.SessionCounters] = [:]
  private var previousRendition: [Int: TwitchBroadcastPerformanceMetrics.RenditionCounters] = [:]

  public init() {}

  /// The SEI NAL units for an IDR of `trackID`, given cumulative counters.
  public mutating func seiNALUnits(
    trackID: Int,
    timestamps: [(TwitchBroadcastPerformanceMetrics.Event, Date)],
    packetInterleaveRequest: Date,
    session: TwitchBroadcastPerformanceMetrics.SessionCounters,
    rendition: TwitchBroadcastPerformanceMetrics.RenditionCounters
  ) -> Data {
    let sessionDelta = previousSession[trackID].map { session.subtracting($0) } ?? .init()
    let renditionDelta = previousRendition[trackID].map { rendition.subtracting($0) } ?? .init()
    previousSession[trackID] = session
    previousRendition[trackID] = rendition
    return TwitchBroadcastPerformanceMetrics.seiNALUnits(
      timestamps: timestamps, packetInterleaveRequest: packetInterleaveRequest,
      session: sessionDelta, rendition: renditionDelta)
  }
}
