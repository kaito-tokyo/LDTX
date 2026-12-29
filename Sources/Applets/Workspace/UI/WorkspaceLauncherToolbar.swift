// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI
import UniformTypeIdentifiers

/// The launcher gives output controls priority when toolbar space is limited.
struct WorkspaceLauncherToolbarItems: ToolbarContent {
  let document: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  let windowWidth: CGFloat

  var body: some ToolbarContent {
    let entries = document.workspace.launcher.entries
    if entries.isEmpty {
      ToolbarItem(id: "workspace.launcher.add", placement: .navigation) {
        Button("Add Launcher Links…", systemImage: "plus") {
          document.isEditingLauncher = true
        }
        .help("Add Launcher Links")
        .disabled(document.isClosed)
        .accessibilityIdentifier("workspace.launcher.add")
      }
      .visibilityPriority(.low)
    } else if showsDirectButtons(entries) {
      ForEach(entries) { entry in
        ToolbarItem(id: "workspace.launcher.entry.\(entry.id)", placement: .navigation) {
          WorkspaceLauncherEntryButton(
            entry: entry, document: document, runtimeActions: runtimeActions, isInToolbar: true)
        }
        .visibilityPriority(.low)
      }
      ToolbarItem(id: "workspace.launcher.edit", placement: .navigation) {
        editButton.help("Edit Launcher Links")
      }
      .visibilityPriority(.low)
    } else {
      ToolbarItem(id: "workspace.launcher", placement: .navigation) {
        Menu("Launcher", systemImage: "arrow.up.forward.app") {
          ForEach(entries) { entry in
            WorkspaceLauncherEntryButton(
              entry: entry, document: document, runtimeActions: runtimeActions, isInToolbar: false)
          }
          Divider()
          editButton
        }
        .help("Launcher")
        .disabled(document.isClosed)
        .accessibilityIdentifier("workspace.launcher")
      }
      .visibilityPriority(.low)
    }
  }

  private var editButton: some View {
    Button("Edit Launcher…", systemImage: "pencil") { document.isEditingLauncher = true }
      .disabled(document.isClosed)
      .accessibilityIdentifier("workspace.launcher.edit")
  }

  private func showsDirectButtons(_ entries: [WorkspaceLauncherEntry]) -> Bool {
    let attributes = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 15)]
    let entriesWidth = entries.reduce(CGFloat.zero) { width, entry in
      let titleWidth = (entry.menuTitle as NSString).size(withAttributes: attributes).width
      return width + ceil(min(titleWidth, WorkspaceLauncherEntryButton.maximumTitleWidth)) + 40
    }
    // Reserve space for the window controls, existing toolbar buttons and the edit button.
    // The sidebar toggle may occupy a separate region of the toolbar.
    let reservedWidth: CGFloat = document.isSidebarVisible ? 640 : 440
    return windowWidth >= reservedWidth + entriesWidth
  }
}

/// A launcher action named by the user, with the entry's optional icon color.
private struct WorkspaceLauncherEntryButton: View {
  static let maximumTitleWidth: CGFloat = 125
  let entry: WorkspaceLauncherEntry
  let document: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  let isInToolbar: Bool

  var body: some View {
    Button {
      runtimeActions()?.openLauncherEntry(entry)
    } label: {
      if isInToolbar {
        HStack(spacing: 3) {
          icon.accessibilityHidden(true)
          Text(entry.menuTitle)
            .lineLimit(1)
            .frame(maxWidth: Self.maximumTitleWidth)
        }
        .fixedSize(horizontal: true, vertical: false)
      } else {
        Label {
          Text(entry.menuTitle)
        } icon: {
          icon
        }
        .labelStyle(.titleAndIcon)
      }
    }
    .help(entry.helpText)
    .disabled(document.isClosed || !entry.isOpenable)
    .accessibilityIdentifier("workspace.launcher.entry")
  }

  private var icon: Image {
    if let color = entry.color,
      let symbol = NSImage(
        systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil
      )?.withSymbolConfiguration(.init(paletteColors: [NSColor(color.swiftUIColor)]))
    {
      return Image(nsImage: symbol)
    }
    return Image(systemName: "arrow.up.forward.app")
  }
}

extension View {
  /// Presents the launcher editor of a Workspace window when its toolbar asks for it.
  public func workspaceLauncherEditor(document: WorkspaceDocument) -> some View {
    modifier(WorkspaceLauncherEditorPresenter(document: document))
  }
}

private struct WorkspaceLauncherEditorPresenter: ViewModifier {
  @Bindable var document: WorkspaceDocument
  @Environment(\.undoManager) private var undoManager

  func body(content: Content) -> some View {
    content.sheet(isPresented: $document.isEditingLauncher) {
      WorkspaceLauncherEditor(document: document, undoManager: undoManager)
    }
  }
}

/// Edits the launcher entries. Every change commits to the Document as one Undo step.
struct WorkspaceLauncherEditor: View {
  let document: WorkspaceDocument
  let undoManager: UndoManager?
  @Environment(\.dismiss) private var dismiss
  // fileImporter sets isPresented to false before calling its completion, so the row being
  // edited is kept apart from the presentation flag.
  @State private var isChoosingApplication = false
  @State private var applicationTargetID: WorkspaceLauncherEntry.ID?

  var body: some View {
    let entries = document.workspace.launcher.entries
    VStack(alignment: .leading, spacing: 12) {
      Text("Launcher")
        .font(.headline)
      Text(
        "Leave the URL empty to open only the application."
      )
      .font(.callout)
      .foregroundStyle(.secondary)
      if entries.isEmpty {
        Text("No links")
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 80)
      } else {
        ScrollView {
          VStack(spacing: 12) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
              entryRow(entry, number: index + 1)
              if entry.id != entries.last?.id { Divider() }
            }
          }
        }
        .frame(minHeight: 120, maxHeight: 400)
      }
      HStack {
        Button("Add Link", systemImage: "plus") {
          edit { $0.append(WorkspaceLauncherEntry()) }
        }
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding()
    .frame(width: 520)
    .fileImporter(isPresented: $isChoosingApplication, allowedContentTypes: [.application]) {
      result in
      let target = applicationTargetID
      applicationTargetID = nil
      guard let id = target, case .success(let url) = result else { return }
      let isAccessing = url.startAccessingSecurityScopedResource()
      defer { if isAccessing { url.stopAccessingSecurityScopedResource() } }
      guard let identifier = Bundle(url: url)?.bundleIdentifier else { return }
      edit(id) { $0.applicationBundleIdentifier = identifier }
    }
  }

  private func entryRow(_ entry: WorkspaceLauncherEntry, number: Int) -> some View {
    // Each link has a distinct spoken name even when the user leaves its name empty.
    let link = entry.name.isEmpty ? "Link \(number)" : "Link \(number), \(entry.name)"
    return Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
      GridRow {
        Text("Name").gridColumnAlignment(.trailing)
        TextField("Name", text: field(entry.id, \.name), prompt: Text("YouTube Studio"))
          .groupsWorkspaceEdits()
          .labelsHidden()
          .accessibilityLabel("Link \(number) Name")
        Button("Remove Link", systemImage: "minus.circle") {
          edit { $0.removeAll { $0.id == entry.id } }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Remove this link")
        .accessibilityLabel("Remove \(link)")
      }
      GridRow {
        Text("URL")
        TextField("URL", text: field(entry.id, \.url), prompt: Text("https://studio.youtube.com/"))
          .groupsWorkspaceEdits()
          .labelsHidden()
          .textContentType(.URL)
          .accessibilityLabel("URL for \(link)")
      }
      if !entry.url.isEmpty, entry.openableURL == nil {
        GridRow {
          Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
          Label("Enter an http or https URL.", systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
      GridRow {
        Text("Open With")
        HStack {
          Text(applicationName(entry.applicationBundleIdentifier))
            .foregroundStyle(entry.applicationBundleIdentifier == nil ? .secondary : .primary)
          Spacer()
          Button("Choose…") {
            applicationTargetID = entry.id
            isChoosingApplication = true
          }
          .accessibilityLabel("Choose Application for \(link)…")
          Button("Use Default") {
            edit(entry.id) { $0.applicationBundleIdentifier = nil }
          }
          .accessibilityLabel("Use Default Application for \(link)")
          .disabled(entry.applicationBundleIdentifier == nil)
        }
      }
      GridRow {
        Text("Color")
        Picker("Color", selection: colorField(entry.id)) {
          Text("None").tag(WorkspaceLauncherColor?.none)
          Divider()
          ForEach(WorkspaceLauncherColor.allCases, id: \.self) { color in
            Label {
              Text(color.title)
            } icon: {
              Image(systemName: "circle.fill").foregroundStyle(color.swiftUIColor)
            }
            .tag(WorkspaceLauncherColor?.some(color))
          }
        }
        .accessibilityLabel("Color for \(link)")
        .accessibilityIdentifier("workspace.launcher.color.\(entry.id)")
        .modifier(
          WorkspaceChoiceActions(
            title: "Color for \(link)", selection: colorField(entry.id),
            options: [(nil, "None")]
              + WorkspaceLauncherColor.allCases.map { (Optional($0), $0.title) })
        )
        .labelsHidden()
        .fixedSize()
      }
    }
  }

  private func colorField(_ id: WorkspaceLauncherEntry.ID) -> Binding<WorkspaceLauncherColor?> {
    Binding(
      get: { entry(id)?.color },
      set: { value in edit(id) { $0.color = value } })
  }

  private func field(
    _ id: WorkspaceLauncherEntry.ID, _ keyPath: WritableKeyPath<WorkspaceLauncherEntry, String>
  ) -> Binding<String> {
    Binding(
      get: { entry(id)?[keyPath: keyPath] ?? "" },
      set: { value in edit(id) { $0[keyPath: keyPath] = value } })
  }

  private func entry(_ id: WorkspaceLauncherEntry.ID) -> WorkspaceLauncherEntry? {
    document.workspace.launcher.entries.first { $0.id == id }
  }

  /// Changes the entry `id` names, wherever it is now; nothing happens once it is removed.
  private func edit(
    _ id: WorkspaceLauncherEntry.ID, _ change: (inout WorkspaceLauncherEntry) -> Void
  ) {
    edit { entries in
      guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
      change(&entries[index])
    }
  }

  private func edit(_ change: (inout [WorkspaceLauncherEntry]) -> Void) {
    document.editWorkspace(undoManager: undoManager) { change(&$0.launcher.entries) }
  }

  /// The installed application's name, or the bundle identifier when it is not installed.
  private func applicationName(_ identifier: String?) -> String {
    guard let identifier else { return String(localized: "Default Application") }
    guard let name = installedApplicationName(identifier) else {
      return String(localized: "\(identifier) (not installed)")
    }
    return name
  }
}

/// The display name of the installed application, or nil when it is not installed.
private func installedApplicationName(_ identifier: String) -> String? {
  guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
    return nil
  }
  return FileManager.default.displayName(atPath: url.path)
}

extension WorkspaceLauncherEntry {
  /// The name, or the URL when the entry has no name. The name is only what the user entered;
  /// it is never derived from the application.
  var menuTitle: String {
    let name = name.trimmingCharacters(in: .whitespaces)
    if !name.isEmpty { return name }
    let url = url.trimmingCharacters(in: .whitespaces)
    return url.isEmpty ? String(localized: "Untitled Link") : url
  }

  /// The URL, or the application for an entry that opens only its application.
  var helpText: String {
    guard opensApplicationOnly, let identifier = applicationBundleIdentifier else { return url }
    return installedApplicationName(identifier) ?? identifier
  }
}

extension WorkspaceLauncherColor {
  /// The system color, which adapts to light and dark appearance.
  var swiftUIColor: Color {
    switch self {
    case .red: .red
    case .orange: .orange
    case .yellow: .yellow
    case .green: .green
    case .blue: .blue
    case .purple: .purple
    case .pink: .pink
    case .gray: .gray
    }
  }

  var title: String {
    switch self {
    case .red: String(localized: "Red")
    case .orange: String(localized: "Orange")
    case .yellow: String(localized: "Yellow")
    case .green: String(localized: "Green")
    case .blue: String(localized: "Blue")
    case .purple: String(localized: "Purple")
    case .pink: String(localized: "Pink")
    case .gray: String(localized: "Gray")
    }
  }
}
