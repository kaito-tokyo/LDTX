// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Canvas Inspector")
  @MainActor
  struct WorkspaceCanvasInspectorUnitTestSuite {
    @Test(
      "LUB-1048: Reset returns both canvas bit rates to the default as one Undo step",
      arguments: [(9_000_000, 8_000_000), (9_000_000, nil), (nil, 8_000_000)]
        as [(UInt32?, UInt32?)])
    func resetClearsBothBitRates(landscape: UInt32?, portrait: UInt32?) {
      let document = WorkspaceDocument(definition: .init(), preferences: .init())
      document.editWorkspace(undoManager: nil) {
        $0.definition.canvasConfiguration = .with {
          $0.frameRate = 30
          $0.landscapeVideoBitRate = landscape
          $0.portraitVideoBitRate = portrait
        }
      }
      let inspector = WorkspaceCanvasInspector(document: document)
      let undo = UndoManager()
      undo.groupsByEvent = false
      let original = document.workspace
      expectTrue(inspector.hasConfiguredBitRate)

      undo.beginUndoGrouping()
      inspector.resetBitRates(undoManager: undo)
      undo.endUndoGrouping()

      expectEqual(document.workspaceDefinition.canvasConfiguration, .with { $0.frameRate = 30 })
      expectTrue(!inspector.hasConfiguredBitRate)
      undo.undo()
      expectEqual(document.workspace, original)
    }
  }
}
