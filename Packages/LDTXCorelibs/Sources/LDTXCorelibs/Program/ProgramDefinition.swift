// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

public enum ProgramComponentDefinition: String, CaseIterable, Identifiable, Codable, Sendable {
  case inputCameraDevice
  case fillSolidColor
  case fillLinearGradient
  case fillRadialGradient
  case fillConicGradient
  case clock
  case testPattern
  case webWidget
  case image

  public static let allCases: [ProgramComponentDefinition] = [
    .inputCameraDevice,
    .fillSolidColor,
    .fillLinearGradient,
    .fillRadialGradient,
    .fillConicGradient,
    .clock,
    .testPattern,
    .webWidget,
    .image,
  ]

  /// Components that can currently produce Program rendering commands.
  public static let renderableCases = allCases

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .inputCameraDevice:
      "Input Camera Device"
    case .fillSolidColor:
      "Fill Solid Color"
    case .fillLinearGradient:
      "Fill Linear Gradient"
    case .fillRadialGradient:
      "Fill Radial Gradient"
    case .fillConicGradient:
      "Fill Conic Gradient"
    case .clock:
      "Clock"
    case .testPattern:
      "Test Pattern"
    case .webWidget:
      "Web Widget"
    case .image:
      "Image"
    }
  }

  public var usesInputCameraDevice: Bool {
    switch self {
    case .inputCameraDevice:
      true
    default:
      false
    }
  }

  /// Fill components define a shared visual surface for every Program that
  /// uses them. Their appearance can be adjusted without changing Program
  /// layer structure.
  public var isFill: Bool {
    switch self {
    case .fillSolidColor, .fillLinearGradient, .fillRadialGradient, .fillConicGradient:
      true
    default:
      false
    }
  }
}

public struct CompositeProgramDefinition: Codable, Equatable, Sendable {
  /// Composition steps ordered front to back: the first step is drawn on top.
  public var steps: [CompositeProgramStep]
  public var audioChannels: [ProgramAudioChannel]

  enum CodingKeys: String, CodingKey {
    case steps
    case audioChannels
  }

  public init(
    steps: [CompositeProgramStep] = [],
    audioChannels: [ProgramAudioChannel] = []
  ) {
    self.steps = steps
    self.audioChannels = audioChannels
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    steps = try container.decodeIfPresent([CompositeProgramStep].self, forKey: .steps) ?? []
    audioChannels =
      try container.decodeIfPresent([ProgramAudioChannel].self, forKey: .audioChannels) ?? []
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(steps, forKey: .steps)
    try container.encode(audioChannels, forKey: .audioChannels)
  }

  public func inputCameraDeviceMappingKey(for step: CompositeProgramStep) -> String {
    step.name
  }

  public func inputCameraDeviceDisplayName(for step: CompositeProgramStep) -> String {
    return step.name
  }

  public func videoComponentDisplayName(for step: CompositeProgramStep) -> String {
    return step.name
  }

  public func inputAudioDeviceMappingKey(for channel: ProgramAudioChannel) -> String {
    audioChannels.inputAudioDeviceMappingKey(for: channel)
  }

  public func audioChannelKey(for channel: ProgramAudioChannel) -> String {
    audioChannels.audioChannelKey(for: channel)
  }

  public func audioChannelDisplayName(for channel: ProgramAudioChannel) -> String {
    return audioChannels.audioChannelDisplayName(for: channel)
  }

  public mutating func renameInputDevice(from oldName: String, to newName: String) {
    for stepIndex in steps.indices {
      if case .inputCameraDevice(var component) = steps[stepIndex].component,
        component.inputDeviceID == oldName
      {
        component.inputDeviceID = newName
        steps[stepIndex].component = .inputCameraDevice(component)
        if steps[stepIndex].name == oldName {
          steps[stepIndex].name = newName
        }
      }
    }
    for channelIndex in audioChannels.indices {
      if case .inputAudioDevice(var component) = audioChannels[channelIndex].component,
        component.inputDeviceID == oldName
      {
        component.inputDeviceID = newName
        audioChannels[channelIndex].component = .inputAudioDevice(component)
      }
    }
  }

}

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

extension [ProgramInputDeviceRecord] {
  public func resolvedWorkspaceAudioChannels(
    from storedAudioChannels: [ProgramAudioChannel]
  ) -> [ProgramAudioChannel] {
    let audioInputDevices = filter { $0.kind == .audio }
    let audioInputDeviceIDs = Set(audioInputDevices.map(\.id))
    var representedInputDeviceIDs: Set<String> = []
    var resolvedAudioChannels: [ProgramAudioChannel] = []

    for channel in storedAudioChannels {
      switch channel.component {
      case .inputAudioDevice(let payload):
        guard let inputDeviceID = payload.inputDeviceID,
          audioInputDeviceIDs.contains(inputDeviceID),
          representedInputDeviceIDs.insert(inputDeviceID).inserted
        else {
          continue
        }
        resolvedAudioChannels.append(channel)
      case .silentAudio, .testPatternAudio, .webWidget:
        resolvedAudioChannels.append(channel)
      }
    }

    for inputDevice in audioInputDevices
    where !representedInputDeviceIDs.contains(inputDevice.id) {
      resolvedAudioChannels.append(
        ProgramAudioChannel(
          name: inputDevice.name,
          component: .inputAudioDevice(
            InputAudioDeviceComponent(inputDeviceID: inputDevice.id)
          )
        )
      )
    }

    return resolvedAudioChannels
  }

}

public struct CompositeProgramStep: Codable, Equatable, Sendable {
  public var name: String
  public var component: ProgramComponent

  public var id: String { name }
  public var displayName: String? {
    get { name }
    set { if let newValue, !newValue.isEmpty { name = newValue } }
  }

  enum CodingKeys: String, CodingKey {
    case name
    case component
  }

  public init(
    id: String = "",
    displayName: String? = nil,
    component: ProgramComponent = .inputCameraDevice(InputDeviceComponent())
  ) {
    name = displayName ?? (id.isEmpty ? component.definition.displayName : id)
    self.component = component
  }

  public init(id: String = "", component: ProgramComponent) {
    self.init(id: id, displayName: nil, component: component)
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    component =
      try container.decodeIfPresent(ProgramComponent.self, forKey: .component)
      ?? .inputCameraDevice(InputDeviceComponent())
    name =
      try container.decodeIfPresent(String.self, forKey: .name) ?? component.definition.displayName
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(name, forKey: .name)
    try container.encode(component, forKey: .component)
  }

  public static func == (lhs: CompositeProgramStep, rhs: CompositeProgramStep) -> Bool {
    lhs.name == rhs.name && lhs.component == rhs.component
  }
}

public protocol ProgramComponentParameters: Codable, Equatable, Sendable {}

extension ProgramComponentParameters {
  public func encodeComponentParameters(to encoder: Encoder) throws {
    try encode(to: encoder)
  }
}

private struct EmptyProgramComponentParameters: ProgramComponentParameters {}

public enum ProgramAudioChannelDefinition: String, CaseIterable, Identifiable, Codable, Sendable {
  case inputAudioDevice
  case silentAudio
  case testPatternAudio
  case webWidget

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .inputAudioDevice:
      "Input Audio Device"
    case .silentAudio:
      "Dummy Audio Source (Silence)"
    case .testPatternAudio:
      "Test Pattern Audio"
    case .webWidget:
      "Web Widget"
    }
  }

  public var usesInputAudioDevice: Bool {
    switch self {
    case .inputAudioDevice:
      true
    case .silentAudio, .testPatternAudio, .webWidget:
      false
    }
  }
}

public struct ProgramAudioChannel: Codable, Equatable, Sendable {
  public var name: String
  public var component: ProgramAudioChannelComponent

  public var id: String { name }

  enum CodingKeys: String, CodingKey {
    case name
    case component
  }

  public init(
    id: String = "",
    name: String? = nil,
    component: ProgramAudioChannelComponent = .inputAudioDevice(InputAudioDeviceComponent())
  ) {
    self.name = name ?? (id.isEmpty ? component.definition.displayName : id)
    self.component = component
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    component =
      try container.decodeIfPresent(ProgramAudioChannelComponent.self, forKey: .component)
      ?? .inputAudioDevice(InputAudioDeviceComponent())
    name =
      try container.decodeIfPresent(String.self, forKey: .name) ?? component.definition.displayName
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(name, forKey: .name)
    try container.encode(component, forKey: .component)
  }

  public static func == (lhs: ProgramAudioChannel, rhs: ProgramAudioChannel) -> Bool {
    lhs.name == rhs.name && lhs.component == rhs.component
  }
}

public enum ProgramAudioChannelComponent: Codable, Equatable, Sendable {
  case inputAudioDevice(InputAudioDeviceComponent)
  case silentAudio
  case testPatternAudio
  /// The audio a Web Widget's page plays, captured while the widget runs.
  case webWidget(WebWidgetAudioChannelComponent)

  enum CodingKeys: String, CodingKey {
    case id
    case parameters
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let definition = try container.decode(ProgramAudioChannelDefinition.self, forKey: .id)
    switch definition {
    case .inputAudioDevice:
      self = .inputAudioDevice(
        try container.decodeIfPresent(InputAudioDeviceComponent.self, forKey: .parameters)
          ?? InputAudioDeviceComponent()
      )
    case .silentAudio:
      self = .silentAudio
    case .testPatternAudio:
      self = .testPatternAudio
    case .webWidget:
      self = .webWidget(
        try container.decodeIfPresent(WebWidgetAudioChannelComponent.self, forKey: .parameters)
          ?? WebWidgetAudioChannelComponent()
      )
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(definition, forKey: .id)
    try encodeParameters(to: container.superEncoder(forKey: .parameters))
  }

  public func encodeParameters(to encoder: Encoder) throws {
    switch self {
    case .inputAudioDevice(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .silentAudio:
      try EmptyProgramComponentParameters().encodeComponentParameters(to: encoder)
    case .testPatternAudio:
      try EmptyProgramComponentParameters().encodeComponentParameters(to: encoder)
    case .webWidget(let payload):
      try payload.encodeComponentParameters(to: encoder)
    }
  }

  public static func defaultComponent(for definition: ProgramAudioChannelDefinition)
    -> ProgramAudioChannelComponent
  {
    switch definition {
    case .inputAudioDevice:
      .inputAudioDevice(InputAudioDeviceComponent())
    case .silentAudio:
      .silentAudio
    case .testPatternAudio:
      .testPatternAudio
    case .webWidget:
      .webWidget(WebWidgetAudioChannelComponent())
    }
  }

  public var definition: ProgramAudioChannelDefinition {
    switch self {
    case .inputAudioDevice:
      .inputAudioDevice
    case .silentAudio:
      .silentAudio
    case .testPatternAudio:
      .testPatternAudio
    case .webWidget:
      .webWidget
    }
  }
}

/// Names the Web Widget whose page audio a channel carries: the step name of its runtime.
public struct WebWidgetAudioChannelComponent: ProgramComponentParameters {
  public var widgetName: String

  enum CodingKeys: String, CodingKey {
    case widgetName
  }

  public init(widgetName: String = "") {
    self.widgetName = widgetName
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    widgetName = try container.decodeIfPresent(String.self, forKey: .widgetName) ?? ""
  }
}

public struct InputAudioDeviceComponent: ProgramComponentParameters {
  public var inputDeviceID: String?

  enum CodingKeys: String, CodingKey {
    case inputDeviceID
  }

  public init(inputDeviceID: String? = nil) {
    self.inputDeviceID = inputDeviceID
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    inputDeviceID = try container.decodeIfPresent(String.self, forKey: .inputDeviceID)
  }
}

private struct CSSRGBAColor: Codable, Equatable, Sendable {
  var red: Float
  var green: Float
  var blue: Float
  var alpha: Float

  init(red: Float, green: Float, blue: Float, alpha: Float) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    let string = try container.decode(String.self)
    guard let color = Self.parse(string) else {
      throw DecodingError.dataCorruptedError(
        in: container,
        debugDescription:
          "Expected rgba(<red> <green> <blue> / <alpha>) with RGB integers 0...255 and alpha 0...1."
      )
    }
    self = color
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(cssString)
  }

  private var cssString: String {
    let red = Self.u8String(red)
    let green = Self.u8String(green)
    let blue = Self.u8String(blue)
    let alpha = Self.alphaString(alpha)
    return "rgba(\(red) \(green) \(blue) / \(alpha))"
  }

  private static func parse(_ string: String) -> CSSRGBAColor? {
    let prefix = "rgba("
    let suffix = ")"
    guard string.hasPrefix(prefix), string.hasSuffix(suffix) else {
      return nil
    }
    let body = String(string.dropFirst(prefix.count).dropLast(suffix.count))
    let parts = body.split(separator: " ", omittingEmptySubsequences: false)
    guard parts.count == 5,
      parts[3] == "/",
      let red = UInt8(parts[0]),
      let green = UInt8(parts[1]),
      let blue = UInt8(parts[2]),
      let alpha = Float(parts[4]),
      alpha >= 0,
      alpha <= 1
    else {
      return nil
    }
    return CSSRGBAColor(
      red: Float(red) / 255,
      green: Float(green) / 255,
      blue: Float(blue) / 255,
      alpha: alpha
    )
  }

  private static func u8String(_ value: Float) -> String {
    String(min(max(Int((value * 255).rounded()), 0), 255))
  }

  private static func alphaString(_ value: Float) -> String {
    let clamped = min(max(value, 0), 1)
    if clamped == 0 || clamped == 1 {
      return String(Int(clamped))
    }
    return String(format: "%.6g", Double(clamped))
  }
}

public enum ProgramComponent: Codable, Equatable, Sendable {
  case fillSolidColor(FillSolidColorComponent)
  case fillLinearGradient(FillLinearGradientComponent)
  case fillRadialGradient(FillRadialGradientComponent)
  case fillConicGradient(FillConicGradientComponent)
  case clock(ClockComponent)
  case inputCameraDevice(InputDeviceComponent)
  case testPattern
  case webWidget(WebWidgetComponent)
  case image(ImageComponent)

  enum CodingKeys: String, CodingKey {
    case id
    case parameters
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let definition = try container.decode(ProgramComponentDefinition.self, forKey: .id)
    switch definition {
    case .fillSolidColor:
      self = .fillSolidColor(
        try container.decode(FillSolidColorComponent.self, forKey: .parameters))
    case .fillLinearGradient:
      self = .fillLinearGradient(
        try container.decode(FillLinearGradientComponent.self, forKey: .parameters))
    case .fillRadialGradient:
      self = .fillRadialGradient(
        try container.decode(FillRadialGradientComponent.self, forKey: .parameters))
    case .fillConicGradient:
      self = .fillConicGradient(
        try container.decode(FillConicGradientComponent.self, forKey: .parameters))
    case .clock:
      self = .clock(
        try container.decodeIfPresent(ClockComponent.self, forKey: .parameters) ?? ClockComponent())
    case .inputCameraDevice:
      self = .inputCameraDevice(
        try container.decode(InputDeviceComponent.self, forKey: .parameters))
    case .testPattern:
      self = .testPattern
    case .webWidget:
      self = .webWidget(
        try container.decodeIfPresent(WebWidgetComponent.self, forKey: .parameters)
          ?? WebWidgetComponent())
    case .image:
      self = .image(
        try container.decodeIfPresent(ImageComponent.self, forKey: .parameters)
          ?? ImageComponent())
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(definition, forKey: .id)
    try encodeParameters(to: container.superEncoder(forKey: .parameters))
  }

  public func encodeParameters(to encoder: Encoder) throws {
    switch self {
    case .fillSolidColor(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .fillLinearGradient(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .fillRadialGradient(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .fillConicGradient(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .clock(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .inputCameraDevice(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .testPattern:
      try EmptyProgramComponentParameters().encodeComponentParameters(to: encoder)
    case .webWidget(let payload):
      try payload.encodeComponentParameters(to: encoder)
    case .image(let payload):
      try payload.encodeComponentParameters(to: encoder)
    }
  }

  public static func defaultComponent(for definition: ProgramComponentDefinition)
    -> ProgramComponent
  {
    switch definition {
    case .fillSolidColor:
      .fillSolidColor(FillSolidColorComponent())
    case .fillLinearGradient:
      .fillLinearGradient(FillLinearGradientComponent())
    case .fillRadialGradient:
      .fillRadialGradient(FillRadialGradientComponent())
    case .fillConicGradient:
      .fillConicGradient(FillConicGradientComponent())
    case .clock:
      .clock(ClockComponent())
    case .inputCameraDevice:
      .inputCameraDevice(InputDeviceComponent())
    case .testPattern:
      .testPattern
    case .webWidget:
      .webWidget(WebWidgetComponent())
    case .image:
      .image(ImageComponent())
    }
  }

  public var definition: ProgramComponentDefinition {
    switch self {
    case .fillSolidColor:
      .fillSolidColor
    case .fillLinearGradient:
      .fillLinearGradient
    case .fillRadialGradient:
      .fillRadialGradient
    case .fillConicGradient:
      .fillConicGradient
    case .clock:
      .clock
    case .inputCameraDevice:
      .inputCameraDevice
    case .testPattern:
      .testPattern
    case .webWidget:
      .webWidget
    case .image:
      .image
    }
  }
}

public struct FillSolidColorComponent: ProgramComponentParameters {
  public var red: Float
  public var green: Float
  public var blue: Float
  public var alpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case color0
    case clip
  }

  public init(
    red: Float = 0.95,
    green: Float = 0.20,
    blue: Float = 0.18,
    alpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.red = red
    self.green = green
    self.blue = blue
    self.alpha = alpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    red = color0.red
    green = color0.green
    blue = color0.blue
    alpha = color0.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(
      CSSRGBAColor(red: red, green: green, blue: blue, alpha: alpha), forKey: .color0)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillLinearGradientComponent: ProgramComponentParameters {
  public var startX: Float
  public var startY: Float
  public var endX: Float
  public var endY: Float
  public var startRed: Float
  public var startGreen: Float
  public var startBlue: Float
  public var startAlpha: Float
  public var endRed: Float
  public var endGreen: Float
  public var endBlue: Float
  public var endAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case startX
    case startY
    case endX
    case endY
    case color0
    case color1
    case clip
  }

  public init(
    startX: Float = 0,
    startY: Float = 0,
    endX: Float = 1,
    endY: Float = 1,
    startRed: Float = 0.10,
    startGreen: Float = 0.72,
    startBlue: Float = 0.95,
    startAlpha: Float = 1,
    endRed: Float = 0.08,
    endGreen: Float = 0.16,
    endBlue: Float = 0.50,
    endAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.startX = startX
    self.startY = startY
    self.endX = endX
    self.endY = endY
    self.startRed = startRed
    self.startGreen = startGreen
    self.startBlue = startBlue
    self.startAlpha = startAlpha
    self.endRed = endRed
    self.endGreen = endGreen
    self.endBlue = endBlue
    self.endAlpha = endAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    startX = try container.decode(Float.self, forKey: .startX)
    startY = try container.decode(Float.self, forKey: .startY)
    endX = try container.decode(Float.self, forKey: .endX)
    endY = try container.decode(Float.self, forKey: .endY)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    startRed = color0.red
    startGreen = color0.green
    startBlue = color0.blue
    startAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    endRed = color1.red
    endGreen = color1.green
    endBlue = color1.blue
    endAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(startX, forKey: .startX)
    try container.encode(startY, forKey: .startY)
    try container.encode(endX, forKey: .endX)
    try container.encode(endY, forKey: .endY)
    try container.encode(
      CSSRGBAColor(red: startRed, green: startGreen, blue: startBlue, alpha: startAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: endRed, green: endGreen, blue: endBlue, alpha: endAlpha), forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillRadialGradientComponent: ProgramComponentParameters {
  public var centerX: Float
  public var centerY: Float
  public var innerRadius: Float
  public var outerRadius: Float
  public var innerRed: Float
  public var innerGreen: Float
  public var innerBlue: Float
  public var innerAlpha: Float
  public var outerRed: Float
  public var outerGreen: Float
  public var outerBlue: Float
  public var outerAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case centerX
    case centerY
    case innerRadius
    case outerRadius
    case color0
    case color1
    case clip
  }

  public init(
    centerX: Float = 0.5,
    centerY: Float = 0.5,
    innerRadius: Float = 0,
    outerRadius: Float = 0.72,
    innerRed: Float = 0.96,
    innerGreen: Float = 0.96,
    innerBlue: Float = 0.98,
    innerAlpha: Float = 1,
    outerRed: Float = 0.42,
    outerGreen: Float = 0.10,
    outerBlue: Float = 0.80,
    outerAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.centerX = centerX
    self.centerY = centerY
    self.innerRadius = innerRadius
    self.outerRadius = outerRadius
    self.innerRed = innerRed
    self.innerGreen = innerGreen
    self.innerBlue = innerBlue
    self.innerAlpha = innerAlpha
    self.outerRed = outerRed
    self.outerGreen = outerGreen
    self.outerBlue = outerBlue
    self.outerAlpha = outerAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    centerX = try container.decode(Float.self, forKey: .centerX)
    centerY = try container.decode(Float.self, forKey: .centerY)
    innerRadius = try container.decode(Float.self, forKey: .innerRadius)
    outerRadius = try container.decode(Float.self, forKey: .outerRadius)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    innerRed = color0.red
    innerGreen = color0.green
    innerBlue = color0.blue
    innerAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    outerRed = color1.red
    outerGreen = color1.green
    outerBlue = color1.blue
    outerAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(centerX, forKey: .centerX)
    try container.encode(centerY, forKey: .centerY)
    try container.encode(innerRadius, forKey: .innerRadius)
    try container.encode(outerRadius, forKey: .outerRadius)
    try container.encode(
      CSSRGBAColor(red: innerRed, green: innerGreen, blue: innerBlue, alpha: innerAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: outerRed, green: outerGreen, blue: outerBlue, alpha: outerAlpha),
      forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

public struct FillConicGradientComponent: ProgramComponentParameters {
  public var centerX: Float
  public var centerY: Float
  public var startAngleRadians: Float
  public var startRed: Float
  public var startGreen: Float
  public var startBlue: Float
  public var startAlpha: Float
  public var endRed: Float
  public var endGreen: Float
  public var endBlue: Float
  public var endAlpha: Float
  public var clip: FillClip

  enum CodingKeys: String, CodingKey {
    case centerX
    case centerY
    case startAngleRadians
    case color0
    case color1
    case clip
  }

  public init(
    centerX: Float = 0.5,
    centerY: Float = 0.5,
    startAngleRadians: Float = 0,
    startRed: Float = 0.95,
    startGreen: Float = 0.18,
    startBlue: Float = 0.60,
    startAlpha: Float = 1,
    endRed: Float = 0.12,
    endGreen: Float = 0.75,
    endBlue: Float = 0.90,
    endAlpha: Float = 1,
    clip: FillClip = FillClip()
  ) {
    self.centerX = centerX
    self.centerY = centerY
    self.startAngleRadians = startAngleRadians
    self.startRed = startRed
    self.startGreen = startGreen
    self.startBlue = startBlue
    self.startAlpha = startAlpha
    self.endRed = endRed
    self.endGreen = endGreen
    self.endBlue = endBlue
    self.endAlpha = endAlpha
    self.clip = clip
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    centerX = try container.decode(Float.self, forKey: .centerX)
    centerY = try container.decode(Float.self, forKey: .centerY)
    startAngleRadians = try container.decode(Float.self, forKey: .startAngleRadians)
    let color0 = try container.decode(CSSRGBAColor.self, forKey: .color0)
    startRed = color0.red
    startGreen = color0.green
    startBlue = color0.blue
    startAlpha = color0.alpha
    let color1 = try container.decode(CSSRGBAColor.self, forKey: .color1)
    endRed = color1.red
    endGreen = color1.green
    endBlue = color1.blue
    endAlpha = color1.alpha
    clip = try container.decodeIfPresent(FillClip.self, forKey: .clip) ?? FillClip()
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(centerX, forKey: .centerX)
    try container.encode(centerY, forKey: .centerY)
    try container.encode(startAngleRadians, forKey: .startAngleRadians)
    try container.encode(
      CSSRGBAColor(red: startRed, green: startGreen, blue: startBlue, alpha: startAlpha),
      forKey: .color0)
    try container.encode(
      CSSRGBAColor(red: endRed, green: endGreen, blue: endBlue, alpha: endAlpha), forKey: .color1)
    try container.encode(clip, forKey: .clip)
  }
}

/// A bounded local-time presentation rather than an unrestricted text API.
///
/// Coordinates are normalized to the Program canvas. The Clock runtime reads
/// its own current-time provider; frame timestamps are intentionally absent
/// from this persisted definition.
public struct ClockComponent: ProgramComponentParameters {
  /// Nil retains the legacy fixed-extent Program representation. Workspace Clocks
  /// specify a pixel font size and use destinationWidth/Height as layer scales.
  public var fontSize: Float?
  /// A resolved native RTFD overlay shares the retained texture lifecycle with Clock.
  /// Nil selects the clock formatter; an empty RTFD document renders no text.
  public var resolvedRTFD: Data? = nil
  public var destinationX: Float
  public var destinationY: Float
  public var destinationWidth: Float
  public var destinationHeight: Float
  public var showsSeconds: Bool
  public var uses24HourTime: Bool
  public var foregroundRed: Float
  public var foregroundGreen: Float
  public var foregroundBlue: Float
  public var foregroundAlpha: Float
  public var showsDate: Bool
  public var usesSystemTimeZone: Bool
  public var utcOffsetMinutes: Int32
  public var outlines: [ClockTextOutline]

  enum CodingKeys: String, CodingKey {
    case fontSize
    case destinationX
    case destinationY
    case destinationWidth
    case destinationHeight
    case showsSeconds
    case uses24HourTime
    case foregroundColor
    case showsDate
    case usesSystemTimeZone
    case utcOffsetMinutes
    case outlines
    case resolvedRTFD
  }

  public init(
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationWidth: Float = 1,
    destinationHeight: Float = 1,
    fontSize: Float? = nil,
    showsSeconds: Bool = true,
    uses24HourTime: Bool = true,
    foregroundRed: Float = 1,
    foregroundGreen: Float = 1,
    foregroundBlue: Float = 1,
    foregroundAlpha: Float = 1,
    showsDate: Bool = false,
    usesSystemTimeZone: Bool = true,
    utcOffsetMinutes: Int32 = 0,
    outlines: [ClockTextOutline] = []
  ) {
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationWidth = destinationWidth
    self.destinationHeight = destinationHeight
    self.fontSize = fontSize
    self.showsSeconds = showsSeconds
    self.uses24HourTime = uses24HourTime
    self.foregroundRed = foregroundRed
    self.foregroundGreen = foregroundGreen
    self.foregroundBlue = foregroundBlue
    self.foregroundAlpha = foregroundAlpha
    self.showsDate = showsDate
    self.usesSystemTimeZone = usesSystemTimeZone
    self.utcOffsetMinutes = utcOffsetMinutes
    self.outlines = Array(outlines.prefix(2))
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    destinationWidth = try container.decodeIfPresent(Float.self, forKey: .destinationWidth) ?? 1
    destinationHeight = try container.decodeIfPresent(Float.self, forKey: .destinationHeight) ?? 1
    fontSize = try container.decodeIfPresent(Float.self, forKey: .fontSize)
    showsSeconds = try container.decodeIfPresent(Bool.self, forKey: .showsSeconds) ?? true
    uses24HourTime = try container.decodeIfPresent(Bool.self, forKey: .uses24HourTime) ?? true
    let foreground =
      try container.decodeIfPresent(CSSRGBAColor.self, forKey: .foregroundColor)
      ?? CSSRGBAColor(red: 1, green: 1, blue: 1, alpha: 1)
    foregroundRed = foreground.red
    foregroundGreen = foreground.green
    foregroundBlue = foreground.blue
    foregroundAlpha = foreground.alpha
    showsDate = try container.decodeIfPresent(Bool.self, forKey: .showsDate) ?? false
    usesSystemTimeZone =
      try container.decodeIfPresent(Bool.self, forKey: .usesSystemTimeZone) ?? true
    utcOffsetMinutes = try container.decodeIfPresent(Int32.self, forKey: .utcOffsetMinutes) ?? 0
    outlines = Array(
      (try container.decodeIfPresent([ClockTextOutline].self, forKey: .outlines) ?? []).prefix(2))
    resolvedRTFD = try container.decodeIfPresent(Data.self, forKey: .resolvedRTFD)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationWidth, forKey: .destinationWidth)
    try container.encode(destinationHeight, forKey: .destinationHeight)
    try container.encodeIfPresent(fontSize, forKey: .fontSize)
    try container.encode(showsSeconds, forKey: .showsSeconds)
    try container.encode(uses24HourTime, forKey: .uses24HourTime)
    try container.encode(
      CSSRGBAColor(
        red: foregroundRed,
        green: foregroundGreen,
        blue: foregroundBlue,
        alpha: foregroundAlpha
      ),
      forKey: .foregroundColor
    )
    try container.encode(showsDate, forKey: .showsDate)
    try container.encode(usesSystemTimeZone, forKey: .usesSystemTimeZone)
    try container.encode(utcOffsetMinutes, forKey: .utcOffsetMinutes)
    try container.encode(Array(outlines.prefix(2)), forKey: .outlines)
    try container.encodeIfPresent(resolvedRTFD, forKey: .resolvedRTFD)
  }
}

/// A web page overlay. The page is laid out for its viewport, in CSS pixels, and its
/// retained texture is placed like a font-sized Clock: destinationX/Y are Canvas-normalized
/// origins and destinationWidth/Height are Canvas-normalized extents after layer scaling.
/// Which loopback HTTP services a Web Widget page may reach through fetch.
public enum WebWidgetLoopbackFetchAccess: Codable, Hashable, Sendable {
  /// No loopback service.
  case denied
  /// Loopback services on these ports only.
  case ports(Set<Int>)
  /// Loopback services on every port. The default.
  case allPorts
}

public struct WebWidgetComponent: ProgramComponentParameters {
  /// The frame rate used when a Web Widget does not specify one.
  public static let defaultFrameRate: Int = 30

  public var url: String
  public var viewportWidth: Int
  public var viewportHeight: Int
  public var frameRate: Int
  public var loopbackFetch: WebWidgetLoopbackFetchAccess
  /// Whether the page's audio is captured for its audio channel. Off by default.
  public var capturesAudio: Bool
  public var destinationX: Float
  public var destinationY: Float
  public var destinationWidth: Float
  public var destinationHeight: Float

  enum CodingKeys: String, CodingKey {
    case url
    case viewportWidth
    case viewportHeight
    case frameRate
    case loopbackFetch
    case capturesAudio
    case destinationX
    case destinationY
    case destinationWidth
    case destinationHeight
  }

  public init(
    url: String = "",
    viewportWidth: Int = 0,
    viewportHeight: Int = 0,
    frameRate: Int = WebWidgetComponent.defaultFrameRate,
    loopbackFetch: WebWidgetLoopbackFetchAccess = .allPorts,
    capturesAudio: Bool = false,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationWidth: Float = 0,
    destinationHeight: Float = 0
  ) {
    self.url = url
    self.viewportWidth = viewportWidth
    self.viewportHeight = viewportHeight
    self.frameRate = frameRate
    self.loopbackFetch = loopbackFetch
    self.capturesAudio = capturesAudio
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationWidth = destinationWidth
    self.destinationHeight = destinationHeight
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
    viewportWidth = try container.decodeIfPresent(Int.self, forKey: .viewportWidth) ?? 0
    viewportHeight = try container.decodeIfPresent(Int.self, forKey: .viewportHeight) ?? 0
    frameRate =
      try container.decodeIfPresent(Int.self, forKey: .frameRate) ?? Self.defaultFrameRate
    loopbackFetch =
      try container.decodeIfPresent(WebWidgetLoopbackFetchAccess.self, forKey: .loopbackFetch)
      ?? .allPorts
    capturesAudio = try container.decodeIfPresent(Bool.self, forKey: .capturesAudio) ?? false
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    destinationWidth = try container.decodeIfPresent(Float.self, forKey: .destinationWidth) ?? 0
    destinationHeight = try container.decodeIfPresent(Float.self, forKey: .destinationHeight) ?? 0
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(url, forKey: .url)
    try container.encode(viewportWidth, forKey: .viewportWidth)
    try container.encode(viewportHeight, forKey: .viewportHeight)
    try container.encode(frameRate, forKey: .frameRate)
    try container.encode(loopbackFetch, forKey: .loopbackFetch)
    try container.encode(capturesAudio, forKey: .capturesAudio)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationWidth, forKey: .destinationWidth)
    try container.encode(destinationHeight, forKey: .destinationHeight)
  }
}

public struct ClockTextOutline: Codable, Equatable, Sendable {
  public var thickness: Float
  public var color: String

  public init(thickness: Float = 1, color: String = "#000000") {
    self.thickness = thickness
    self.color = color
  }
}

public struct FillClip: Codable, Equatable, Sendable {
  public var top: Float
  public var right: Float
  public var bottom: Float
  public var left: Float

  public init(top: Float = 0, right: Float = 0, bottom: Float = 0, left: Float = 0) {
    self.top = top
    self.right = right
    self.bottom = bottom
    self.left = left
  }
}

/// The placement of an input video component on the Program canvas.
///
/// This is deliberately distinct from the input processing parameters.  A
/// Destination is consumed directly by the compositor command encoder, while
/// crop and background removal describe the input pipeline that produces the
/// source texture.
public struct InputDeviceDestination: Codable, Equatable, Sendable {
  public var x: Float
  public var y: Float
  public var scaleX: Float
  public var scaleY: Float

  public init(x: Float = 0, y: Float = 0, scale: Float = 1) {
    self.x = x
    self.y = y
    scaleX = scale
    scaleY = scale
  }

  public init(x: Float = 0, y: Float = 0, scaleX: Float, scaleY: Float) {
    self.x = x
    self.y = y
    self.scaleX = scaleX
    self.scaleY = scaleY
  }

  public var scale: Float {
    get { scaleX }
    set {
      scaleX = newValue
      scaleY = newValue
    }
  }

  enum CodingKeys: String, CodingKey {
    case x
    case y
    case scale
    case scaleX
    case scaleY
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    x = try container.decodeIfPresent(Float.self, forKey: .x) ?? 0
    y = try container.decodeIfPresent(Float.self, forKey: .y) ?? 0
    let legacyScale = try container.decodeIfPresent(Float.self, forKey: .scale) ?? 1
    scaleX = try container.decodeIfPresent(Float.self, forKey: .scaleX) ?? legacyScale
    scaleY = try container.decodeIfPresent(Float.self, forKey: .scaleY) ?? legacyScale
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(x, forKey: .x)
    try container.encode(y, forKey: .y)
    try container.encode(scaleX, forKey: .scaleX)
    try container.encode(scaleY, forKey: .scaleY)
  }
}

public struct InputDeviceComponent: ProgramComponentParameters {
  public var inputDeviceID: String?
  public var sourceCropTop: Float
  public var sourceCropRight: Float
  public var sourceCropBottom: Float
  public var sourceCropLeft: Float
  public var destinationX: Float
  public var destinationY: Float
  public var destinationScaleX: Float
  public var destinationScaleY: Float
  public var removesBackground: Bool

  enum CodingKeys: String, CodingKey {
    case inputDeviceID
    case sourceCropTop
    case sourceCropRight
    case sourceCropBottom
    case sourceCropLeft
    case destinationX
    case destinationY
    case destinationScale
    case destinationScaleX
    case destinationScaleY
    case removesBackground
  }

  public init(
    inputDeviceID: String? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScale: Float = 1,
    removesBackground: Bool = false
  ) {
    self.inputDeviceID = inputDeviceID
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScale
    self.destinationScaleY = destinationScale
    self.removesBackground = removesBackground
  }

  public init(
    inputDeviceID: String? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScaleX: Float,
    destinationScaleY: Float,
    removesBackground: Bool = false
  ) {
    self.inputDeviceID = inputDeviceID
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScaleX
    self.destinationScaleY = destinationScaleY
    self.removesBackground = removesBackground
  }

  public var destination: InputDeviceDestination {
    get {
      InputDeviceDestination(
        x: destinationX,
        y: destinationY,
        scaleX: destinationScaleX,
        scaleY: destinationScaleY
      )
    }
    set {
      destinationX = newValue.x
      destinationY = newValue.y
      destinationScaleX = newValue.scaleX
      destinationScaleY = newValue.scaleY
    }
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    inputDeviceID = try container.decodeIfPresent(String.self, forKey: .inputDeviceID)
    sourceCropTop = try container.decodeIfPresent(Float.self, forKey: .sourceCropTop) ?? 0
    sourceCropRight = try container.decodeIfPresent(Float.self, forKey: .sourceCropRight) ?? 0
    sourceCropBottom = try container.decodeIfPresent(Float.self, forKey: .sourceCropBottom) ?? 0
    sourceCropLeft = try container.decodeIfPresent(Float.self, forKey: .sourceCropLeft) ?? 0
    destinationX = try container.decodeIfPresent(Float.self, forKey: .destinationX) ?? 0
    destinationY = try container.decodeIfPresent(Float.self, forKey: .destinationY) ?? 0
    let legacyScale = try container.decodeIfPresent(Float.self, forKey: .destinationScale) ?? 1
    destinationScaleX =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleX) ?? legacyScale
    destinationScaleY =
      try container.decodeIfPresent(Float.self, forKey: .destinationScaleY) ?? legacyScale
    removesBackground =
      try container.decodeIfPresent(Bool.self, forKey: .removesBackground) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(inputDeviceID, forKey: .inputDeviceID)
    try container.encode(sourceCropTop, forKey: .sourceCropTop)
    try container.encode(sourceCropRight, forKey: .sourceCropRight)
    try container.encode(sourceCropBottom, forKey: .sourceCropBottom)
    try container.encode(sourceCropLeft, forKey: .sourceCropLeft)
    try container.encode(destinationX, forKey: .destinationX)
    try container.encode(destinationY, forKey: .destinationY)
    try container.encode(destinationScaleX, forKey: .destinationScaleX)
    try container.encode(destinationScaleY, forKey: .destinationScaleY)
    try container.encode(removesBackground, forKey: .removesBackground)
  }

  public var destinationScale: Float {
    get { destinationScaleX }
    set {
      destinationScaleX = newValue
      destinationScaleY = newValue
    }
  }
}

/// A still image that covers the Canvas.
///
/// At a scale of one the image keeps its aspect ratio and is enlarged or reduced until it covers
/// the Canvas, centered, with what extends beyond the Canvas cut off. The crop insets, in
/// percent of that covering region, and the destination place it as they do for a camera.
public struct ImageComponent: ProgramComponentParameters {
  /// The image file to show, or `nil` when no image is assigned.
  public var imageURL: URL?
  public var sourceCropTop: Float
  public var sourceCropRight: Float
  public var sourceCropBottom: Float
  public var sourceCropLeft: Float
  /// The destination origin in Canvas pixels.
  public var destinationX: Float
  public var destinationY: Float
  public var destinationScaleX: Float
  public var destinationScaleY: Float

  public init(
    imageURL: URL? = nil,
    sourceCropTop: Float = 0,
    sourceCropRight: Float = 0,
    sourceCropBottom: Float = 0,
    sourceCropLeft: Float = 0,
    destinationX: Float = 0,
    destinationY: Float = 0,
    destinationScaleX: Float = 1,
    destinationScaleY: Float = 1
  ) {
    self.imageURL = imageURL
    self.sourceCropTop = sourceCropTop
    self.sourceCropRight = sourceCropRight
    self.sourceCropBottom = sourceCropBottom
    self.sourceCropLeft = sourceCropLeft
    self.destinationX = destinationX
    self.destinationY = destinationY
    self.destinationScaleX = destinationScaleX
    self.destinationScaleY = destinationScaleY
  }

  /// The crop and placement, in the form a camera uses.
  public var placement: InputDeviceComponent {
    InputDeviceComponent(
      sourceCropTop: sourceCropTop,
      sourceCropRight: sourceCropRight,
      sourceCropBottom: sourceCropBottom,
      sourceCropLeft: sourceCropLeft,
      destinationX: destinationX,
      destinationY: destinationY,
      destinationScaleX: destinationScaleX,
      destinationScaleY: destinationScaleY
    )
  }

  /// The part of an image, in texture coordinates `(width, height, x, y)`, that covers a
  /// Canvas: the whole image scaled by one factor until it covers the Canvas, centered.
  ///
  /// A Canvas coordinate `uv` in [0, 1] maps to `uv * region.xy + region.zw` in the image.
  /// Any zero or non-finite size gives the whole image.
  public static func coverRegion(
    canvasWidth: Float, canvasHeight: Float, imageWidth: Float, imageHeight: Float
  ) -> SIMD4<Float> {
    guard
      [canvasWidth, canvasHeight, imageWidth, imageHeight].allSatisfy({ $0.isFinite && $0 > 0 })
    else { return SIMD4<Float>(1, 1, 0, 0) }
    let canvasAspect = canvasWidth / canvasHeight
    let imageAspect = imageWidth / imageHeight
    let shownWidth = canvasAspect < imageAspect ? canvasAspect / imageAspect : 1
    let shownHeight = canvasAspect < imageAspect ? 1 : imageAspect / canvasAspect
    return SIMD4<Float>(shownWidth, shownHeight, (1 - shownWidth) / 2, (1 - shownHeight) / 2)
  }
}

public struct ProgramCanvasDefinition: Codable, Equatable, Sendable {
  public var canvasWidth: Int
  public var canvasHeight: Int
  public var frameRateNumerator: Int
  public var frameRateDenominator: Int
  public var composite: CompositeProgramDefinition

  public init(
    canvasWidth: Int,
    canvasHeight: Int,
    frameRateNumerator: Int = 60,
    frameRateDenominator: Int = 1,
    composite: CompositeProgramDefinition = CompositeProgramDefinition()
  ) {
    self.canvasWidth = canvasWidth
    self.canvasHeight = canvasHeight
    self.frameRateNumerator = frameRateNumerator
    self.frameRateDenominator = frameRateDenominator
    self.composite = composite
  }

  public static let emptyLandscape = ProgramCanvasDefinition(
    canvasWidth: 1_920,
    canvasHeight: 1_080
  )

  public static let emptyPortrait = ProgramCanvasDefinition(
    canvasWidth: 1_080,
    canvasHeight: 1_920
  )
}

public struct SavedProgramDefinitionRecord: Codable, Equatable, Sendable {
  public var name: String
  public var landscape: ProgramCanvasDefinition
  public var portrait: ProgramCanvasDefinition
  public var inputDevices: [ProgramInputDeviceRecord]

  /// Convenience access to the Landscape canvas for single-canvas callers.
  public var canvasWidth: Int {
    get { landscape.canvasWidth }
    set { landscape.canvasWidth = newValue }
  }
  public var canvasHeight: Int {
    get { landscape.canvasHeight }
    set { landscape.canvasHeight = newValue }
  }
  public var frameRateNumerator: Int {
    get { landscape.frameRateNumerator }
    set { landscape.frameRateNumerator = newValue }
  }
  public var frameRateDenominator: Int {
    get { landscape.frameRateDenominator }
    set { landscape.frameRateDenominator = newValue }
  }
  public var composite: CompositeProgramDefinition {
    get { landscape.composite }
    set { landscape.composite = newValue }
  }

  public init(
    name: String,
    canvasWidth: Int,
    canvasHeight: Int,
    frameRateNumerator: Int,
    frameRateDenominator: Int,
    composite: CompositeProgramDefinition,
    inputDevices: [ProgramInputDeviceRecord] = []
  ) {
    self.name = name
    landscape = ProgramCanvasDefinition(
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      frameRateNumerator: frameRateNumerator,
      frameRateDenominator: frameRateDenominator,
      composite: composite
    )
    portrait = .emptyPortrait
    self.inputDevices = inputDevices
  }

  public init(
    name: String,
    landscape: ProgramCanvasDefinition,
    portrait: ProgramCanvasDefinition,
    inputDevices: [ProgramInputDeviceRecord] = []
  ) {
    self.name = name
    self.landscape = landscape
    self.portrait = portrait
    self.inputDevices = inputDevices
  }

  public subscript(isPortrait: Bool) -> ProgramCanvasDefinition {
    get { !isPortrait ? landscape : portrait }
    set {
      if !isPortrait {
        landscape = newValue
      } else {
        portrait = newValue
      }
    }
  }

}

public struct ProgramInputDeviceRecord: Codable, Equatable, Sendable {
  public var name: String
  public var kind: ProgramInputDeviceKind
  public var physicalDeviceID: String?
  public var backgroundRemovalPolicy: ProgramInputDeviceBackgroundRemovalPolicy
  public var colorRangePolicy: ProgramInputDeviceColorRangePolicy
  public var captureWidthOverride: Int?
  public var captureHeightOverride: Int?
  public var captureFrameRateOverride: Int?

  public init(
    id: String = "",
    name: String,
    kind: ProgramInputDeviceKind,
    physicalDeviceID: String? = nil,
    backgroundRemovalPolicy: ProgramInputDeviceBackgroundRemovalPolicy = .unspecified,
    colorRangePolicy: ProgramInputDeviceColorRangePolicy = .unspecified,
    captureWidthOverride: Int? = nil,
    captureHeightOverride: Int? = nil,
    captureFrameRateOverride: Int? = nil
  ) {
    self.name = name
    self.kind = kind
    self.physicalDeviceID = physicalDeviceID
    self.backgroundRemovalPolicy = backgroundRemovalPolicy
    self.colorRangePolicy = colorRangePolicy
    self.captureWidthOverride = captureWidthOverride
    self.captureHeightOverride = captureHeightOverride
    self.captureFrameRateOverride = captureFrameRateOverride
  }

  enum CodingKeys: String, CodingKey {
    case name
    case kind
    case physicalDeviceID
    case backgroundRemovalPolicy
    case colorRangePolicy
    case captureWidthOverride
    case captureHeightOverride
    case captureFrameRateOverride
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    name = try container.decode(String.self, forKey: .name)
    kind = try container.decode(ProgramInputDeviceKind.self, forKey: .kind)
    physicalDeviceID = try container.decodeIfPresent(String.self, forKey: .physicalDeviceID)
    backgroundRemovalPolicy =
      try container.decodeIfPresent(
        ProgramInputDeviceBackgroundRemovalPolicy.self,
        forKey: .backgroundRemovalPolicy
      ) ?? .unspecified
    colorRangePolicy =
      try container.decodeIfPresent(
        ProgramInputDeviceColorRangePolicy.self,
        forKey: .colorRangePolicy
      ) ?? .unspecified
    captureWidthOverride = try container.decodeIfPresent(Int.self, forKey: .captureWidthOverride)
    captureHeightOverride = try container.decodeIfPresent(Int.self, forKey: .captureHeightOverride)
    captureFrameRateOverride = try container.decodeIfPresent(
      Int.self, forKey: .captureFrameRateOverride)
  }

  /// Names are the stable identity of workspace input devices.
  public var id: String { name }

  public var removesBackground: Bool {
    backgroundRemovalPolicy.removesBackground
  }

  public mutating func setRemovesBackground(_ removesBackground: Bool) {
    backgroundRemovalPolicy = removesBackground ? .enabled : .disabled
  }

  public var hasCaptureOverrides: Bool {
    colorRangePolicy != .unspecified || captureWidthOverride != nil || captureHeightOverride != nil
      || captureFrameRateOverride != nil
  }

  public mutating func clearCaptureOverrides() {
    colorRangePolicy = .unspecified
    captureWidthOverride = nil
    captureHeightOverride = nil
    captureFrameRateOverride = nil
  }
}

extension ProgramInputDeviceRecord: Identifiable {}

public enum ProgramInputDeviceKind: String, CaseIterable, Codable, Equatable, Sendable {
  case unspecified
  case video
  case audio

  public var supportsProgramVideoVisibility: Bool {
    self == .video
  }
}

public enum ProgramInputDeviceBackgroundRemovalPolicy: String, Codable, Equatable, Sendable {
  case unspecified
  case enabled
  case disabled

  public var removesBackground: Bool {
    switch self {
    case .unspecified, .disabled:
      false
    case .enabled:
      true
    }
  }
}

public enum ProgramInputDeviceColorRangePolicy: String, Codable, CaseIterable, Equatable, Sendable {
  case unspecified
  case videoRange
  case fullRange
}
