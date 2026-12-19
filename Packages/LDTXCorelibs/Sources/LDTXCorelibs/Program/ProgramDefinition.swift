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
  case textOverlay
  case testPattern
  case webWidget
  case image

  public static let allCases: [ProgramComponentDefinition] = [
    .inputCameraDevice,
    .fillSolidColor,
    .fillLinearGradient,
    .fillRadialGradient,
    .fillConicGradient,
    .textOverlay,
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
    case .textOverlay:
      "Text Overlay"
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

struct EmptyProgramComponentParameters: ProgramComponentParameters {}

public enum ProgramComponent: Codable, Equatable, Sendable {
  case fillSolidColor(FillSolidColorComponent)
  case fillLinearGradient(FillLinearGradientComponent)
  case fillRadialGradient(FillRadialGradientComponent)
  case fillConicGradient(FillConicGradientComponent)
  case textOverlay(TextOverlayComponent)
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
    case .textOverlay:
      self = .textOverlay(
        try container.decodeIfPresent(TextOverlayComponent.self, forKey: .parameters)
          ?? TextOverlayComponent())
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
    case .textOverlay(let payload):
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
    case .textOverlay:
      .textOverlay(TextOverlayComponent())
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
    case .textOverlay:
      .textOverlay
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
