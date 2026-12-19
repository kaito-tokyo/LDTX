// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
  internal import Glibc
#else
  import Foundation
#endif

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
