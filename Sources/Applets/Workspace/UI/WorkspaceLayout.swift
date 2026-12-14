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
    // Column minimums are fixed values that never depend on content or on other columns, and
    // the window minimum width is set once, outside the split view. A detail column that measured
    // its minimum from its content counted the Sidebar it extends under in some layout passes and
    // not in others, so the split view updated constraints without end, which AppKit stops with
    // an exception on macOS 27.0.
    NavigationSplitView(columnVisibility: sidebarVisibility) {
      sidebar
        .frame(minHeight: 0, maxHeight: .infinity)
        // The Workspace toolbar has its own Sidebar toggle at a fixed position.
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: Self.sidebarMinimumWidth, ideal: 240)
    } detail: {
      content
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .inspector(isPresented: inspectorVisibility) {
          inspector
            .frame(minHeight: 0, maxHeight: .infinity)
            .inspectorColumnWidth(min: Self.inspectorMinimumWidth, ideal: 320, max: 480)
        }
        // The detail column reports a fixed minimum. Measured from its children, it includes the
        // Sidebar it extends beneath in some passes, and the split view then counts the Sidebar
        // twice.
        .frame(minWidth: 0, maxWidth: .infinity)
    }
    .frame(minWidth: minimumWidth, minHeight: 400)
  }

  static var sidebarMinimumWidth: CGFloat { 200 }
  static var inspectorMinimumWidth: CGFloat { 240 }

  /// The narrowest window that fits the visible panes at their minimum widths.
  private var minimumWidth: CGFloat {
    WorkspaceDocument.minimumContentWidth
      + (stateService.isSidebarVisible ? Self.sidebarMinimumWidth : 0)
      + (stateService.isInspectorVisible ? Self.inspectorMinimumWidth : 0)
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
