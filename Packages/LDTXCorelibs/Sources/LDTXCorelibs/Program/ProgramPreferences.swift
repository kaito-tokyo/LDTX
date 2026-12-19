// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

public struct ProgramPreferences: Codable, Equatable, Sendable {
  public static let minimumAudioChannelGainDecibels = -80.0
  public static let maximumAudioChannelGainDecibels = 20.0

  public static let minimumAudioChannelGain = pow(10.0, minimumAudioChannelGainDecibels / 20.0)
  public static let maximumAudioChannelGain = pow(10.0, maximumAudioChannelGainDecibels / 20.0)

  public var masterVolume: Double
  public var monitorVolume: Double
  public var isAudioSyncEnabled: Bool
  public var audioChannelGainsByName: [String: Double]
  public var videoHiddenByInputDeviceName: [String: Bool]
  public var audioMutedByInputDeviceName: [String: Bool]
  public var videoLayersByProgramName: [String: [VideoLayerPreference]]

  enum CodingKeys: String, CodingKey {
    case masterVolume, monitorVolume, isAudioSyncEnabled
    case audioChannelGainsByName
    case videoHiddenByInputDeviceName
    case audioMutedByInputDeviceName
    case videoLayersByProgramName
  }

  public init(
    masterVolume: Double = 1,
    monitorVolume: Double = 1,
    isAudioSyncEnabled: Bool = true,
    audioChannelGainsByName: [String: Double] = [:],
    videoHiddenByInputDeviceName: [String: Bool] = [:],
    audioMutedByInputDeviceName: [String: Bool] = [:],
    videoLayersByProgramName: [String: [VideoLayerPreference]] = [:]
  ) {
    self.masterVolume = masterVolume
    self.monitorVolume = monitorVolume
    self.isAudioSyncEnabled = isAudioSyncEnabled
    self.audioChannelGainsByName = audioChannelGainsByName
    self.videoHiddenByInputDeviceName = videoHiddenByInputDeviceName
    self.audioMutedByInputDeviceName = audioMutedByInputDeviceName
    self.videoLayersByProgramName = videoLayersByProgramName
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    masterVolume = try container.decodeIfPresent(Double.self, forKey: .masterVolume) ?? 1
    monitorVolume = try container.decodeIfPresent(Double.self, forKey: .monitorVolume) ?? 1
    isAudioSyncEnabled =
      try container.decodeIfPresent(Bool.self, forKey: .isAudioSyncEnabled) ?? true
    audioChannelGainsByName =
      try container.decodeIfPresent([String: Double].self, forKey: .audioChannelGainsByName) ?? [:]
    videoHiddenByInputDeviceName =
      try container.decodeIfPresent([String: Bool].self, forKey: .videoHiddenByInputDeviceName)
      ?? [:]
    audioMutedByInputDeviceName =
      try container.decodeIfPresent([String: Bool].self, forKey: .audioMutedByInputDeviceName)
      ?? [:]
    videoLayersByProgramName =
      try container.decodeIfPresent(
        [String: [VideoLayerPreference]].self,
        forKey: .videoLayersByProgramName
      ) ?? [:]
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(masterVolume, forKey: .masterVolume)
    try container.encode(monitorVolume, forKey: .monitorVolume)
    try container.encode(isAudioSyncEnabled, forKey: .isAudioSyncEnabled)
    try container.encode(audioChannelGainsByName, forKey: .audioChannelGainsByName)
    try container.encode(videoHiddenByInputDeviceName, forKey: .videoHiddenByInputDeviceName)
    try container.encode(audioMutedByInputDeviceName, forKey: .audioMutedByInputDeviceName)
    try container.encode(videoLayersByProgramName, forKey: .videoLayersByProgramName)
  }

  public func isVideoHidden(inputDeviceName: String) -> Bool {
    videoHiddenByInputDeviceName[Self.preferenceKey(forName: inputDeviceName)] ?? false
  }

  public mutating func setVideoHidden(_ hidden: Bool, inputDeviceName: String) {
    videoHiddenByInputDeviceName[Self.preferenceKey(forName: inputDeviceName)] = hidden
  }

  public func isAudioMuted(inputDeviceName: String) -> Bool {
    audioMutedByInputDeviceName[Self.preferenceKey(forName: inputDeviceName)] ?? false
  }

  public mutating func setAudioMuted(_ muted: Bool, inputDeviceName: String) {
    audioMutedByInputDeviceName[Self.preferenceKey(forName: inputDeviceName)] = muted
  }

  public mutating func renameInputDevice(from oldName: String, to newName: String) {
    let oldKey = Self.preferenceKey(forName: oldName)
    let newKey = Self.preferenceKey(forName: newName)
    guard oldKey != newKey else { return }
    if let value = videoHiddenByInputDeviceName.removeValue(forKey: oldKey) {
      if videoHiddenByInputDeviceName[newKey] != nil {
        videoHiddenByInputDeviceName.removeAll()
      } else {
        videoHiddenByInputDeviceName[newKey] = value
      }
    }
    if let value = audioMutedByInputDeviceName.removeValue(forKey: oldKey) {
      if audioMutedByInputDeviceName[newKey] != nil {
        // A destination key that is already present means persisted
        // mute state no longer has an unambiguous owner. Reset the
        // entire audio mute map rather than crashing during rename.
        audioMutedByInputDeviceName.removeAll()
      } else {
        audioMutedByInputDeviceName[newKey] = value
      }
    }
    renameVideoComponentReference(from: oldName, to: newName)
  }

  public mutating func removeInputDevice(named name: String) {
    videoHiddenByInputDeviceName.removeValue(forKey: Self.preferenceKey(forName: name))
    audioMutedByInputDeviceName.removeValue(forKey: Self.preferenceKey(forName: name))
    removeVideoComponentReference(named: name)
  }

  private static func preferenceKey(forName name: String) -> String {
    let hexadecimal = Array("0123456789ABCDEF".utf8)
    return String(
      decoding: name.utf8.flatMap { byte -> [UInt8] in
        let isUnreserved =
          (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
          || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x2E || byte == 0x5F
          || byte == 0x7E
        guard !isUnreserved else { return [byte] }
        return [0x25, hexadecimal[Int(byte >> 4)], hexadecimal[Int(byte & 0x0F)]]
      }, as: UTF8.self)
  }

  public func videoLayers(forProgramNamed name: String) -> [VideoLayerPreference] {
    videoLayersByProgramName[name] ?? []
  }

  public mutating func setVideoLayers(
    _ layers: [VideoLayerPreference], forProgramNamed name: String
  ) {
    videoLayersByProgramName[name] = layers
  }

  public func isVideoLayerHidden(componentName: String, programName: String) -> Bool {
    videoLayers(forProgramNamed: programName)
      .first(where: { $0.componentName == componentName })?
      .isHidden ?? false
  }

  public mutating func renameVideoComponentReference(from oldName: String, to newName: String) {
    for programName in Array(videoLayersByProgramName.keys) {
      videoLayersByProgramName[programName] = videoLayersByProgramName[programName]?.map { layer in
        guard layer.componentName == oldName else { return layer }
        var renamed = layer
        renamed.componentName = newName
        return renamed
      }
    }
  }

  public mutating func removeVideoComponentReference(named name: String) {
    for programName in Array(videoLayersByProgramName.keys) {
      videoLayersByProgramName[programName]?.removeAll { $0.componentName == name }
    }
  }

  public mutating func removeVideoComponentReference(
    named name: String,
    fromProgramNamed programName: String
  ) {
    videoLayersByProgramName[programName]?.removeAll { $0.componentName == name }
  }

  public mutating func renameProgramReference(from oldName: String, to newName: String) {
    guard let layers = videoLayersByProgramName.removeValue(forKey: oldName) else { return }
    videoLayersByProgramName[newName] = layers
  }

  public mutating func removeProgramReference(named name: String) {
    videoLayersByProgramName.removeValue(forKey: name)
  }

  public func audioChannelGain(
    for channel: ProgramAudioChannel, in composite: CompositeProgramDefinition
  ) -> Double {
    audioChannelGain(for: channel, in: composite.audioChannels)
  }

  public func audioChannelGain(
    for channel: ProgramAudioChannel, in audioChannels: [ProgramAudioChannel]
  ) -> Double {
    let key = audioChannels.audioChannelKey(for: channel)
    return Self.clampedAudioChannelGain(audioChannelGainsByName[key] ?? 1.0)
  }

  public var monitorMixPreferences: ProgramPreferences {
    var preferences = self
    preferences.masterVolume = monitorVolume
    preferences.audioMutedByInputDeviceName = [:]
    return preferences
  }

  public func outputAudioChannelGain(
    for channel: ProgramAudioChannel,
    in audioChannels: [ProgramAudioChannel]
  ) -> Double {
    if case .inputAudioDevice(let payload) = channel.component,
      let inputDeviceID = payload.inputDeviceID,
      isAudioMuted(inputDeviceName: inputDeviceID)
    {
      return 0
    }
    return audioChannelGain(for: channel, in: audioChannels)
      * Self.clampedAudioChannelGain(masterVolume)
  }

  public mutating func setAudioChannelGain(
    _ gain: Double,
    for channel: ProgramAudioChannel,
    in composite: CompositeProgramDefinition
  ) {
    setAudioChannelGain(gain, for: channel, in: composite.audioChannels)
  }

  public mutating func setAudioChannelGain(
    _ gain: Double,
    for channel: ProgramAudioChannel,
    in audioChannels: [ProgramAudioChannel]
  ) {
    let key = audioChannels.audioChannelKey(for: channel)
    audioChannelGainsByName[key] = Self.clampedAudioChannelGain(gain)
  }

  public func audioChannelGainsByKey(for composite: CompositeProgramDefinition) -> [String: Double]
  {
    audioChannelGainsByKey(for: composite.audioChannels)
  }

  public func audioChannelGainsByKey(for audioChannels: [ProgramAudioChannel]) -> [String: Double] {
    var gainsByKey: [String: Double] = [:]
    for channel in audioChannels {
      let key = audioChannels.audioChannelKey(for: channel)
      gainsByKey[key] = Self.clampedAudioChannelGain(audioChannelGainsByName[key] ?? 1.0)
    }
    return gainsByKey
  }

  public static func linearAudioChannelGain(fromDecibels decibels: Double) -> Double {
    let clampedDecibels = min(
      max(decibels, minimumAudioChannelGainDecibels),
      maximumAudioChannelGainDecibels
    )
    return pow(10.0, clampedDecibels / 20.0)
  }

  public static func audioChannelGainDecibels(fromLinearGain gain: Double) -> Double {
    20.0 * log10(clampedAudioChannelGain(gain))
  }

  public static func clampedAudioChannelGain(_ gain: Double) -> Double {
    guard gain.isFinite else {
      return 1.0
    }
    return min(max(gain, minimumAudioChannelGain), maximumAudioChannelGain)
  }
}

public struct VideoLayerPreference: Codable, Equatable, Sendable, Identifiable {
  public var componentName: String
  public var destinationX: Float
  public var destinationY: Float
  public var destinationScaleX: Float
  public var destinationScaleY: Float
  /// A Program-layer property. Muting keeps capture and timing active while
  /// replacing only this layer's rendered content with dummy video.
  public var isHidden: Bool

  public var id: String { componentName }

  enum CodingKeys: String, CodingKey {
    case componentName
    case destinationX
    case destinationY
    case destinationScale
    case destinationScaleX
    case destinationScaleY
    case isHidden
  }

  public init(
    componentName: String,
    destinationX: Float,
    destinationY: Float,
    destinationScale: Float,
    isHidden: Bool
  ) {
    self.componentName = componentName
    self.destinationX = destinationX
    self.destinationY = destinationY
    destinationScaleX = destinationScale
    destinationScaleY = destinationScale
    self.isHidden = isHidden
  }

  public init(
    componentName: String,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScale: Float = 1
  ) {
    self.init(
      componentName: componentName,
      destinationX: destinationX,
      destinationY: destinationY,
      destinationScaleX: destinationScale,
      destinationScaleY: destinationScale,
      isHidden: false
    )
  }

  public init(
    componentName: String,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScaleX: Float,
    destinationScaleY: Float,
    isHidden: Bool = false
  ) {
    self.componentName = componentName
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScaleX
    self.destinationScaleY = destinationScaleY
    self.isHidden = isHidden
  }

  public init(componentName: String, isHidden: Bool) {
    self.init(
      componentName: componentName,
      destinationX: 0,
      destinationY: 0,
      destinationScaleX: 1,
      destinationScaleY: 1,
      isHidden: isHidden
    )
  }

  public var destinationScale: Float {
    get { destinationScaleX }
    set {
      destinationScaleX = newValue
      destinationScaleY = newValue
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    componentName = try container.decode(String.self, forKey: .componentName)
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    let legacyScale = try container.decodeIfPresent(Float.self, forKey: .destinationScale) ?? 1
    destinationScaleX =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleX) ?? legacyScale
    destinationScaleY =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleY) ?? legacyScale
    isHidden = try container.decodeIfPresent(Bool.self, forKey: .isHidden) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(componentName, forKey: .componentName)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationScaleX, forKey: .destinationScaleX)
    try container.encode(destinationScaleY, forKey: .destinationScaleY)
    try container.encode(isHidden, forKey: .isHidden)
  }
}

extension [ProgramAudioChannel] {
  public func inputAudioDeviceMappingKey(for channel: ProgramAudioChannel) -> String {
    audioChannelKey(for: channel)
  }

  public func audioChannelKey(for channel: ProgramAudioChannel) -> String {
    channel.name
  }

  public func audioChannelDisplayName(for channel: ProgramAudioChannel) -> String {
    channel.name
  }

}
