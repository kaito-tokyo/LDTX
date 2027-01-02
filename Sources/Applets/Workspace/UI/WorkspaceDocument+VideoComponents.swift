// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

/// The message of one kind of video component, as the Inspectors read and edit it.
protocol WorkspaceVideoComponentCase: Equatable {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent)
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { get }
}

extension Ldtx_Workspace_V4_ScreenCaptureVideoComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .screenCaptureVideo(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .screenCaptureVideo(self) }
}

extension WorkspaceDocument {
  /// A copy inherits only saved settings. Its new identity has no capture session or layers.
  func addScreenCapture<Component: WorkspaceScreenCaptureVideo & WorkspaceVideoComponentCase>(
    _ type: Component.Type, name: String, copying sourceID: Int64? = nil,
    undoManager: UndoManager?
  ) -> Int64? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !isClosed, !isOutputActive, !name.isEmpty,
      !WorkspaceResourceAddition.existingNames(workspaceDefinition).contains(name)
    else { return nil }
    let source = sourceID.flatMap { videoComponent($0, as: type) }
    guard sourceID == nil || source != nil else { return nil }
    let id = WorkspaceInternalIDGenerator.shared.next(in: workspace)
    let wrapper = WorkspaceResourceFactory.makeScreenCapture(
      type, id: id, name: name, copying: source)
    if case .screenCaptureVideo(let screen) = wrapper.videoComponent,
      !screen.usesAutomaticSize && wrapper.renderingSize == nil
    {
      return nil
    }
    editWorkspace(undoManager: undoManager) { $0.definition.videoComponents.append(wrapper) }
    return id
  }

  /// The video component `id` when it is of kind `Component`.
  func videoComponent<Component: WorkspaceVideoComponentCase>(
    _ id: Int64, as _: Component.Type = Component.self
  ) -> Component? {
    workspaceDefinition.videoComponents.first { $0.internalID == id }?.videoComponent
      .flatMap(Component.init)
  }

  /// Applies `mutation` to the video component `id` as one Undo step. Nothing changes while
  /// output is active or after the Workspace closed, and an unchanged component records no step.
  /// A component that is gone, or no longer of kind `Component`, is reported.
  func editVideoComponent<Component: WorkspaceVideoComponentCase>(
    _ id: Int64, as _: Component.Type = Component.self, undoManager: UndoManager?,
    _ mutation: (inout Component) -> Void
  ) {
    guard !isOutputActive, !isClosed else { return }
    guard
      let index = workspaceDefinition.videoComponents.firstIndex(where: { $0.internalID == id }),
      var component = workspaceDefinition.videoComponents[index].videoComponent.flatMap(
        Component.init)
    else { return reportMissingEditTarget(id) }
    let previous = component
    mutation(&component)
    guard component != previous else { return }
    editWorkspace(undoManager: undoManager) {
      $0.definition.videoComponents[index].videoComponent = component.wrapped
    }
  }

  /// A binding to one field of the video component `id`; `fallback` is read while the component
  /// is missing, as when SwiftUI tears down its Inspector.
  func videoComponentBinding<Component: WorkspaceVideoComponentCase, Value>(
    _ id: Int64, _ keyPath: WritableKeyPath<Component, Value>, fallback: Value,
    undoManager: UndoManager?
  ) -> Binding<Value> {
    Binding(
      get: { [weak self] in
        self?.videoComponent(id, as: Component.self)?[keyPath: keyPath] ?? fallback
      },
      set: { [weak self] next in
        self?.editVideoComponent(id, as: Component.self, undoManager: undoManager) {
          $0[keyPath: keyPath] = next
        }
      })
  }

  /// A binding to one color of the video component `id` as a SwiftUI color. A color that has no
  /// extended sRGB form is not written.
  func videoComponentColorBinding<Component: WorkspaceVideoComponentCase>(
    _ id: Int64, _ keyPath: WritableKeyPath<Component, Ldtx_Workspace_V4_Color?>,
    fallback: Color, undoManager: UndoManager?
  ) -> Binding<Color> {
    Binding(
      get: {
        self.videoComponent(id, as: Component.self).flatMap {
          ($0[keyPath: keyPath] ?? .init()).extendedSRGBSwiftUIColor
        } ?? fallback
      },
      set: { next in
        guard let value = Ldtx_Workspace_V4_Color(extendedSRGBSwiftUIColor: next) else { return }
        self.editVideoComponent(id, as: Component.self, undoManager: undoManager) {
          $0[keyPath: keyPath] = value
        }
      })
  }
}

extension Ldtx_Workspace_V4_FillSolidColorComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .solidColorFill(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent {
    .solidColorFill(self)
  }
}

extension Ldtx_Workspace_V4_FillLinearGradientComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .linearGradientFill(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent {
    .linearGradientFill(self)
  }
}

extension Ldtx_Workspace_V4_FillRadialGradientComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .radialGradientFill(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent {
    .radialGradientFill(self)
  }
}

extension Ldtx_Workspace_V4_FillConicGradientComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .conicGradientFill(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent {
    .conicGradientFill(self)
  }
}

extension Ldtx_Workspace_V4_VfxSourceComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .vfxSource(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .vfxSource(self) }
}

extension Ldtx_Workspace_V4_ClockComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .clock(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .clock(self) }
}

extension Ldtx_Workspace_V4_TestPatternComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .testPattern(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .testPattern(self) }
}

extension Ldtx_Workspace_V4_DynamicTextComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .dynamicText(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .dynamicText(self) }
}

extension Ldtx_Workspace_V4_WebWidgetComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .webWidget(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .webWidget(self) }
}

extension Ldtx_Workspace_V4_ImageComponent: WorkspaceVideoComponentCase {
  init?(_ component: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent) {
    guard case .image(let value) = component else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VideoComponentWrapper.VideoComponent { .image(self) }
}
