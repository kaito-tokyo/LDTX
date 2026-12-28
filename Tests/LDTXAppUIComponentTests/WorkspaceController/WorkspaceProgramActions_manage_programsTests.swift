// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXBackgroundSegmentation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("Manage Programs", .serialized)
  @MainActor
  struct WorkspaceProgramActionsIntegrationTestSuite {
    init() { _ = UIComponentTestEnvironment.documentController }

    @Test("LUB-1050: A new Workspace starts with one Default Program")
    func newWorkspaceStartsWithDefaultProgram() throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let program = try #require(document.workspaceDefinition.programs.first)
      let internalID = try #require(program.internalID)
      let actions = WorkspaceProgramActions(document: document, appletData: .shared)

      expectEqual(document.workspaceDefinition.programs.count, 1)
      expectEqual(program.displayName, "Default")
      expectEqual(actions.selectedProgramID, internalID)
      expectTrue(!actions.canDeleteProgram)
    }

    @Test("LUB-1050: Rename validates all resource names and preserves rejected edits")
    func renameValidatesResourceNames() throws {
      let service = WorkspaceDocument(definition: .init(), preferences: .init())
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [
          .with {
            $0.internalID = 32771
            $0.displayName = "Program"
          }
        ]
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 65539, name: "Audio")
        ]
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents = [
          WorkspaceResourceFactory.makeVFXSource(id: 98307, name: "Video")
        ]
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = 131075
                $0.displayName = "Vision"
              })
          }
        ]
      }
      let inspector = WorkspaceProgramActions(
        document: service, appletData: WorkspaceAppletData())
      for name in ["", "Audio", "Video", "Vision"] {
        #expect(throws: (any Error).self) {
          try inspector.renameProgram(internalID: 32771, name: name)
        }
        expectEqual(service.workspaceDefinition.programs[0].displayName, "Program")
      }
      try inspector.renameProgram(internalID: 32771, name: "  Renamed  ")
      expectEqual(service.workspaceDefinition.programs[0].displayName, "Renamed")
      try inspector.renameProgram(internalID: 32771, name: "Renamed")
      #expect(throws: (any Error).self) {
        try inspector.renameProgram(internalID: 32_735_235, name: "Missing")
      }
      service.isOutputActive = true
      #expect(throws: (any Error).self) {
        try inspector.renameProgram(internalID: 32771, name: "Blocked")
      }
      expectEqual(service.workspaceDefinition.programs[0].displayName, "Renamed")
    }

    @Test("LUB-1050: Delete removes only the requested Program and its preferences")
    func deleteUsesExistingRuntimeAndPreservesOtherPrograms() async throws {
      _ = NSApplication.shared
      let document = WorkspaceDocument()
      let service = document
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [
          .with {
            $0.internalID = 3_276_803
            $0.displayName = "First"
          },
          .with {
            $0.internalID = 3_309_571
            $0.displayName = "Second"
          },
        ]
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[3_309_571] = .init()
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.portraitProgramPreferences[3_309_571] = .init()
      }
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("DeletedProgram.ldtxworkspace")
      try await saveWorkspaceDocument(document, to: url)
      document.captureTestBaseline()
      expectTrue(!document.hasTestModelChanges)
      let controller = WorkspaceAppletCoordinator(
        document: service,
        persistenceCoordinator: document.persistenceCoordinator,
        appletData: document.appletData, documentContext: document)
      document.addWindowController(controller)
      service.isOutputActive = true
      #expect(throws: (any Error).self) { try controller.removeProgram(internalID: 3_309_571) }
      expectEqual(service.workspaceDefinition.programs.count, 2)
      expectTrue(!document.hasTestModelChanges)
      service.isOutputActive = false
      _ = await (try controller.selectProgram(internalID: 3_309_571)).value
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[3_309_571, default: .init()]
          .audioMasterVolumeDecibels = .with { $0.set(num: -120, den: 10) }
      }
      let selectionBeforeDelete = controller.programSelectionState.value
      try controller.removeProgram(internalID: 3_309_571)
      expectEqual(controller.programSelectionState.value, 3_276_803)
      expectTrue(
        controller.windowRuntime.definition.programs.contains {
          $0.internalID == selectionBeforeDelete
        })
      expectEqual(service.workspaceDefinition.programs.map(\.internalID), [3_276_803])
      expectTrue(service.workspacePreferences.landscapeProgramPreferences[3_309_571] == nil)
      expectTrue(service.workspacePreferences.portraitProgramPreferences[3_309_571] == nil)
      expectTrue(document.hasTestModelChanges)
      document.captureTestBaseline()
      #expect(throws: (any Error).self) { try controller.removeProgram(internalID: 3_309_571) }
      #expect(throws: (any Error).self) { try controller.removeProgram(internalID: 3_276_803) }
      expectEqual(service.workspaceDefinition.programs.map(\.internalID), [3_276_803])
      expectTrue(!document.hasTestModelChanges)
      try await saveWorkspaceDocument(document, to: url, operation: .saveOperation)
      let reopened = try await loadWorkspaceDocument(at: url)
      defer { reopened.close() }
      expectEqual(reopened.workspaceDefinition.programs.map(\.internalID), [3_276_803])
      expectTrue(
        reopened.workspacePreferences.landscapeProgramPreferences[3_309_571] == nil)
      expectTrue(
        reopened.workspacePreferences.portraitProgramPreferences[3_309_571] == nil)
      await controller.shutdown()
      controller.window?.close()
      document.close()
    }
  }
}
