// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The editable output document. Preserve the distinction between missing settings
/// and a present message with no fields, including when migrating from protobuf.
struct WorkspaceOutputSettingsJSON: Codable {
  static let fileName = "output_settings.json"
  static let legacyFileName = "output_settings.pb"

  let externalID: UUID
  let settings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4

  private enum Root: String, CodingKey { case externalID, recording, youtube, twitch }
  private enum Recording: String, CodingKey { case enabled, landscape, portrait, customFields }
  private enum YouTube: String, CodingKey { case enabled, ingestMode }
  private enum Twitch: String, CodingKey {
    case enabled, canvas, mode, maximumVideoTracks, maximumAggregateBitrateKbps
  }

  private static let ingest: [Ldtx_Workspace_V4_YouTubeIngestMode: String] = [
    .unspecified: "unspecified", .landscapeRtmps: "landscapeRTMPS",
    .portraitRtmps: "portraitRTMPS", .dualRtmps: "dualRTMPS",
    .landscapeHls: "landscapeHLS", .portraitHls: "portraitHLS",
    .landscapeDash: "landscapeDASH", .portraitDash: "portraitDASH",
  ]
  private static let canvas: [Ldtx_Workspace_V4_TwitchCanvas: String] = [
    .unspecified: "unspecified", .landscape: "landscape", .portrait: "portrait",
  ]
  private static let mode: [Ldtx_Workspace_V4_TwitchBroadcastMode: String] = [
    .unspecified: "unspecified", .standard: "standard",
    .enhancedBroadcasting: "enhancedBroadcasting", .dualFormat: "dualFormat",
  ]

  init(externalID: UUID, settings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4) {
    self.externalID = externalID
    self.settings = settings
  }

  func encodedData() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(self) + Data([10])
  }

  func encode(to encoder: Encoder) throws {
    var root = encoder.container(keyedBy: Root.self)
    try root.encode(externalID.uuidString.lowercased(), forKey: .externalID)
    var recording = root.nestedContainer(keyedBy: Recording.self, forKey: .recording)
    let saved = settings.recordingSettings
    if let saved {
      try recording.encodeIfPresent(saved.recordsLandscape, forKey: .landscape)
      try recording.encodeIfPresent(saved.recordsPortrait, forKey: .portrait)
      try recording.encode(saved.customFields, forKey: .customFields)
    }
    // Only override the inferred switch for retained selections or unusual legacy states.
    let inferred: Bool? =
      saved?.recordsLandscape == true || saved?.recordsPortrait == true ? true : nil
    if settings.recordingEnabled != inferred {
      try recording.encode(settings.recordingEnabled, forKey: .enabled)
    }
    var youtube = root.nestedContainer(keyedBy: YouTube.self, forKey: .youtube)
    try youtube.encodeIfPresent(settings.youtubeEnabled, forKey: .enabled)
    if let saved = settings.youtubeSettings {
      try youtube.encodeName(saved.ingestMode, names: Self.ingest, forKey: .ingestMode)
    }
    var twitch = root.nestedContainer(keyedBy: Twitch.self, forKey: .twitch)
    try twitch.encodeIfPresent(settings.twitchEnabled, forKey: .enabled)
    if let saved = settings.twitchSettings {
      try twitch.encodeName(saved.mode, names: Self.mode, forKey: .mode)
      if let value = saved.canvas {
        try twitch.encodeName(value, names: Self.canvas, forKey: .canvas)
      }
      try twitch.encodeIfPresent(saved.maximumVideoTracks, forKey: .maximumVideoTracks)
      try twitch.encodeIfPresent(
        saved.maximumAggregateBitrateKbps, forKey: .maximumAggregateBitrateKbps)
    }
  }

  init(from decoder: Decoder) throws {
    let root = try decoder.checkedContainer(Root.self)
    externalID = try root.decode(UUID.self, forKey: .externalID)
    var value = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    let recording = try root.superDecoder(forKey: .recording).checkedContainer(Recording.self)
    let landscape = try recording.decodeIfPresent(Bool.self, forKey: .landscape)
    let portrait = try recording.decodeIfPresent(Bool.self, forKey: .portrait)
    if recording.contains(.enabled) {
      value.recordingEnabled = try recording.decodeIfPresent(Bool.self, forKey: .enabled)
    } else if landscape == true || portrait == true {
      value.recordingEnabled = true
    }
    if landscape != nil || portrait != nil || recording.contains(.customFields) {
      var saved = Ldtx_Workspace_V4_RecordingOutputSettings()
      saved.recordsLandscape = landscape
      saved.recordsPortrait = portrait
      saved.customFields =
        try recording.decodeIfPresent([String: String].self, forKey: .customFields) ?? [:]
      value.recordingSettings = saved
    }
    let youtube = try root.superDecoder(forKey: .youtube).checkedContainer(YouTube.self)
    value.youtubeEnabled = try youtube.decodeIfPresent(Bool.self, forKey: .enabled)
    if youtube.contains(.ingestMode) {
      var saved = Ldtx_Workspace_V4_YouTubeOutputSettings()
      saved.ingestMode = try youtube.decodeName(Self.ingest, forKey: .ingestMode)
      value.youtubeSettings = saved
    }
    let twitch = try root.superDecoder(forKey: .twitch).checkedContainer(Twitch.self)
    value.twitchEnabled = try twitch.decodeIfPresent(Bool.self, forKey: .enabled)
    if twitch.allKeys.contains(where: { $0 != .enabled }) {
      var saved = Ldtx_Workspace_V4_TwitchOutputSettings()
      saved.canvas = try twitch.decodeName(Self.canvas, forKey: .canvas)
      saved.mode = try twitch.decodeName(Self.mode, forKey: .mode)
      saved.maximumVideoTracks = try twitch.decodeIfPresent(
        UInt32.self, forKey: .maximumVideoTracks)
      saved.maximumAggregateBitrateKbps =
        try twitch.decodeIfPresent(UInt32.self, forKey: .maximumAggregateBitrateKbps)
      value.twitchSettings = saved
    }
    settings = value
  }
}

extension Decoder {
  /// Reject misspelled settings rather than silently discarding them on the next save.
  fileprivate func checkedContainer<K: CodingKey>(_ type: K.Type) throws -> KeyedDecodingContainer<
    K
  > {
    let keys = try container(keyedBy: OutputFieldKey.self)
    guard keys.allKeys.allSatisfy({ K(stringValue: $0.stringValue) != nil }) else {
      throw DecodingError.dataCorrupted(
        .init(codingPath: codingPath, debugDescription: "Unknown output setting."))
    }
    return try container(keyedBy: type)
  }
}

private struct OutputFieldKey: CodingKey {
  let stringValue: String
  var intValue: Int? { nil }
  init(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}

extension KeyedEncodingContainer {
  fileprivate mutating func encodeName<T: RawRepresentable>(
    _ value: T?, names: [T: String], forKey key: Key
  ) throws where T.RawValue == Int {
    guard let value else { return try encodeNil(forKey: key) }
    if let name = names[value] {
      try encode(name, forKey: key)
    } else {
      try encode(value.rawValue, forKey: key)
    }
  }
}

extension KeyedDecodingContainer {
  fileprivate func decodeName<T: RawRepresentable>(_ names: [T: String], forKey key: Key) throws
    -> T?
  where T.RawValue == Int {
    guard contains(key), try !decodeNil(forKey: key) else { return nil }
    if let raw = try? decode(Int32.self, forKey: key) {
      return T(rawValue: Int(raw))
    }
    let name = try decode(String.self, forKey: key)
    guard let match = names.first(where: { $0.value == name }) else {
      throw DecodingError.dataCorruptedError(
        forKey: key, in: self, debugDescription: "Unknown output option.")
    }
    return match.key
  }
}
