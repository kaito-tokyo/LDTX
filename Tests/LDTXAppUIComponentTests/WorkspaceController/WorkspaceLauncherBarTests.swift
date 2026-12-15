// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("workspace-launcher-bar", .serialized)
  @MainActor
  struct WorkspaceLauncherBarIntegrationTestSuite {
    @Test("The window toolbar has no launcher item")
    func toolbarHasNoLauncherItem() async {
      let window = makeWorkspaceTestWindow()
      defer { window.close() }
      window.orderFront(nil)
      await settleWorkspaceToolbar(window)
      let toolbarIDs = window.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []
      expectTrue(!toolbarIDs.isEmpty)
      expectTrue(!toolbarIDs.contains { $0.hasPrefix("workspace.launcher") })
    }

    @Test("Only output start, pause and stop are output controls")
    func outputControlsKeepToolbarPriority() {
      expectEqual(
        WorkspaceAction.allCases.filter(\.isOutputControl), [.stopOutput, .startPauseOutput])
    }

    @Test("Open All opens every valid link and application-only entry in order")
    func openAllOpensValidLinksInOrder() {
      let dispatcher = ToolbarDispatcher()
      WorkspaceLauncherBar.openAll(
        [
          .init(name: "Studio", url: "https://studio.youtube.com/"),
          .init(name: "Broken", url: "not a url"),
          .init(name: "Chat", url: " https://example.com/chat "),
          .init(name: "Empty"),
          .init(name: "App", applicationBundleIdentifier: "com.example.app"),
        ], with: dispatcher)
      expectEqual(dispatcher.actions, ["open:Studio", "open:Chat", "open:App"])
      WorkspaceLauncherBar.openAll([.init(name: "Studio", url: "https://a.example/")], with: nil)
    }

    @Test("An entry's title is only the name the user entered, never the application's")
    func applicationOnlyEntryTitleIsNotDerived() {
      let unnamed = WorkspaceLauncherEntry(applicationBundleIdentifier: "com.apple.calculator")
      expectEqual(unnamed.menuTitle, "Untitled Link")
      let named = WorkspaceLauncherEntry(
        name: "Calc", applicationBundleIdentifier: "com.apple.calculator")
      expectEqual(named.menuTitle, "Calc")
    }

    @Test("The Launcher Bar sits above the Content in a fixed-height row")
    func launcherBarHasFixedHeight() {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let empty = NSHostingView(
        rootView: WorkspaceLauncherBar(stateService: state, runtimeActions: { nil }))
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.launcher.entries = (0..<20).map {
          .init(name: "Link \($0)", url: "https://example.com/\($0)")
        }
      }
      let crowded = NSHostingController(
        rootView: WorkspaceLauncherBar(stateService: state, runtimeActions: { nil }))
      expectEqual(empty.fittingSize.height, 28)
      // Many links scroll instead of raising the Content pane's minimum width.
      let narrow = crowded.sizeThatFits(in: CGSize(width: 1, height: 100))
      expectEqual(narrow.height, 28)
      expectTrue(narrow.width < WorkspaceDocument.minimumContentWidth, "\(narrow)")
    }
  }
}
