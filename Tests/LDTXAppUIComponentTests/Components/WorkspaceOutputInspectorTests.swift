// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Output Inspector")
  @MainActor
  struct WorkspaceOutputInspectorUnitTestSuite {
    @Test(
      "LUB-1048: Choosing a bit rate preset or Default edits one canvas as one Undo step",
      arguments: [
        (\.landscapeVideoBitRate, 6_800_000), (\.landscapeVideoBitRate, nil),
        (\.portraitVideoBitRate, 6_800_000), (\.portraitVideoBitRate, nil),
      ] as [(WritableKeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?> & Sendable, UInt32?)])
    func bitRateChoiceEditsOneCanvas(
      keyPath: WritableKeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?> & Sendable,
      choice: UInt32?
    ) {
      let saved = Ldtx_Workspace_V4_CanvasConfiguration.with {
        $0.frameRate = 30
        // 9 Mbps is not a preset.
        $0.landscapeVideoBitRate = 9_000_000
        $0.portraitVideoBitRate = 8_000_000
      }
      let document = WorkspaceDocument(definition: .init(), preferences: .init())
      document.editWorkspace(undoManager: nil) { $0.definition.canvasConfiguration = saved }
      let undo = UndoManager()
      undo.groupsByEvent = false
      let inspector = makeInspector(document: document, undoManager: undo)
      let original = document.workspace
      let selection = inspector.videoBitRateSelection(keyPath)

      if let choice {
        expectTrue(WorkspaceOutputInspector.videoBitRateChoices.contains(choice))
      }
      _ = inspector.body
      expectEqual(selection.wrappedValue, saved[keyPath: keyPath])
      expectEqual(document.workspace, original)

      undo.beginUndoGrouping()
      selection.wrappedValue = choice
      undo.endUndoGrouping()

      var expected = saved
      expected[keyPath: keyPath] = choice
      expectEqual(document.workspaceDefinition.canvasConfiguration, expected)
      expectEqual(selection.wrappedValue, choice)
      undo.undo()
      expectEqual(document.workspace, original)
    }

    @Test("LUB-1048: An unset or zero bit rate shows Default", arguments: [nil, 0] as [UInt32?])
    func unsetBitRateShowsDefault(saved: UInt32?) {
      let document = WorkspaceDocument(definition: .init(), preferences: .init())
      document.editWorkspace(undoManager: nil) {
        $0.definition.canvasConfiguration = .with { $0.landscapeVideoBitRate = saved }
      }
      let inspector = makeInspector(document: document, undoManager: nil)
      expectTrue(inspector.videoBitRateSelection(\.landscapeVideoBitRate).wrappedValue == nil)
    }

    @Test("LUB-1079: Output picker bindings preserve ingest across service changes and Undo")
    func pickerBindings() {
      let document = WorkspaceDocument(definition: .init(), preferences: .init())
      let undo = UndoManager()
      undo.groupsByEvent = false
      let inspector = makeInspector(document: document, undoManager: undo)
      let initial = document.workspace
      let streaming = inspector.streamingChoice
      let ingest = inspector.youtubeIngestSelection
      expectEqual(ingest.wrappedValue, .landscapeRtmps)
      expectEqual(document.workspace, initial)
      undo.beginUndoGrouping()
      streaming.wrappedValue = .youtube
      ingest.wrappedValue = .dualRtmps
      undo.endUndoGrouping()
      let youtube = document.workspace
      for choice in [WorkspaceStreamingChoice.twitch, .off, .youtubeAndTwitch] {
        undo.beginUndoGrouping()
        streaming.wrappedValue = choice
        undo.endUndoGrouping()
        expectEqual(document.workspace.outputSettings.streamingChoice, choice)
        expectEqual(document.workspace.outputSettings.youtubeSettings?.ingestMode, .dualRtmps)
        undo.undo()
        expectEqual(document.workspace, youtube)
      }
      undo.undo()
      expectEqual(document.workspace, initial)
    }

    private func makeInspector(
      document: WorkspaceDocument, undoManager: UndoManager?
    ) -> WorkspaceOutputInspector {
      WorkspaceOutputInspector(
        outputSettings: document.editingBinding(\.outputSettings, undoManager: undoManager),
        canvasConfiguration: document.editingBinding(
          \.definition.canvasConfiguration, undoManager: undoManager
        ).defaulting(to: .init()),
        externalID: UUID(), isOutputActive: false, appletData: WorkspaceAppletData(),
        reportError: { _ in })
    }
  }
}
