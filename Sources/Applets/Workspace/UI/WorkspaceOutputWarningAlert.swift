// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Asks whether to continue starting output despite a warning, such as Twitch rating this Mac
/// below its recommendation for Enhanced Broadcasting.
private struct WorkspaceOutputWarningAlert: ViewModifier {
  let stateService: WorkspaceDocument

  func body(content: Content) -> some View {
    let warning = stateService.pendingOutputWarning
    content
      .alert(
        warning?.title ?? "",
        isPresented: Binding(
          get: { stateService.pendingOutputWarning != nil },
          set: { presented in
            if !presented { stateService.resolveOutputWarning(proceed: false) }
          }),
        presenting: warning
      ) { _ in
        Button("Continue") { stateService.resolveOutputWarning(proceed: true) }
        Button("Cancel", role: .cancel) { stateService.resolveOutputWarning(proceed: false) }
      } message: { warning in
        Text(warning.message)
      }
  }
}

extension View {
  public func workspaceOutputWarningAlert(stateService: WorkspaceDocument) -> some View {
    modifier(WorkspaceOutputWarningAlert(stateService: stateService))
  }
}
