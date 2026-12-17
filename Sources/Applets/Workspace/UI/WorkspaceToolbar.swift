// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

public struct WorkspaceToolbar: ToolbarContent {
  let stateService: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?

  public init(
    stateService: WorkspaceDocument,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?
  ) {
    self.stateService = stateService
    self.runtimeActions = runtimeActions
  }

  public var body: some ToolbarContent {
    ToolbarItem(id: "workspace.toggleSidebar", placement: .navigation) {
      Button("Toggle Sidebar", systemImage: "sidebar.left") {
        stateService.isSidebarVisible.toggle()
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
    ToolbarItem(id: "workspace.reloadWebWidgets", placement: .navigation) {
      Button("Reload Web Widgets", systemImage: "arrow.clockwise") {
        runtimeActions()?.reloadAllWebWidgets()
      }
      .disabled(!(runtimeActions()?.hasWebWidgets ?? false))
      .accessibilityIdentifier("workspace.reloadWebWidgets")
    }
    WorkspaceLauncherToolbarItems(stateService: stateService, runtimeActions: runtimeActions)
    ToolbarItem(id: "workspace.toggleInspector", placement: .primaryAction) {
      Button("Toggle Inspector", systemImage: "sidebar.right") {
        stateService.isInspectorVisible.toggle()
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
