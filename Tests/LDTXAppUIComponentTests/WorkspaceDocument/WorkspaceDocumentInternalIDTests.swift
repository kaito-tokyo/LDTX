// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Synchronization
import Testing

private final class RejectedEdits: Sendable {
  let paths = Mutex<[[String]]>([])
}

extension AppUIComponentTestSuite.Shard2 {
  @Suite("Workspace edit internal IDs", .serialized)
  @MainActor
  struct WorkspaceDocumentInternalIDUnitTestSuite {
    @Test(
      "LUB-1064: An edit that breaks a resource's internal ID is reported and not applied",
      arguments: [
        ("duplicate", Int64?(7)),
        ("missing", Optional<Int64>.none),
      ])
    func rejectsEditBreakingInternalID(_ label: String, newID: Int64?) {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [.with { $0.internalID = 7 }]
      }
      let before = document.workspace
      let rejected = RejectedEdits()
      let report: WorkspaceInternalID.ChangeReport = { issues in
        rejected.paths.withLock { $0.append(issues.map(\.path)) }
      }
      WorkspaceInternalID.$reportRejectedChange.withValue(report) {
        document.editWorkspace(undoManager: undo) { workspace in
          var program = Ldtx_Workspace_V4_ProgramDefinition()
          program.internalID = newID
          program.displayName = label
          workspace.definition.programs.append(program)
        }
      }
      expectEqual(document.workspace, before)
      expectTrue(!undo.canUndo)
      expectEqual(
        rejected.paths.withLock { $0 },
        [
          newID == nil
            ? ["definition.programs[0].internal_id"]
            : ["definition.audio_devices[0].internal_id", "definition.programs[0].internal_id"]
        ])
    }

    @Test("LUB-1064: An edit that keeps internal IDs valid is applied with an empty draft name")
    func appliesEditWithDraftName() {
      let document = WorkspaceDocument()
      let rejected = RejectedEdits()
      let report: WorkspaceInternalID.ChangeReport = { issues in
        rejected.paths.withLock { $0.append(issues.map(\.path)) }
      }
      WorkspaceInternalID.$reportRejectedChange.withValue(report) {
        document.editWorkspace(undoManager: nil) { workspace in
          workspace.definition.programs = [.with { $0.internalID = 9 }]
        }
      }
      expectEqual(document.workspace.definition.programs.map(\.internalID), [9])
      expectEqual(rejected.paths.withLock { $0 }, [])
    }
  }
}
