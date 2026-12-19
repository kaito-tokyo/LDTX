// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

private struct WorkspaceErrorAlert: ViewModifier {
  let document: WorkspaceDocument
  @State private var error: NSError?

  func body(content: Content) -> some View {
    content
      .onChange(of: document.operationErrors, initial: true) { _, errors in
        error = document.isClosed ? nil : errors.first
      }
      .alert(
        error?.localizedDescription ?? "",
        isPresented: Binding(
          get: { error != nil },
          set: { presented in
            guard !presented else { return }
            error = nil
            if !document.operationErrors.isEmpty { document.operationErrors.removeFirst() }
          })
      ) {
        Button("OK") {}
      } message: {
        Text(
          [error?.localizedFailureReason, error?.localizedRecoverySuggestion]
            .compactMap { $0 }.joined(separator: "\n\n"))
      }
  }
}

extension View {
  public func workspaceErrorAlert(document: WorkspaceDocument) -> some View {
    modifier(WorkspaceErrorAlert(document: document))
  }
}
