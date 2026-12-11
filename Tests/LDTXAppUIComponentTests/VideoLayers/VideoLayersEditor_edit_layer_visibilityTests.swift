// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("SwiftUI visibility", .serialized) @MainActor
  struct VisibilityVideoLayersEditorIntegrationTestSuite {
    @Test("LUB-1048: Hide edits remain live during output") func hideEditsRemainLiveDuringOutput()
      throws
    {
      let fixture = VideoLayersTestFixture()
      let row = try require(fixture.editor.rows[1])
      fixture.state.isOutputActive = true
      row.onSetHidden(true, nil)
      expectEqual(fixture.editor.preferences.videoLayerHidden[1], true)
      expectTrue(row.isHidden)
      row.onSetHidden(false, nil)
      expectEqual(fixture.editor.preferences.videoLayerHidden[1], false)
      fixture.state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = []
      }
      row.onSetHidden(true, nil)
      expectEqual(
        fixture.state.workspacePreferences.landscapeProgramPreferences[100]?.videoLayerHidden[1],
        false)
    }
  }
}
