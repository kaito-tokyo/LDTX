// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

struct AudioInputDeviceDeleteButton: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let deviceID: Int64

  var body: some View {
    Section {
      HStack {
        Spacer()
        Button("Delete", role: .destructive) {
          AudioInputDeviceDeletion.delete(deviceID, from: stateService, undoManager: undoManager)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.red)
        .accessibilityIdentifier("deleteAudioInputDevice")
      }
      if AudioInputDeviceDeletion.hasVisionInputReference(deviceID, in: stateService) {
        Text("Change the audio input of Visions using this device before deleting it.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .disabled(!AudioInputDeviceDeletion.canDelete(deviceID, in: stateService))
  }
}

@MainActor
enum AudioInputDeviceDeletion {
  static func hasVisionInputReference(_ deviceID: Int64, in stateService: WorkspaceDocument)
    -> Bool
  {
    stateService.workspaceDefinition.visions.contains { wrapper in
      guard case .liveTranscriptionVision(let vision)? = wrapper.vision else { return false }
      return vision.audioInputDeviceInternalIDIfPresent == deviceID
    }
  }

  static func canDelete(_ deviceID: Int64, in stateService: WorkspaceDocument) -> Bool {
    !stateService.isOutputActive && !stateService.isClosed
      && !hasVisionInputReference(deviceID, in: stateService)
      && stateService.workspaceDefinition.audioDevices.contains { $0.internalID == deviceID }
  }

  static func delete(
    _ deviceID: Int64, from stateService: WorkspaceDocument, undoManager: UndoManager? = nil
  ) {
    guard canDelete(deviceID, in: stateService) else { return }

    var definition = stateService.workspaceDefinition
    var preferences = stateService.workspacePreferences
    definition.audioDevices.removeAll { $0.internalID == deviceID }
    preferences.audioChannelGainsDecibels.removeValue(forKey: deviceID)
    preferences.audioChannelMuted.removeValue(forKey: deviceID)
    preferences.audioMixMembership.removeValue(forKey: deviceID)
    func removingReferences(_ program: Ldtx_Workspace_V4_ProgramPreferences)
      -> Ldtx_Workspace_V4_ProgramPreferences
    {
      var program = program
      program.audioChannelMuted.removeValue(forKey: deviceID)
      return program
    }
    preferences.landscapeProgramPreferences = preferences.landscapeProgramPreferences.mapValues(
      removingReferences)
    preferences.portraitProgramPreferences = preferences.portraitProgramPreferences.mapValues(
      removingReferences)

    // Both sections are one synchronous document edit and one Undo action.
    // Retain app-local device assignments so Undo can restore the device with its assignment.
    stateService.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition = definition
      workspace.preferences = preferences
    }
    if stateService.inspectorSelector?.internalID == deviceID {
      stateService.inspectorSelector = nil
    }
  }
}
