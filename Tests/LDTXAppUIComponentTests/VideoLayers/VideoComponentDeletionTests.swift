// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite @MainActor
  struct VideoComponentDeletionIntegrationTestSuite {
    @Test("LUB-1048: Deletion clears references across programs and preserves other content")
    func deletionClearsReferencesAcrossProgramsAndPreservesOtherContent() throws {
      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [100, 200].map { id in
          .with {
            $0.internalID = Int64(id)
            $0.displayName = "Program \(id)"
          }
        }
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [10, 20].map { id in
          .with {
            $0.videoComponent = .vfxSource(
              .with {
                $0.internalID = Int64(id)
                $0.displayName = "Source \(id)"
                $0.deviceWidth = 1920
                $0.deviceHeight = 1080
              })
          }
        }
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.canvasConfiguration = .with {
          $0.ptsMasterVfxSourceInternalID = 10
        }
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = 30
                $0.displayName = "OCR"
                $0.videoComponentInternalID = 20
              })
          },
          .with {
            $0.vision = .ldtxSceneDetectorVision(
              .with {
                $0.internalID = 40
                $0.displayName = "Scene"
                $0.videoComponentInternalID = 20
              })
          },
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = 50
                $0.displayName = "Other OCR"
                $0.videoComponentInternalID = 20
              })
          },
        ]
      }
      let program = Ldtx_Workspace_V4_ProgramPreferences.with {
        $0.videoLayerInternalIds = [10, 20, 10]
        $0.videoLayerTransforms = [10: .init(), 20: .init()]
        $0.videoLayerHidden = [10: true, 20: false]
        $0.audioMasterVolumeDecibels = .with { $0.set(num: -30, den: 10) }
      }
      for id: Int64 in [100, 200] {
        state.editWorkspace(undoManager: nil) { workspace in
          workspace.preferences.landscapeProgramPreferences[id] = program
        }
        state.editWorkspace(undoManager: nil) { workspace in
          workspace.preferences.portraitProgramPreferences[id] = program
        }
      }
      state.inspectorSelector = .vfxVideoComponent(10)
      let original = state.editingWorkspace
      WorkspaceResourceDeletion.delete(10, kind: .videoComponent, from: state)
      expectEqual(state.workspaceDefinition.videoComponents.compactMap(\.internalID), [20])
      expectTrue(state.workspaceDefinition.canvasConfiguration?.ptsMasterVfxSourceInternalID == nil)
      expectEqual(state.workspaceDefinition.visions, original.definition.visions)
      expectTrue(state.inspectorSelector == nil)
      for preferences in [
        state.workspacePreferences.landscapeProgramPreferences,
        state.workspacePreferences.portraitProgramPreferences,
      ] {
        for id: Int64 in [100, 200] {
          let value = try require(preferences[id])
          expectEqual(value.videoLayerInternalIds, [20])
          expectEqual(value.videoLayerTransforms, [20: .init()])
          expectEqual(value.videoLayerHidden, [20: false])
          expectEqual(value.audioMasterVolumeDecibels, program.audioMasterVolumeDecibels)
        }
      }
      expectTrue(
        WorkspaceBundleValidatorV4.validationIssues(
          in: state.workspaceDefinition,
          preferences: state.workspacePreferences
        ).isEmpty)
    }

    struct DeletionState: Sendable, Codable {
      let outputActive: Bool
      let closed: Bool
      let targetID: Int64
    }

    @Test(
      "LUB-1048: Unavailable deletion preserves document content",
      arguments: [
        DeletionState(outputActive: true, closed: false, targetID: 10),
        DeletionState(outputActive: false, closed: true, targetID: 10),
        DeletionState(outputActive: false, closed: false, targetID: 999),
      ])
    func unavailableDeletionPreservesContent(_ data: DeletionState) {
      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeSolidColor(id: 10, name: "Color")
        ]
      }
      let original = state.editingWorkspace
      state.isOutputActive = data.outputActive
      state.isClosed = data.closed
      WorkspaceResourceDeletion.delete(data.targetID, kind: .videoComponent, from: state)
      expectEqual(state.editingWorkspace, original)
    }

    @Test("Deleting a Web Widget removes its audio gain and mute")
    func deletingWebWidgetRemovesItsAudioPreferences() {
      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [.with { $0.internalID = 100 }]
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeWebWidget(id: 21, name: "Alerts", url: "https://a.test")
        ]
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
        workspace.preferences.audioChannelGainsDecibels[21] = .with { $0.set(num: -6, den: 1) }
        workspace.preferences.audioChannelGainsDecibels[10] = .with { $0.set(num: -3, den: 1) }
        workspace.preferences.audioChannelMuted = [21: true, 10: true]
        workspace.preferences.setAudioChannel(21, joins: false, mix: .vod)
        workspace.preferences.landscapeProgramPreferences[100] = .with {
          $0.audioChannelMuted[21] = true
          $0.audioChannelMuted[10] = true
        }
      }
      WorkspaceResourceDeletion.delete(21, kind: .videoComponent, from: state)
      expectEqual(Array(state.workspacePreferences.audioChannelGainsDecibels.keys), [10])
      expectEqual(state.workspacePreferences.audioChannelMuted, [10: true])
      expectEqual(state.workspacePreferences.audioMixMembership, [:])
      expectEqual(
        state.workspacePreferences.landscapeProgramPreferences[100]?.audioChannelMuted, [10: true])
    }

    @Test("LUB-1048: Vision inputs must be reassigned before deletion", arguments: [false, true])
    func visionInputsMustBeReassignedBeforeDeletion(sceneDetector: Bool) {
      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          .with { $0.videoComponent = .vfxSource(.with { $0.internalID = 10 }) }
        ]
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          .with {
            if sceneDetector {
              $0.vision = .ldtxSceneDetectorVision(
                .with {
                  $0.internalID = 30
                  $0.videoComponentInternalID = 10
                })
            } else {
              $0.vision = .ocrVision(
                .with {
                  $0.internalID = 30
                  $0.videoComponentInternalID = 10
                })
            }
          }
        ]
      }
      let original = state.editingWorkspace
      expectTrue(WorkspaceResourceDeletion.isInUse(10, kind: .videoComponent, in: state))
      WorkspaceResourceDeletion.delete(10, kind: .videoComponent, from: state)
      expectEqual(state.editingWorkspace, original)
    }
  }
}
