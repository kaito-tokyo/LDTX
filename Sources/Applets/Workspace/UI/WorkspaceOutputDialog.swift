// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

public enum WorkspaceOutputCommand: String, CaseIterable, Sendable {
  case start = "Start Output"
  case pause = "Pause Output"
  case resume = "Resume Output"
  case stop = "Stop Output"

  public func applies(to state: WorkspaceRecordingState) -> Bool {
    switch (self, state) {
    case (.start, .idle), (.start, .failed), (.pause, .recording), (.resume, .paused): true
    case (.stop, _): state.canStop
    default: false
    }
  }
}

/// The identity distinguishes a response to an old sheet from the one now shown.
public struct WorkspaceOutputDialog: Identifiable, Equatable, Sendable {
  public let id = UUID()
  public let command: WorkspaceOutputCommand
  /// The sheet and its asynchronous response must refer to the same destinations.
  public let settings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4

  public init(
    _ command: WorkspaceOutputCommand, settings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4
  ) {
    self.command = command
    self.settings = settings
  }
}

struct WorkspaceOutputDialogView: View {
  let dialog: WorkspaceOutputDialog
  let respond: (WorkspaceOutputDialog, Bool) -> Void

  var message: String {
    switch dialog.command {
    case .start, .resume:
      let settings = dialog.settings
      var destinations: [String] = []
      if settings.recordsLandscape || settings.recordsPortrait {
        destinations.append("local recording")
      }
      if settings.youtubeEnabled == true { destinations.append("YouTube") }
      if settings.twitchEnabled == true { destinations.append("Twitch") }
      guard !destinations.isEmpty else { return "No output destinations are enabled." }
      return "Output includes " + destinations.formatted() + "."
    case .pause:
      return
        "Pausing finishes the current recording and disconnects live streams. Resume Output starts a new session."
    case .stop:
      return "This ends the current output session. To start again, choose Start Output."
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(dialog.command.rawValue + "?").font(.headline)
      Text(message).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { respond(dialog, false) }
          .keyboardShortcut(.cancelAction)
          .accessibilityIdentifier("workspace.output.cancel")
        Button(dialog.command.rawValue) { respond(dialog, true) }
          .keyboardShortcut(.defaultAction)
          .accessibilityIdentifier("workspace.output.confirm")
      }
    }
    .padding(20)
    .frame(width: 400)
  }
}
