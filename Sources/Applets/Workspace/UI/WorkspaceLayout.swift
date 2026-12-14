// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Places the Sidebar, Content and Inspector in a NavigationSplitView with an inspector column.
///
/// The window's pane visibility is `WorkspaceDocument.isSidebarVisible` and
/// `isInspectorVisible`; collapsing a pane by dragging its divider updates them too. The split
/// view owns pane widths and restores them with the window.
public struct WorkspaceLayout<Sidebar: View, Content: View, Inspector: View>: View {
  let stateService: WorkspaceDocument
  let sidebar: Sidebar
  let content: Content
  let inspector: Inspector

  public init(
    stateService: WorkspaceDocument, sidebar: Sidebar, content: Content, inspector: Inspector
  ) {
    self.stateService = stateService
    self.sidebar = sidebar
    self.content = content
    self.inspector = inspector
  }

  public var body: some View {
    NavigationSplitView(columnVisibility: sidebarVisibility) {
      sidebar
        // The Workspace toolbar has its own Sidebar toggle at a fixed position.
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: 200, ideal: 240)
    } detail: {
      content
        .frame(
          minWidth: WorkspaceDocument.minimumContentWidth, maxWidth: .infinity,
          maxHeight: .infinity
        )
        .inspector(isPresented: inspectorVisibility) {
          inspector
            .inspectorColumnWidth(min: 240, ideal: 320, max: 480)
        }
    }
    .frame(minHeight: 400)
  }

  // The split view keeps these bindings after the window closes, so they must not retain the
  // Document.
  private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
    Binding(
      get: { [weak stateService] in stateService?.isSidebarVisible ?? true ? .all : .detailOnly },
      set: { [weak stateService] in stateService?.isSidebarVisible = $0 != .detailOnly })
  }

  private var inspectorVisibility: Binding<Bool> {
    Binding(
      get: { [weak stateService] in stateService?.isInspectorVisible ?? true },
      set: { [weak stateService] in stateService?.isInspectorVisible = $0 })
  }
}
