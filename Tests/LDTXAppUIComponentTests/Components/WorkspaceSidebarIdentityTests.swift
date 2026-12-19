// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Sidebar row identity", .serialized)
  @MainActor
  struct WorkspaceSidebarIdentityUnitTestSuite {
    @Test("LUB-1048: Sidebar rows are keyed by internal IDs and omit a resource without one")
    func rowsOmitMissingIDs() {
      let visions: [Ldtx_Workspace_V4_VisionWrapper] = [
        .with { $0.vision = .ocrVision(.with { $0.internalID = 11 }) },
        .with { $0.vision = .ocrVision(.init()) },
        .init(),
        .with { $0.vision = .ocrVision(.with { $0.internalID = 21 }) },
      ]
      var reported: [Int] = []
      let rows = WorkspaceSidebar.rows(visions, kind: "Vision", internalID: \.internalID) {
        reported.append($0)
      }
      expectEqual(rows.map(\.id), [11, 21])
      expectEqual(rows.map(\.definition), [visions[0], visions[3]])
      expectEqual(reported, [1, 2])
    }

    @Test("LUB-1048: Row IDs survive reordering")
    func reorderedRows() {
      let devices: [Ldtx_Workspace_V4_AudioInputDevice] = [
        .with { $0.internalID = 11 }, .with { $0.internalID = 21 },
      ]
      let before = WorkspaceSidebar.rows(
        devices, kind: "Audio Input Device", internalID: \.internalID)
      let after = WorkspaceSidebar.rows(
        Array(devices.reversed()), kind: "Audio Input Device", internalID: \.internalID)
      expectEqual(before.map(\.id), [11, 21])
      expectEqual(after.map(\.id), [21, 11])
    }
  }
}
