// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The persisted kind of an Inspector selection. Raw values are stable; 0, 1, 5 and 14 belonged
/// to removed kinds, and selections restored with them resolve to `nil`.
public enum WorkspaceInspectorKind: Int, Sendable {
  case workspaceCanvas = 2
  case workspaceOutput = 3
  case audioInputDevice = 4
  case vfxVideoComponent = 6
  case solidColorFillVideoComponent = 7
  case linearGradientFillVideoComponent = 8
  case radialGradientFillVideoComponent = 9
  case conicGradientFillVideoComponent = 10
  case clockVideoComponent = 11
  case testPatternVideoComponent = 12
  case ocrVision = 13
  case ldtxSceneDetectorVision = 15
  case variableStore = 16
  case dynamicTextVideoComponent = 17
  case webWidgetVideoComponent = 18
  case imageVideoComponent = 19
  case liveTranscriptionVision = 20
  case screenCaptureVideoComponent = 21
}

/// The item the Inspector shows. Every Workspace resource case carries the resource's internal
/// ID, so a resource selection without one cannot be expressed.
public enum WorkspaceInspectorSelector: Hashable, Sendable {
  case workspaceCanvas
  case workspaceOutput
  case variableStore
  case audioInputDevice(Int64)
  case vfxVideoComponent(Int64)
  case solidColorFillVideoComponent(Int64)
  case linearGradientFillVideoComponent(Int64)
  case radialGradientFillVideoComponent(Int64)
  case conicGradientFillVideoComponent(Int64)
  case clockVideoComponent(Int64)
  case testPatternVideoComponent(Int64)
  case dynamicTextVideoComponent(Int64)
  case webWidgetVideoComponent(Int64)
  case imageVideoComponent(Int64)
  case screenCaptureVideoComponent(Int64)
  case ocrVision(Int64)
  case ldtxSceneDetectorVision(Int64)
  case liveTranscriptionVision(Int64)

  /// The selection of `kind`, or `nil` when `internalID` is absent for a resource kind or present
  /// for a Workspace kind. Only restored selections are built this way.
  public init?(kind: WorkspaceInspectorKind, internalID: Int64?) {
    switch (kind, internalID) {
    case (.workspaceCanvas, nil): self = .workspaceCanvas
    case (.workspaceOutput, nil): self = .workspaceOutput
    case (.variableStore, nil): self = .variableStore
    case (.audioInputDevice, let id?): self = .audioInputDevice(id)
    case (.vfxVideoComponent, let id?): self = .vfxVideoComponent(id)
    case (.solidColorFillVideoComponent, let id?): self = .solidColorFillVideoComponent(id)
    case (.linearGradientFillVideoComponent, let id?): self = .linearGradientFillVideoComponent(id)
    case (.radialGradientFillVideoComponent, let id?): self = .radialGradientFillVideoComponent(id)
    case (.conicGradientFillVideoComponent, let id?): self = .conicGradientFillVideoComponent(id)
    case (.clockVideoComponent, let id?): self = .clockVideoComponent(id)
    case (.testPatternVideoComponent, let id?): self = .testPatternVideoComponent(id)
    case (.dynamicTextVideoComponent, let id?): self = .dynamicTextVideoComponent(id)
    case (.webWidgetVideoComponent, let id?): self = .webWidgetVideoComponent(id)
    case (.imageVideoComponent, let id?): self = .imageVideoComponent(id)
    case (.screenCaptureVideoComponent, let id?): self = .screenCaptureVideoComponent(id)
    case (.ocrVision, let id?): self = .ocrVision(id)
    case (.ldtxSceneDetectorVision, let id?): self = .ldtxSceneDetectorVision(id)
    case (.liveTranscriptionVision, let id?): self = .liveTranscriptionVision(id)
    default: return nil
    }
  }

  public var kind: WorkspaceInspectorKind {
    switch self {
    case .workspaceCanvas: .workspaceCanvas
    case .workspaceOutput: .workspaceOutput
    case .variableStore: .variableStore
    case .audioInputDevice: .audioInputDevice
    case .vfxVideoComponent: .vfxVideoComponent
    case .solidColorFillVideoComponent: .solidColorFillVideoComponent
    case .linearGradientFillVideoComponent: .linearGradientFillVideoComponent
    case .radialGradientFillVideoComponent: .radialGradientFillVideoComponent
    case .conicGradientFillVideoComponent: .conicGradientFillVideoComponent
    case .clockVideoComponent: .clockVideoComponent
    case .testPatternVideoComponent: .testPatternVideoComponent
    case .dynamicTextVideoComponent: .dynamicTextVideoComponent
    case .webWidgetVideoComponent: .webWidgetVideoComponent
    case .imageVideoComponent: .imageVideoComponent
    case .screenCaptureVideoComponent: .screenCaptureVideoComponent
    case .ocrVision: .ocrVision
    case .ldtxSceneDetectorVision: .ldtxSceneDetectorVision
    case .liveTranscriptionVision: .liveTranscriptionVision
    }
  }

  /// The internal ID of the selected resource; `nil` for the Workspace's own Inspectors.
  public var internalID: Int64? {
    switch self {
    case .workspaceCanvas, .workspaceOutput, .variableStore: nil
    case .audioInputDevice(let id), .vfxVideoComponent(let id),
      .solidColorFillVideoComponent(let id), .linearGradientFillVideoComponent(let id),
      .radialGradientFillVideoComponent(let id), .conicGradientFillVideoComponent(let id),
      .clockVideoComponent(let id), .testPatternVideoComponent(let id),
      .dynamicTextVideoComponent(let id), .webWidgetVideoComponent(let id),
      .imageVideoComponent(let id), .ocrVision(let id), .ldtxSceneDetectorVision(let id),
      .liveTranscriptionVision(let id), .screenCaptureVideoComponent(let id):
      id
    }
  }

  public func asRepresentation() -> WorkspaceInspectorSelectorRepresentation {
    WorkspaceInspectorSelectorRepresentation(kindID: kind.rawValue, internalID: internalID)
  }
}

public final class WorkspaceInspectorSelectorRepresentation: NSObject, NSSecureCoding {
  public static var supportsSecureCoding: Bool { true }

  public let kindID: Int
  public let internalID: Int64?

  public init(kindID: Int, internalID: Int64?) {
    self.kindID = kindID
    self.internalID = internalID
    super.init()
  }

  public var selector: WorkspaceInspectorSelector? {
    guard let kind = WorkspaceInspectorKind(rawValue: kindID) else { return nil }
    return WorkspaceInspectorSelector(kind: kind, internalID: internalID)
  }

  public required init?(coder: NSCoder) {
    guard coder.containsValue(forKey: "kindID") else { return nil }
    kindID = coder.decodeInteger(forKey: "kindID")
    internalID =
      coder.containsValue(forKey: "internalID")
      ? coder.decodeInt64(forKey: "internalID")
      : nil
    super.init()
  }

  public func encode(with coder: NSCoder) {
    coder.encode(kindID, forKey: "kindID")
    if let internalID {
      coder.encode(internalID, forKey: "internalID")
    }
  }
}
