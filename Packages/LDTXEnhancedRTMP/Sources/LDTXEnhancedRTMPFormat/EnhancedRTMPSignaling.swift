// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A FourCC codec identifier, such as `avc1` or `mp4a`.
public struct FourCC: Sendable, Hashable, CustomStringConvertible {
  public static let avc1 = FourCC(uncheckedCode: "avc1")
  public static let mp4a = FourCC(uncheckedCode: "mp4a")

  /// The four ASCII characters.
  public let code: String

  /// Fails unless `code` is exactly four ASCII characters.
  public init?(_ code: String) {
    guard code.utf8.count == 4, code.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
    self.code = code
  }

  private init(uncheckedCode: String) {
    code = uncheckedCode
  }

  /// The big-endian number of the four bytes, which `onMetaData` uses as `videocodecid` or
  /// `audiocodecid` when FourCC signals the codec ("Opus" is 1332770163).
  public var metadataNumber: Double {
    Double(code.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
  }

  public var description: String { code }
}

/// The capability flags of a codec in `videoFourCcInfoMap` or `audioFourCcInfoMap`.
public struct FourCCInfoMask: OptionSet, Sendable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let canDecode = FourCCInfoMask(rawValue: 0x01)
  public static let canEncode = FourCCInfoMask(rawValue: 0x02)
  public static let canForward = FourCCInfoMask(rawValue: 0x04)
}

/// The extended capabilities a `connect` command declares in `capsEx`.
public struct CapsExMask: OptionSet, Sendable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }

  public static let reconnect = CapsExMask(rawValue: 0x01)
  public static let multitrack = CapsExMask(rawValue: 0x02)
  public static let modEx = CapsExMask(rawValue: 0x04)
  public static let timestampNanoOffset = CapsExMask(rawValue: 0x08)
}

/// What a client declares in the enhanced `connect` command object.
public struct EnhancedRTMPCapabilities: Sendable, Equatable {
  public var videoFourCCs: [(FourCC, FourCCInfoMask)]
  public var audioFourCCs: [(FourCC, FourCCInfoMask)]
  public var capsEx: CapsExMask

  public init(
    videoFourCCs: [(FourCC, FourCCInfoMask)] = [],
    audioFourCCs: [(FourCC, FourCCInfoMask)] = [],
    capsEx: CapsExMask = []
  ) {
    self.videoFourCCs = videoFourCCs
    self.audioFourCCs = audioFourCCs
    self.capsEx = capsEx
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.videoFourCCs.elementsEqual(rhs.videoFourCCs) { $0 == $1 }
      && lhs.audioFourCCs.elementsEqual(rhs.audioFourCCs) { $0 == $1 }
      && lhs.capsEx == rhs.capsEx
  }

  /// The properties to append to the `connect` command object. `fourCcList` is written beside
  /// the info maps because servers written for the original E-RTMP read only the list; the
  /// specification recommends that servers read both. Empty parts are left out.
  public var connectProperties: [(String, AMF0Value)] {
    var properties: [(String, AMF0Value)] = []
    let all = videoFourCCs + audioFourCCs
    if !all.isEmpty {
      properties.append(("fourCcList", .strictArray(all.map { .string($0.0.code) })))
    }
    if !videoFourCCs.isEmpty {
      properties.append(("videoFourCcInfoMap", Self.infoMap(videoFourCCs)))
    }
    if !audioFourCCs.isEmpty {
      properties.append(("audioFourCcInfoMap", Self.infoMap(audioFourCCs)))
    }
    if !capsEx.isEmpty {
      properties.append(("capsEx", .number(Double(capsEx.rawValue))))
    }
    return properties
  }

  private static func infoMap(_ entries: [(FourCC, FourCCInfoMask)]) -> AMF0Value {
    .object(entries.map { ($0.0.code, .number(Double($0.1.rawValue))) })
  }
}

/// `onMetaData` properties of the multitrack extension.
public enum FLVTrackMetadata {
  /// A `videoTrackIdInfoMap` or `audioTrackIdInfoMap` value: one object per non-default track,
  /// keyed by its trackId in decimal.
  public static func trackIdInfoMap(
    _ tracks: [(trackID: UInt8, properties: [(String, AMF0Value)])]
  ) -> AMF0Value {
    .object(tracks.map { (String($0.trackID), .object($0.properties)) })
  }
}
