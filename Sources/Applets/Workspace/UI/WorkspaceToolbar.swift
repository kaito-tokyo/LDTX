// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

extension View {
  public func workspaceToolbar(
    document: WorkspaceDocument,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?
  ) -> some View {
    modifier(WorkspaceToolbarPresenter(document: document, runtimeActions: runtimeActions))
  }
}

private struct WorkspaceToolbarPresenter: ViewModifier {
  let document: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  @State private var windowWidth: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .onGeometryChange(for: CGFloat.self, of: \.size.width) { windowWidth = $0 }
      .toolbar {
        WorkspaceToolbar(
          document: document, runtimeActions: runtimeActions, windowWidth: windowWidth)
      }
      .toolbar(removing: .title)
  }
}

private struct WorkspaceToolbar: ToolbarContent {
  let document: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  let windowWidth: CGFloat

  var body: some ToolbarContent {
    ToolbarItem(id: "workspace.toggleSidebar", placement: .navigation) {
      Button("Toggle Sidebar", systemImage: "sidebar.left") {
        document.isSidebarVisible.toggle()
      }
      .accessibilityIdentifier("workspace.toggleSidebar")
    }
    ForEach(WorkspaceAction.allCases, id: \.self) { action in
      ToolbarItem(id: "workspace.\(action.rawValue)", placement: .navigation) {
        WorkspaceActionButton(
          action: action, runtimeActions: runtimeActions)
      }
      // Output controls must stay reachable in a narrow window, ahead of the launcher links.
      .visibilityPriority(action.isOutputControl ? .high : .automatic)
    }
    ToolbarItem(id: "workspace.cutRecording", placement: .navigation) {
      Button("Cut Recording", systemImage: "scissors") {
        Task { await runtimeActions()?.cutRecording() }
      }
      .disabled(!(runtimeActions()?.canCutRecording ?? false))
      .accessibilityIdentifier("workspace.cutRecording")
    }
    .visibilityPriority(.high)
    ToolbarItem(id: "workspace.reloadWebWidgets", placement: .navigation) {
      Button("Reload Web Widgets", systemImage: "arrow.clockwise") {
        runtimeActions()?.reloadAllWebWidgets()
      }
      .disabled(!(runtimeActions()?.hasWebWidgets ?? false))
      .accessibilityIdentifier("workspace.reloadWebWidgets")
    }
    WorkspaceLauncherToolbarItems(
      document: document, runtimeActions: runtimeActions, windowWidth: windowWidth)
    ToolbarItem(id: "workspace.toggleInspector", placement: .primaryAction) {
      Button("Toggle Inspector", systemImage: "sidebar.right") {
        document.isInspectorVisible.toggle()
      }
      .accessibilityIdentifier("workspace.toggleInspector")
    }
  }
}

private struct WorkspaceActionButton: View {
  let action: WorkspaceAction
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?

  var body: some View {
    let state = runtimeActions()?.actionState(action) ?? .init(isEnabled: false)
    Button(
      action.title(showsPause: state.showsPause),
      systemImage: action.systemImage(showsPause: state.showsPause)
    ) {
      Task { await runtimeActions()?.perform(action) }
    }
    .disabled(!state.isEnabled)
    .accessibilityIdentifier("workspace.\(action.rawValue)")
  }
}

extension WorkspaceAction {
  /// Whether the action starts, pauses or stops output.
  var isOutputControl: Bool {
    switch self {
    case .stopOutput, .startPauseOutput: true
    case .captureScreenshots, .showRecordingInFinder: false
    }
  }
}
