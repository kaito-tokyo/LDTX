// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

struct AudioInputDeviceInspector: View {
  @Environment(\.undoManager) private var undoManager
  weak var documentContext: (any WorkspaceDocumentContext)? = nil
  let document: WorkspaceDocument
  let internalID: Int64
  let deviceRegistry: any WorkspaceDeviceRegistry
  @Bindable var appletData: WorkspaceAppletData

  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  var body: some View {
    Form {
      formContent
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    if device != nil {
      Section("Audio Input Device") {
        TextField("Name", text: nameBinding)
          .groupsWorkspaceEdits()
          .disabled(document.isOutputActive)
        if documentContext != nil {
          WorkspacePhysicalDeviceField(
            title: "Physical Device", internalID: internalID, isAudio: true,
            document: document, appletData: appletData, deviceRegistry: deviceRegistry,
            runtimeActions: runtimeActions
          )
          // The field keeps a picker draft per device, unlike the rest of this Form.
          .id(internalID)
        }
      }
      AudioSourceMixSection(document: document, internalID: internalID)
      WorkspaceResourceDeleteButton(document: document, kind: .audioDevice, id: internalID)
    } else {
      missingItem
    }

  }

  private var device: Ldtx_Workspace_V4_AudioInputDevice? {
    document.workspaceDefinition.audioDevices.first { $0.internalID == internalID }
  }

  private var nameBinding: Binding<String> {
    let historyRevision = document.historyRevision
    return Binding(
      get: { device?.displayName ?? "" },
      set: { name in
        // The field editor can send its old text when it resigns after Undo or Redo.
        guard document.historyRevision == historyRevision else { return }
        updateInputDevice { wrapper in
          wrapper.displayName = name
        }
      }
    )
  }

  private var missingItem: some View {
    Section("Audio Input Device") {
      Text("This item is no longer present in the Workspace.")
        .foregroundStyle(.secondary)
    }
  }
  private func updateInputDevice(_ mutation: (inout Ldtx_Workspace_V4_AudioInputDevice) -> Void) {
    var definition = document.workspaceDefinition
    guard
      let index = definition.audioDevices.firstIndex(where: { $0.internalID == internalID })
    else { return document.reportMissingEditTarget(internalID) }
    mutation(&definition.audioDevices[index])
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition = definition
    }
  }

}
