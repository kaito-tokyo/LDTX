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

    @Test("LUB-1085: Only moves available for the selected layer are exposed")
    func availableLayerActions() {
      let fixture = VideoLayersTestFixture()
      let editor = fixture.editor
      expectTrue(editor.availableMoves(for: 3).isEmpty)
      editor.selectedLayerID = 3
      expectEqual(
        editor.availableMoves(for: 3).map { $0.title(for: "Clock") },
        ["Send Clock Backward", "Send Clock to Back"])
      expectTrue(editor.availableMoves(for: 1).isEmpty)
      editor.moveSelectedLayer(.toBack)
      expectEqual(editor.availableMoves(for: 3), [.toFront, .forward])
      fixture.update(ids: [1, 2])
      expectTrue(editor.availableMoves(for: 3).isEmpty)
    }

    @Test("LUB-1085: Layer moves are four distinct buttons at the minimum pane width")
    func accessibleLayerButtons() async throws {
      let fixture = VideoLayersTestFixture()
      let editor = fixture.editor
      editor.selectedLayerID = 2
      let header = VideoLayersHeader(editor: editor)
      let window = hostWorkspaceView(
        header, width: WorkspaceDocument.minimumContentWidth, height: 50)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let root = try require(window.contentView)
      let buttons = workspaceAXElements(in: root, role: .button)
      expectEqual(buttons.count, 4)
      expectEqual(
        buttons.compactMap { workspaceAXObject($0, "accessibilityLabel") as? String },
        [
          "Bring Layer 2 to Front", "Bring Layer 2 Forward", "Send Layer 2 Backward",
          "Send Layer 2 to Back",
        ])
    }

    @Test("LUB-1085: Layers loaded before opening the editor are available in list order")
    func accessibleLayerRows() async throws {
      let fixture = VideoLayersTestFixture(ids: [1, 2])
      fixture.update(ids: [])
      // The Workspace may finish loading while the Audio pane is displayed.
      fixture.state.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[100, default: .init()]
          .videoLayerInternalIds = [1, 2]
      }
      let editor = fixture.editor
      expectTrue(editor.rows.isEmpty)
      let window = hostWorkspaceView(VideoLayersEditor(editor: editor))
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let root = try require(window.contentView)
      // AppKit exposes outline rows as proxies in-process. Inspect each actual
      // row view in display order to reach the SwiftUI checkbox inside it.
      let table = try require(workspaceDescendants(root).compactMap { $0 as? NSTableView }.first)
      func labels() -> [String] {
        (0..<table.numberOfRows)
          .compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }
          .flatMap { workspaceAXElements(in: $0, role: .checkBox) }
          .compactMap { workspaceAXObject($0, "accessibilityLabel") as? String }
      }
      expectEqual(labels(), ["Hide Layer 2", "Hide Layer 1"])
      editor.selectedLayerID = 2
      editor.moveSelectedLayer(.toBack)
      await settleWorkspaceToolbar(window)
      expectEqual(labels(), ["Hide Layer 1", "Hide Layer 2"])
      expectEqual(editor.selectedLayerID, 2)
      expectTrue(editor.rows[2]?.isHidden == false)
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
