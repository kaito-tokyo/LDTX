// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("workspace-launcher-toolbar", .serialized)
  @MainActor
  struct WorkspaceLauncherToolbarIntegrationTestSuite {
    @Test("The window toolbar shows the launcher links in one item")
    func toolbarGroupsLauncherLinks() async {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let window = makeWorkspaceTestWindow(stateService: state)
      defer { window.close() }
      window.orderFront(nil)
      await settleWorkspaceToolbar(window)
      let toolbarIDsBefore = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
      expectTrue(
        toolbarIDsBefore.contains { $0.contains("workspace.launcher.add") }, "\(toolbarIDsBefore)")
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.launcher.entries = [
          .init(name: "Studio", url: "https://studio.youtube.com/"),
          .init(name: "Chat", url: "https://example.com/chat"),
        ]
      }
      await settleWorkspaceToolbar(window)
      let toolbarIDs = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
      expectTrue(!toolbarIDs.contains { $0.contains("workspace.launcher.add") }, "\(toolbarIDs)")
      // Both links and the Launcher menu share one item, so they are drawn in one frame.
      expectEqual(toolbarIDs.filter { $0.hasPrefix("workspace.launcher") }, ["workspace.launcher"])
      expectEqual(
        toolbarIDs.count, toolbarIDsBefore.count, "\(toolbarIDsBefore) -> \(toolbarIDs)")
    }

    @Test("Only output start, pause and stop are output controls")
    func outputControlsKeepToolbarPriority() {
      expectEqual(
        WorkspaceAction.allCases.filter(\.isOutputControl), [.stopOutput, .startPauseOutput])
    }

    @Test("An entry's title is only the name the user entered, never the application's")
    func applicationOnlyEntryTitleIsNotDerived() {
      let unnamed = WorkspaceLauncherEntry(applicationBundleIdentifier: "com.apple.calculator")
      expectEqual(unnamed.menuTitle, "Untitled Link")
      let named = WorkspaceLauncherEntry(
        name: "Calc", applicationBundleIdentifier: "com.apple.calculator")
      expectEqual(named.menuTitle, "Calc")
    }
  }
}
