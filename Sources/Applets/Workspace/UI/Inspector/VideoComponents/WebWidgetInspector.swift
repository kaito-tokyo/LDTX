// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

/// Edits a Web Widget's appearance and shows what the runtime is doing with its saved page.
///
/// Appearance edits are synchronous Document edits with Undo, like every other Inspector. The page
/// itself follows the saved Workspace, so Reload acts on the runtime only and changes nothing in
/// the Document.
struct WebWidgetInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64
  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  var body: some View {
    Form {
      VideoComponentProgramLayers(
        stateService: stateService, appletData: appletData, componentID: internalID)
      if let component {
        appearance(component)
          .disabled(stateService.isOutputActive || stateService.isClosed)
        page
      } else {
        Section("Web Widget") {
          Text("This item is no longer present in the Workspace.")
            .foregroundStyle(.secondary)
        }
      }
      VideoComponentDeleteButton(stateService: stateService, componentID: internalID)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private func appearance(_ component: Ldtx_Workspace_V4_WebWidgetComponent) -> some View {
    Section("Web Widget") {
      TextField("Name", text: binding(\.displayName, default: "", undoManager: undoManager))
      TextField(
        "URL", text: binding(\.url, default: "", undoManager: undoManager), prompt: Text("https://")
      )
      .autocorrectionDisabled()
      .accessibilityIdentifier("webWidgetURLField")
      if !WorkspaceBundleValidatorV4.isValidWebWidgetURL(component.url) {
        Text("Enter an absolute https or http URL.")
          .font(.caption).foregroundStyle(.red)
      }
      LabeledContent("Width") {
        IntegerField("Width", value: binding(\.viewportWidth, default: 0, undoManager: undoManager))
          .frame(width: 90)
          .accessibilityIdentifier("webWidgetWidthField")
      }
      LabeledContent("Height") {
        IntegerField(
          "Height", value: binding(\.viewportHeight, default: 0, undoManager: undoManager)
        )
        .frame(width: 90)
        .accessibilityIdentifier("webWidgetHeightField")
      }
      if !WorkspaceBundleValidatorV4.isValidWebWidgetViewport(
        width: component.viewportWidth, height: component.viewportHeight)
      {
        Text(
          "Width and height must be from 1 to 4096 pixels, and at most 8,388,608 pixels in total."
        )
        .font(.caption).foregroundStyle(.red)
      }
      Toggle("Custom Frame Rate", isOn: customFrameRateBinding(undoManager: undoManager))
      if component.frameRate != nil {
        LabeledContent("Frame Rate (fps)") {
          IntegerField(
            "Frame Rate", value: binding(\.frameRate, default: 30, undoManager: undoManager)
          )
          .frame(width: 90)
          .accessibilityIdentifier("webWidgetFrameRateField")
        }
        if let frameRate = component.frameRate,
          !WorkspaceBundleValidatorV4.webWidgetFrameRateRange.contains(frameRate)
        {
          Text("The frame rate must be from 1 to 60 frames per second.")
            .font(.caption).foregroundStyle(.red)
        }
      }
      Text(
        "The viewport is the page's layout size in CSS pixels. Without a custom frame rate, the page runs at 30 frames per second."
      )
      .font(.caption).foregroundStyle(.secondary)
    }
  }

  private var page: some View {
    Section("Page") {
      LabeledContent("Status") {
        Text(Self.statusDescription(status))
          .accessibilityIdentifier("webWidgetStatus")
      }
      HStack {
        Spacer()
        Button("Reload", action: reload)
          .disabled(status == nil || stateService.isClosed)
          .accessibilityIdentifier("reloadWebWidget")
      }
      Text("The page follows the saved Workspace. Save to apply changes to it.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }

  /// Loads the saved page again. Acts on the runtime only; the Document is not changed.
  func reload() {
    guard !stateService.isClosed else { return }
    runtimeActions()?.reloadWebWidget(internalID: internalID)
  }

  var status: WorkspaceWebWidgetStatus? {
    runtimeActions()?.webWidgetStatus(internalID: internalID)
  }

  static func statusDescription(_ status: WorkspaceWebWidgetStatus?) -> String {
    switch status {
    case .loading: "Loading…"
    case .running: "Running"
    case .retrying(let failures):
      failures == 1
        ? "Failed to load. Retrying…" : "Failed to load \(failures) times. Retrying…"
    case nil: "Not running. Save the Workspace to start the page."
    }
  }

  var component: Ldtx_Workspace_V4_WebWidgetComponent? {
    stateService.workspaceDefinition.videoComponents.first { $0.internalID == internalID }.flatMap {
      guard case .webWidget(let widget) = $0.videoComponent else { return nil }
      return widget
    }
  }

  func binding<T: Equatable>(
    _ key: WritableKeyPath<Ldtx_Workspace_V4_WebWidgetComponent, T?>, default fallback: T,
    undoManager: UndoManager?
  ) -> Binding<T> {
    Binding(
      get: { component?[keyPath: key] ?? fallback },
      set: { next in edit(undoManager: undoManager) { $0[keyPath: key] = next } })
  }

  /// Whether the frame rate is stored. Turning it off removes it, which means 30 frames per
  /// second; turning it on stores 30 to start from.
  func customFrameRateBinding(undoManager: UndoManager?) -> Binding<Bool> {
    Binding(
      get: { component?.frameRate != nil },
      set: { isOn in
        edit(undoManager: undoManager) { $0.frameRate = isOn ? ($0.frameRate ?? 30) : nil }
      })
  }

  /// Applies `mutation` to the component as one Document edit with Undo. Nothing is recorded
  /// when the component is unchanged, missing, or output is active.
  func edit(
    undoManager: UndoManager?, _ mutation: (inout Ldtx_Workspace_V4_WebWidgetComponent) -> Void
  ) {
    guard !stateService.isOutputActive, !stateService.isClosed, var value = component,
      let index = stateService.workspaceDefinition.videoComponents.firstIndex(where: {
        $0.internalID == internalID
      })
    else { return }
    let previous = value
    mutation(&value)
    guard value != previous else { return }
    stateService.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition.videoComponents[index].videoComponent = .webWidget(value)
    }
  }
}
