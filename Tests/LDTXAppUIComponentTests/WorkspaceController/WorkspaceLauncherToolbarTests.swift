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
    @Test("The wide window toolbar shows individual launcher buttons and the edit button")
    func wideToolbarShowsLauncherButtons() async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let dispatcher = ToolbarDispatcher()
      let window = makeWorkspaceTestWindow(document: state, dispatcher: dispatcher)
      defer { window.close() }
      window.toolbarStyle = .unified
      window.orderFront(nil)
      window.setContentSize(NSSize(width: 1600, height: 700))
      await settleWorkspaceToolbar(window)
      let toolbarIDsBefore = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
      expectTrue(
        toolbarIDsBefore.contains { $0.contains("workspace.launcher.add") }, "\(toolbarIDsBefore)")
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.launcher.entries = [
          .init(name: "Studio", url: "https://studio.youtube.com/", color: .red),
          .init(name: "Chat", url: "https://example.com/chat"),
        ]
      }
      await settleWorkspaceToolbar(window)
      let visible = try require(window.toolbar?.visibleItems)
      let launcherIDs = visible.map(\.itemIdentifier.rawValue)
        .filter { $0.hasPrefix("workspace.launcher") }
      expectEqual(launcherIDs.filter { $0.hasPrefix("workspace.launcher.entry.") }.count, 2)
      expectTrue(launcherIDs.contains("workspace.launcher.edit"), "\(launcherIDs)")
      expectTrue(!launcherIDs.contains("workspace.launcher"), "\(launcherIDs)")
      expectTrue(dispatcher.actions.isEmpty)
    }

    @Test("Only output start, pause and stop are output controls")
    func outputControlsKeepToolbarPriority() {
      expectEqual(
        WorkspaceAction.allCases.filter(\.isOutputControl), [.stopOutput, .startPauseOutput])
    }

    @Test("Overflow keeps every launcher action and gives output controls priority")
    func launcherOverflow() async throws {
      let document = WorkspaceDocument()
      document.isSidebarVisible = false
      document.isInspectorVisible = false
      document.editWorkspace(undoManager: nil) {
        $0.launcher.entries = [
          .init(name: "Calculator", applicationBundleIdentifier: "com.apple.calculator"),
          .init(name: "Browser", url: "https://example.com"),
          .init(
            name: "Safari", url: "https://example.org",
            applicationBundleIdentifier: "com.apple.Safari"),
        ]
      }
      let dispatcher = ToolbarDispatcher()
      let window = makeWorkspaceTestWindow(document: document, dispatcher: dispatcher)
      defer { window.close() }
      window.orderFront(nil)
      window.toolbarStyle = .unified
      window.setContentSize(NSSize(width: 400, height: 700))
      await settleWorkspaceToolbar(window)
      let toolbar = try require(window.toolbar)
      toolbar.displayMode = .iconOnly
      await settleWorkspaceToolbar(window)
      let visible = toolbar.visibleItems?.map(\.itemIdentifier.rawValue) ?? []
      for id in ["workspace.stopOutput", "workspace.startPauseOutput", "workspace.cutRecording"] {
        expectTrue(visible.contains(id), "\(visible)")
      }
      expectTrue(!visible.contains("workspace.launcher"), "\(visible)")
      let launcher = try require(
        toolbar.items.first { $0.itemIdentifier.rawValue == "workspace.launcher" })
      let overflow = try require(launcher.menuFormRepresentation?.submenu)
      let actions = overflow.items.filter { !$0.isSeparatorItem }
      try #require(actions.map(\.title) == ["Calculator", "Browser", "Safari", "Edit Launcher…"])
      for item in actions {
        let action = try require(item.action)
        expectTrue(NSApp.sendAction(action, to: item.target, from: item))
      }
      expectEqual(dispatcher.actions, ["open:Calculator", "open:Browser", "open:Safari"])
      expectTrue(document.isEditingLauncher)
      document.isEditingLauncher = false
      window.setContentSize(NSSize(width: 1600, height: 700))
      await settleWorkspaceToolbar(window)
      let restored = toolbar.visibleItems?.map(\.itemIdentifier.rawValue) ?? []
      expectEqual(restored.filter { $0.hasPrefix("workspace.launcher.entry.") }.count, 3)
      expectTrue(restored.contains("workspace.launcher.edit"))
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
