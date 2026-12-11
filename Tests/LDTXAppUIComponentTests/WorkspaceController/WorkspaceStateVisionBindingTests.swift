// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Workspace Vision Binding")
  @MainActor
  struct WorkspaceStateVisionBindingUnitTestSuite {
    @Test("LUB-1048: Binding follows ID and does not restore removed vision")
    func bindingFollowsIDAndDoesNotRestoreRemovedVision() throws {
      let store = WorkspaceDocument(definition: .init(), preferences: .init())
      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          WorkspaceResourceFactory.makeOcrVision(id: 2, name: "OCR", componentID: 1),
          WorkspaceResourceFactory.makeOcrVision(id: 3, name: "Other", componentID: 1),
        ]
      }
      @Bindable var boundStore = store
      let binding = try require($boundStore.ocrVision(internalID: 2))
      expectTrue($boundStore.ocrVision(internalID: 999) == nil)

      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions.reverse()
      }
      binding.wrappedValue.displayName = "Renamed"
      expectEqual(store.workspaceDefinition.visions[0].displayName, "Other")
      expectEqual(store.workspaceDefinition.visions[1].displayName, "Renamed")

      store.isOutputActive = true
      binding.wrappedValue.displayName = "Assigned during output"
      expectEqual(binding.wrappedValue.displayName, "Assigned during output")
      store.isOutputActive = false

      store.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions.removeLast()
      }
      binding.wrappedValue.displayName = "Removed"
      expectEqual(store.workspaceDefinition.visions.count, 1)
      expectTrue($boundStore.ocrVision(internalID: 2) == nil)
      expectEqual(binding.wrappedValue.internalID, 2)
    }
  }
}
