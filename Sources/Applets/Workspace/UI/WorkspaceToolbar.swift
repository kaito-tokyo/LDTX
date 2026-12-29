// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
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
          action: action, document: document, runtimeActions: runtimeActions)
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
  let document: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?

  var body: some View {
    let state = runtimeActions()?.actionState(action) ?? .init(isEnabled: false)
    // The native toolbar also uses this title in its overflow menu and accessibility tree.
    let title =
      action == .startPauseOutput && document.recordingState == .paused
      ? "Resume Output" : action.title(showsPause: state.showsPause)
    let button = Button(
      title,
      systemImage: action.systemImage(showsPause: state.showsPause)
    ) {
      Task { await runtimeActions()?.perform(action) }
    }
    .disabled(!state.isEnabled)
    .accessibilityIdentifier("workspace.\(action.rawValue)")
    if action == .startPauseOutput {
      // Focusing the control reads its state without invoking a command or changing output.
      button.accessibilityValue(document.outputStatusDescription)
    } else {
      button
    }
  }
}

extension WorkspaceDocument {
  /// The output session's state, independent of the editable settings and stream keys.
  var outputStatusDescription: String {
    var parts: [String] = []
    switch recordingState {
    case .idle:
      // Admission can fail before the session changes state.
      return outputFailureMessage == nil
        ? "Output idle" : "Output idle. Start failed. Check Issues."
    case .starting: parts.append("Starting output")
    case .recording: parts.append(isLocalRecording ? "Recording locally" : "Output active")
    case .pausing: return "Pausing output"
    case .paused:
      return outputFailureMessage == nil
        ? "Output paused" : "Output paused. Resume failed. Check Issues."
    case .stopping: return "Stopping output"
    case .failed: return "Output failed. Check Issues."
    }
    for destination in WorkspaceStreamStatus.Destination.allCases {
      guard let status = streamStatus[destination] else { continue }
      let name =
        switch destination {
        case .youtubeLandscape: "YouTube Landscape"
        case .youtubePortrait: "YouTube Portrait"
        case .twitch: "Twitch"
        }
      let phase =
        switch status.phase {
        case .connecting: "connecting"
        case .sending: "sending"
        case .reconnecting(let attempt): "reconnecting, attempt \(attempt)"
        case .stopped: "stopped"
        }
      parts.append("\(name) \(phase)")
      if status.reconnectAttempts > 0, status.phase == .sending {
        parts.append(
          "\(status.reconnectAttempts) reconnect \(status.reconnectAttempts == 1 ? "attempt" : "attempts")"
        )
      }
      if status.droppedSamples > 0 {
        let samples = status.droppedSamples == 1 ? "media sample" : "media samples"
        parts.append("\(status.droppedSamples) \(samples) dropped during reconnects")
      }
    }
    return parts.joined(separator: ". ")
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
