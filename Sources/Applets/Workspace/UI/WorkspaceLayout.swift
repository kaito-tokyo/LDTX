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
    // the window minimum width is set once, outside the split view, from the side pane widths the
    // split view laid out. A detail column that measured its minimum from its content counted the
    // Sidebar it extends under in some layout passes and not in others, and a window narrower
    // than the side panes and the Content minimum kept SwiftUI updating safe areas. On macOS 27.0
    // both make the split view update constraints without end, which AppKit stops with an
    // exception.
    NavigationSplitView(columnVisibility: sidebarVisibility) {
      sidebar
        .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { sidebarWidth = $0 }
        // The Workspace toolbar has its own Sidebar toggle at a fixed position.
        .toolbar(removing: .sidebarToggle)
        .navigationSplitViewColumnWidth(min: Self.sidebarMinimumWidth, ideal: 240)
    } detail: {
      content
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .inspector(isPresented: inspectorVisibility) {
          inspector
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { inspectorWidth = $0 }
            .inspectorColumnWidth(min: Self.inspectorMinimumWidth, ideal: 320, max: 480)
        }
        .frame(minWidth: 0, maxWidth: .infinity)
    }
    .frame(minWidth: minimumWidth, minHeight: 400)
  }

  static var sidebarMinimumWidth: CGFloat { 200 }
  static var inspectorMinimumWidth: CGFloat { 240 }

  @State private var sidebarWidth: CGFloat = 240
  @State private var inspectorWidth: CGFloat = 320

  /// The narrowest window that keeps the Content minimum width beside the visible side panes.
  /// The split view keeps side pane widths when the window shrinks, so their laid-out widths
  /// count, never less than their minimums.
  private var minimumWidth: CGFloat {
    WorkspaceDocument.minimumContentWidth
      + (stateService.isSidebarVisible ? max(sidebarWidth, Self.sidebarMinimumWidth) : 0)
      + (stateService.isInspectorVisible ? max(inspectorWidth, Self.inspectorMinimumWidth) : 0)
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
