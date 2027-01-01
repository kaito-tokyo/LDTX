// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

extension Ldtx_Workspace_V4_VideoComponentWrapper {
  public var internalID: Int64? {
    switch videoComponent {
    case .solidColorFill(let component): component.internalID
    case .linearGradientFill(let component): component.internalID
    case .radialGradientFill(let component): component.internalID
    case .conicGradientFill(let component): component.internalID
    case .vfxSource(let component): component.internalID
    case .clock(let component): component.internalID
    case .screenCaptureVideo(let component): component.internalID
    case .directScreenCaptureVideo(let component): component.internalID
    case .dynamicText(let component): component.internalID
    case .testPattern(let component): component.internalID
    case .webWidget(let component): component.internalID
    case .image(let component): component.internalID
    case nil: nil
    }
  }

  public var displayName: String? {
    switch videoComponent {
    case .solidColorFill(let component): component.displayName
    case .linearGradientFill(let component): component.displayName
    case .radialGradientFill(let component): component.displayName
    case .conicGradientFill(let component): component.displayName
    case .vfxSource(let component): component.displayName
    case .clock(let component): component.displayName
    case .screenCaptureVideo(let component): component.displayName
    case .directScreenCaptureVideo(let component): component.displayName
    case .dynamicText(let component): component.displayName
    case .testPattern(let component): component.displayName
    case .webWidget(let component): component.displayName
    case .image(let component): component.displayName
    case nil: nil
    }
  }

  public var canBeVisionInput: Bool {
    switch videoComponent {
    case .vfxSource: true
    case .screenCaptureVideo, .directScreenCaptureVideo: false
    case .solidColorFill, .linearGradientFill, .radialGradientFill, .conicGradientFill,
      .clock, .dynamicText, .testPattern, .webWidget, .image, nil:
      false
    }
  }

  public var renderingSize: (width: UInt32, height: UInt32)? {
    switch videoComponent {
    case .screenCaptureVideo(let value):
      screenCaptureSize(value)
    case .directScreenCaptureVideo:
      nil  // Determined by the selected content, never by the document.
    case .vfxSource(let component):
      if let width = component.deviceWidth, let height = component.deviceHeight {
        (width, height)
      } else {
        nil
      }
    case .solidColorFill, .linearGradientFill, .radialGradientFill, .conicGradientFill,
      .clock, .dynamicText, .testPattern, .webWidget, .image, nil:
      nil
    }
  }
}

public protocol WorkspaceScreenCaptureVideo {
  init()
  var internalID: Int64? { get set }
  var displayName: String? { get set }
  var hidesCursor: Bool? { get set }
}

extension Ldtx_Workspace_V4_ScreenCaptureVideoComponent: WorkspaceScreenCaptureVideo {
  /// Absence of both dimensions selects the live backing size.
  public var usesAutomaticSize: Bool { width == nil && height == nil }
}
extension Ldtx_Workspace_V4_DirectScreenCaptureVideoComponent: WorkspaceScreenCaptureVideo {}

private func screenCaptureSize(_ value: Ldtx_Workspace_V4_ScreenCaptureVideoComponent)
  -> (width: UInt32, height: UInt32)?
{
  guard let width = value.width, let height = value.height,
    width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2)
  else { return nil }
  return (width, height)
}
