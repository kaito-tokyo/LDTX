// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXRichText
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite @MainActor
  struct AudioInputDeviceDeletionIntegrationTestSuite {
    private static func makeState() -> WorkspaceDocument {
      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [100, 200].map { id in
          .with {
            $0.internalID = Int64(id)
            $0.displayName = "Program \(id)"
          }
        }
        workspace.definition.audioDevices = [10, 20].map { id in
          .with {
            $0.internalID = Int64(id)
            $0.displayName = "Microphone \(id)"
          }
        }
        workspace.preferences.audioChannelGainsDecibels = [
          10: .with { $0.set(num: -6, den: 1) },
          20: .with { $0.set(num: 3, den: 1) },
        ]
        workspace.preferences.audioChannelMuted = [10: true, 20: true]
        workspace.preferences.setAudioChannel(10, joins: false, mix: .vod)
        workspace.preferences.setAudioChannel(20, joins: false, mix: .portrait)
        let program = Ldtx_Workspace_V4_ProgramPreferences.with {
          $0.audioChannelMuted = [10: true, 20: false]
          $0.audioMasterVolumeDecibels = .with { $0.set(num: -30, den: 10) }
        }
        for id: Int64 in [100, 200] {
          workspace.preferences.landscapeProgramPreferences[id] = program
          workspace.preferences.portraitProgramPreferences[id] = program
        }
      }
      return state
    }

    @Test("Deleting an Audio Input Device clears its gain, mute, membership and Program mutes")
    func deletionClearsGainAndProgramMutes() throws {
      let state = Self.makeState()
      state.inspectorSelector = .audioInputDevice(10)
      WorkspaceResourceDeletion.delete(10, kind: .audioDevice, from: state)
      expectEqual(state.workspaceDefinition.audioDevices.compactMap(\.internalID), [20])
      expectEqual(state.workspacePreferences.audioChannelGainsDecibels.keys.sorted(), [20])
      expectEqual(state.workspacePreferences.audioChannelMuted, [20: true])
      expectEqual(state.workspacePreferences.audioMixMembership.keys.sorted(), [20])
      expectTrue(state.inspectorSelector == nil)
      for preferences in [
        state.workspacePreferences.landscapeProgramPreferences,
        state.workspacePreferences.portraitProgramPreferences,
      ] {
        for id: Int64 in [100, 200] {
          let value = try require(preferences[id])
          expectEqual(value.audioChannelMuted, [20: false])
          expectEqual(value.audioMasterVolumeDecibels, .with { $0.set(num: -30, den: 10) })
        }
      }
      expectTrue(
        WorkspaceBundleValidatorV4.validationIssues(
          in: state.workspaceDefinition,
          preferences: state.workspacePreferences
        ).isEmpty)
    }

    @Test("A Live Transcription Vision input cannot be deleted")
    func deletionKeepsLiveTranscriptionInput() {
      let state = Self.makeState()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLiveTranscriptionVision(
            id: 30, name: "Transcript", audioDeviceID: 10, locale: "ja-JP")
        ]
      }
      let original = state.editingWorkspace
      expectTrue(!WorkspaceResourceDeletion.canDelete(10, kind: .audioDevice, in: state))
      WorkspaceResourceDeletion.delete(10, kind: .audioDevice, from: state)
      expectTrue(state.editingWorkspace == original)
      expectTrue(WorkspaceResourceDeletion.canDelete(20, kind: .audioDevice, in: state))
    }

    @Test("LUB-1048.32: A Vision is deleted unless a Dynamic Text shows its values")
    func visionDeletionFollowsDynamicTextReferences() throws {
      let state = Self.makeState()
      let content = NSAttributedString(
        attachment: try LDTXVariableReference(id: "30", sel: "text").attachment())
      var text = try WorkspaceResourceFactory.makeDynamicText(id: 40, name: "Text")
      guard case .dynamicText(var component) = text.videoComponent else {
        Issue.record("Missing dynamic text")
        return
      }
      component.rtfdDocument = try LDTXRichTextDocument(content).rtfd
      text.videoComponent = .dynamicText(component)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeLiveTranscriptionVision(
            id: 30, name: "Transcript", audioDeviceID: 10, locale: "ja-JP")
        ]
        workspace.definition.videoComponents = [text]
      }
      let original = state.editingWorkspace
      expectTrue(WorkspaceResourceDeletion.isInUse(30, kind: .vision, in: state))
      WorkspaceResourceDeletion.delete(30, kind: .vision, from: state)
      expectTrue(state.editingWorkspace == original)

      state.editWorkspace(undoManager: nil) { $0.definition.videoComponents = [] }
      state.inspectorSelector = .liveTranscriptionVision(30)
      WorkspaceResourceDeletion.delete(30, kind: .vision, from: state)
      expectTrue(state.workspaceDefinition.visions.isEmpty)
      expectTrue(state.inspectorSelector == nil)
    }

    @Test("Deleting an Audio Input Device is one Undo step")
    func deletionIsOneUndoStep() {
      let state = Self.makeState()
      let original = state.editingWorkspace
      let undoManager = UndoManager()
      WorkspaceResourceDeletion.delete(
        10, kind: .audioDevice, from: state, undoManager: undoManager)
      expectTrue(state.editingWorkspace != original)
      undoManager.undo()
      expectEqual(state.editingWorkspace, original)
      expectTrue(!undoManager.canUndo)
    }

    struct DeletionState: Sendable, Codable {
      let outputActive: Bool
      let closed: Bool
      let targetID: Int64
    }

    @Test(
      "Unavailable Audio Input Device deletion preserves document content",
      arguments: [
        DeletionState(outputActive: true, closed: false, targetID: 10),
        DeletionState(outputActive: false, closed: true, targetID: 10),
        DeletionState(outputActive: false, closed: false, targetID: 999),
      ])
    func unavailableDeletionPreservesContent(_ data: DeletionState) {
      let state = Self.makeState()
      let original = state.editingWorkspace
      state.isOutputActive = data.outputActive
      state.isClosed = data.closed
      expectTrue(!WorkspaceResourceDeletion.canDelete(data.targetID, kind: .audioDevice, in: state))
      WorkspaceResourceDeletion.delete(data.targetID, kind: .audioDevice, from: state)
      expectEqual(state.editingWorkspace, original)
    }
  }
}
