// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Inspector selector")
  struct WorkspaceInspectorSelectorUnitTestSuite {
    @Test("LUB-1048: A restored Inspector selection needs an internal ID exactly for a resource")
    func restoredSelectionsMatchTheirKind() {
      expectEqual(
        WorkspaceInspectorSelector(kind: .clockVideoComponent, internalID: 7),
        .clockVideoComponent(7))
      expectEqual(
        WorkspaceInspectorSelector(kind: .workspaceCanvas, internalID: nil), .workspaceCanvas)
      expectTrue(WorkspaceInspectorSelector(kind: .clockVideoComponent, internalID: nil) == nil)
      expectTrue(WorkspaceInspectorSelector(kind: .workspaceOutput, internalID: 7) == nil)
      expectTrue(WorkspaceInspectorKind(rawValue: 0) == nil)

      for selector: WorkspaceInspectorSelector in [
        .variableStore, .ocrVision(13), .screenCaptureVideoComponent(7),
      ] {
        expectEqual(selector.asRepresentation().selector, selector)
      }
      expectTrue(
        WorkspaceInspectorSelectorRepresentation(kindID: 13, internalID: nil).selector == nil)
    }
  }
}
