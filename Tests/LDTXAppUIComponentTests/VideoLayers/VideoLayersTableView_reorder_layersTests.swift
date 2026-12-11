// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("SwiftUI layer reordering", .serialized) @MainActor
  struct VideoLayersTableViewIntegrationTestSuite {
    struct LayerMove: Sendable, Codable {
      let source: [Int]
      let destination: Int
      let programPresent: Bool
      let expected: [Int64]
    }

    @Test(
      "LUB-1048: Layer move changes only valid ordering",
      arguments: [
        LayerMove(source: [2], destination: 0, programPresent: true, expected: [3, 1, 2]),
        LayerMove(source: [0], destination: 3, programPresent: true, expected: [2, 3, 1]),
        LayerMove(source: [0, 1], destination: 3, programPresent: true, expected: [3, 1, 2]),
        LayerMove(source: [99], destination: 0, programPresent: true, expected: [1, 2, 3]),
        LayerMove(source: [0], destination: 99, programPresent: true, expected: [1, 2, 3]),
        LayerMove(source: [0], destination: 3, programPresent: false, expected: [1, 2, 3]),
      ])
    func layerMove(_ data: LayerMove) {
      let fixture = VideoLayersTestFixture()
      if !data.programPresent {
        fixture.state.editWorkspace(undoManager: nil) { $0.definition.programs = [] }
      }
      fixture.editor.move(fromOffsets: IndexSet(data.source), toOffset: data.destination)
      expectEqual(
        fixture.state.workspacePreferences.landscapeProgramPreferences[100]?.videoLayerInternalIds,
        data.expected)
    }

    struct SelectedLayerMove: Sendable, Codable {
      let selected: Int64?
      let move: String
      let expected: [Int64]
    }

    @Test(
      "LUB-1048: Move buttons reorder only the selected layer within bounds",
      arguments: [
        SelectedLayerMove(selected: 1, move: "toFront", expected: [2, 3, 1]),
        SelectedLayerMove(selected: 1, move: "forward", expected: [2, 1, 3]),
        SelectedLayerMove(selected: 3, move: "backward", expected: [1, 3, 2]),
        SelectedLayerMove(selected: 3, move: "toBack", expected: [3, 1, 2]),
        SelectedLayerMove(selected: 2, move: "forward", expected: [1, 3, 2]),
        SelectedLayerMove(selected: 2, move: "backward", expected: [2, 1, 3]),
        SelectedLayerMove(selected: 3, move: "toFront", expected: [1, 2, 3]),
        SelectedLayerMove(selected: 3, move: "forward", expected: [1, 2, 3]),
        SelectedLayerMove(selected: 1, move: "backward", expected: [1, 2, 3]),
        SelectedLayerMove(selected: 1, move: "toBack", expected: [1, 2, 3]),
        SelectedLayerMove(selected: nil, move: "toFront", expected: [1, 2, 3]),
        SelectedLayerMove(selected: 99, move: "toBack", expected: [1, 2, 3]),
      ])
    func selectedLayerMove(_ data: SelectedLayerMove) throws {
      let fixture = VideoLayersTestFixture()
      let move = try require(
        VideoLayersEditorState.LayerMove.allCases.first { "\($0)" == data.move })
      fixture.editor.selectedLayerID = data.selected
      let changes = data.expected != [1, 2, 3]
      expectEqual(fixture.editor.canMoveSelectedLayer(move), changes)
      fixture.editor.moveSelectedLayer(move)
      expectEqual(fixture.editor.layerIDs, data.expected)
      expectEqual(fixture.editor.selectedLayerID, data.selected)
    }

    @Test("LUB-1048: Layers are listed front to back and selection follows membership")
    func layersListedFrontToBack() {
      let fixture = VideoLayersTestFixture()
      expectEqual(fixture.editor.displayedLayerIDs, [3, 2, 1])
      fixture.editor.selectedLayerID = 2
      fixture.update(ids: [1, 3])
      fixture.editor.synchronizeRows()
      expectTrue(fixture.editor.selectedLayerID == nil)
    }

    @Test("LUB-1048: Reordering retains drafts and cannot change membership")
    func reorderingRetainsDraftsAndCannotChangeMembership() throws {
      let fixture = VideoLayersTestFixture()
      let row = try require(fixture.editor.rows[1])
      row.edit("-", at: 0)
      fixture.state.isOutputActive = true
      fixture.editor.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
      expectEqual(fixture.editor.layerIDs, [2, 3, 1])
      fixture.editor.synchronizeRows()
      expectTrue(fixture.editor.rows[1] === row)
      expectEqual(row.strings[0], "-")
      #expect(throws: WorkspaceSelectionError.self) {
        try fixture.editor.commitLayerOrder([1, 2, 4], programID: 100)
      }
      for ids: [Int64] in [[4, 1, 2], [2, 1, 5], []] {
        fixture.update(ids: ids)
        expectEqual(fixture.editor.rows.keys.sorted(), ids.sorted())
        if ids.contains(1) { expectTrue(fixture.editor.rows[1] === row) }
      }
      fixture.update(ids: [1])
      expectTrue(fixture.editor.rows[1] !== row)
    }
  }
}
