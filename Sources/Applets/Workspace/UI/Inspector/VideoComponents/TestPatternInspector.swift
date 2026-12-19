// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

struct TestPatternInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  var body: some View {
    Form {
      VideoComponentProgramLayers(
        stateService: stateService, appletData: appletData, componentID: internalID)
      formContent
      WorkspaceResourceDeleteButton(
        stateService: stateService, kind: .videoComponent, id: internalID)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    Section("Test Pattern") {
      if component != nil {
        TextField("Name", text: nameBinding)
          .groupsWorkspaceEdits()
          .disabled(stateService.isOutputActive)
      } else {
        Text("This item is no longer present in the Workspace.")
          .foregroundStyle(.secondary)
      }
    }

  }

  private var component: Ldtx_Workspace_V4_TestPatternComponent? {
    stateService.videoComponent(internalID)
  }

  private var nameBinding: Binding<String> {
    stateService.videoComponentBinding(
      internalID, \Ldtx_Workspace_V4_TestPatternComponent.displayName, fallback: nil,
      undoManager: undoManager
    ).defaulting(to: "")
  }
}
