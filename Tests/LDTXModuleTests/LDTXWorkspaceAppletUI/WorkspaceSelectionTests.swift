// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import LDTXYouTubeRTMPS
import Testing

@Suite(.tags(.easy)) struct WorkspaceSelectionUnitTestSuite {
  @Test("LUB-1068: Discovery failure blocks selection but allows clearing")
  func discoveryFailureBlocksSelectionButAllowsClearing() {
    expectTrue(
      WorkspaceSelectionRules.canSubmit(
        nil as Int?, availableIDs: [], isEditable: true, loadError: "Discovery failed"))
    expectTrue(
      !WorkspaceSelectionRules.canSubmit(
        1, availableIDs: [1], isEditable: true, loadError: "Discovery failed"))
    expectTrue(
      !WorkspaceSelectionRules.canSubmit(
        nil as Int?, availableIDs: [], isEditable: false, loadError: "Discovery failed"))
    expectTrue(
      !WorkspaceSelectionRules.canSubmit(
        2, availableIDs: [1], isEditable: true, loadError: nil))
    expectTrue(
      WorkspaceSelectionRules.canSubmit(
        1, availableIDs: [1], isEditable: true, loadError: nil))
  }

  @Test("LUB-1068: Program switching permits running but rejects transitions")
  func programSwitchingPermitsRunningButRejectsTransitions() {
    for state: WorkspaceRecordingState in [.idle, .paused, .recording, .failed("error")] {
      expectTrue(state.canSelectProgram)
    }
    for state: WorkspaceRecordingState in [.starting, .pausing, .stopping] {
      expectTrue(!state.canSelectProgram)
    }
    let options = [
      WorkspaceSelectionOption(id: Int64(1), name: "Same"),
      WorkspaceSelectionOption(id: Int64(2), name: "Same"),
    ]
    expectEqual(options.map(\.id), [1, 2])
    expectTrue(
      WorkspaceSelectionRules.reconciled(nil as Int64?, availableIDs: options.map(\.id)) == nil)
  }

  @Test("LUB-1068: Dynamic candidates never select themselves")
  func dynamicCandidatesNeverSelectThemselves() {
    expectTrue(WorkspaceSelectionRules.reconciled(nil as Int?, availableIDs: []) == nil)
    expectTrue(WorkspaceSelectionRules.reconciled(nil as Int?, availableIDs: [1, 2]) == nil)
    expectEqual(WorkspaceSelectionRules.reconciled(1, availableIDs: [1, 2]), 1)
    expectTrue(WorkspaceSelectionRules.reconciled(1, availableIDs: [2]) == nil)
  }

  @Test("LUB-1068: Restored value can be displayed before and after discovery")
  func restoredValueCanBeDisplayedBeforeAndAfterDiscovery() {
    let options = [WorkspaceSelectionOption(id: 1, name: "Camera")]
    expectEqual(
      WorkspaceSelectionRules.displayName(selection: 1, options: [], loaded: false), "Checking…")
    expectEqual(
      WorkspaceSelectionRules.displayName(selection: 1, options: options, loaded: true), "Camera")
    expectEqual(
      WorkspaceSelectionRules.displayName(selection: 2, options: options, loaded: true),
      "Unavailable")
    expectEqual(
      WorkspaceSelectionRules.displayName(selection: nil, options: options, loaded: true),
      "Unassigned")
  }

}
