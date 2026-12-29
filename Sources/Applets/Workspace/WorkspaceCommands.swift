// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletUI
import SwiftUI

private struct WorkspaceUndoDisabledKey: FocusedValueKey {
  typealias Value = Bool
}

extension FocusedValues {
  @Entry public var workspaceCoordinator: WorkspaceAppletCoordinator?

  var workspaceUndoDisabled: Bool? {
    get { self[WorkspaceUndoDisabledKey.self] }
    set { self[WorkspaceUndoDisabledKey.self] = newValue }
  }
}

public struct WorkspaceCommands: Commands {
  @FocusedValue(\.workspaceUndoDisabled) private var isUndoDisabled
  @FocusedValue(\.workspaceCoordinator) private var workspace

  public init() {}

  public var body: some Commands {
    CommandMenu("Output") {
      Button("Show Output Status") { workspace?.showOutputStatus() }
        .disabled(workspace?.canShowOutputStatus != true)
      Divider()
      ForEach(WorkspaceOutputCommand.allCases, id: \.self) { command in
        Button(command.rawValue) {
          guard let workspace else { return }
          Task { await command.perform(in: workspace) }
        }
        .disabled(!command.isEnabled(in: workspace))
      }
      Divider()
      Button("Cut Recording") {
        guard let workspace else { return }
        Task { await workspace.cutRecording() }
      }
      .disabled(workspace?.canCutRecording != true)
      ForEach([WorkspaceAction.showRecordingInFinder, .captureScreenshots], id: \.self) { action in
        Button(action.title(showsPause: false)) {
          guard let workspace else { return }
          Task { await workspace.perform(action) }
        }
        .disabled(workspace?.actionState(action).isEnabled != true)
      }
    }
    if isUndoDisabled == true {
      CommandGroup(replacing: .undoRedo) {
        Button("Undo") {}
          .keyboardShortcut("z", modifiers: .command)
          .disabled(true)
        Button("Redo") {}
          .keyboardShortcut("z", modifiers: [.command, .shift])
          .disabled(true)
      }
    }
  }
}

// Stable menu titles let users assign distinct shortcuts in macOS. Recheck the
// phase at dispatch so a delayed Start cannot become a Pause or vice versa.
enum WorkspaceOutputCommand: String, CaseIterable {
  case start = "Start Output"
  case pause = "Pause Output"
  case resume = "Resume Output"
  case stop = "Stop Output"

  @MainActor func isEnabled(in workspace: WorkspaceAppletCoordinator?) -> Bool {
    guard let workspace else { return false }
    let state = workspace.document.recordingState
    if self == .stop { return workspace.actionState(.stopOutput).isEnabled }
    guard workspace.actionState(.startPauseOutput).isEnabled else { return false }
    switch (self, state) {
    case (.start, .idle), (.start, .failed), (.pause, .recording), (.resume, .paused): return true
    default: return false
    }
  }

  @MainActor func perform(in workspace: WorkspaceAppletCoordinator) async {
    guard isEnabled(in: workspace) else { return }
    await workspace.perform(self == .stop ? .stopOutput : .startPauseOutput)
  }
}

extension WorkspaceAppletCoordinator {
  var canShowOutputStatus: Bool { !document.isClosed && !isClosing }

  func showOutputStatus() {
    guard canShowOutputStatus else { return }
    document.inspectorSelector = .workspaceOutput
    document.isInspectorVisible = true
    document.requestsOutputStatus = true
  }
}
