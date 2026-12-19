// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

struct TestPatternInspector: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  var body: some View {
    Form {
      VideoComponentProgramLayers(
        document: document, appletData: appletData, componentID: internalID)
      formContent
      WorkspaceResourceDeleteButton(
        document: document, kind: .videoComponent, id: internalID)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    Section("Test Pattern") {
      if component != nil {
        TextField("Name", text: nameBinding)
          .groupsWorkspaceEdits()
          .disabled(document.isOutputActive)
      } else {
        Text("This item is no longer present in the Workspace.")
          .foregroundStyle(.secondary)
      }
    }

  }

  private var component: Ldtx_Workspace_V4_TestPatternComponent? {
    document.videoComponent(internalID)
  }

  private var nameBinding: Binding<String> {
    document.videoComponentBinding(
      internalID, \Ldtx_Workspace_V4_TestPatternComponent.displayName, fallback: nil,
      undoManager: undoManager
    ).defaulting(to: "")
  }
}
