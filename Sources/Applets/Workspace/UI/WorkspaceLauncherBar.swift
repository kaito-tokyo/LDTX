// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI
import UniformTypeIdentifiers

/// A row above the Content that opens the Workspace launcher's links and edits them in a sheet.
///
/// The bar keeps launcher links out of the window toolbar, so the number of links does not
/// compete with the toolbar's own controls.
struct WorkspaceLauncherBar: View {
  let stateService: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  @Environment(\.undoManager) private var undoManager
  @State private var isEditing = false

  var body: some View {
    let entries = stateService.workspace.launcher.entries
    HStack(spacing: 6) {
      if entries.isEmpty {
        Button("Add Launcher Links…", systemImage: "plus") { isEditing = true }
          .buttonStyle(.borderless)
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("workspace.launcherBar.add")
        Spacer(minLength: 0)
      } else {
        ScrollView(.horizontal) {
          HStack(spacing: 6) {
            ForEach(entries.indices, id: \.self) { index in
              entryButton(entries[index])
            }
          }
          .padding(.vertical, 1)
        }
        .scrollIndicators(.never)
        if entries.count > 1 {
          Button("Open All", systemImage: "square.stack") {
            Self.openAll(entries, with: runtimeActions())
          }
          .labelStyle(.iconOnly)
          .help("Open All Links")
          .disabled(!entries.contains(where: \.isOpenable))
          .accessibilityIdentifier("workspace.launcherBar.openAll")
        }
        Button("Edit Launcher…", systemImage: "pencil") { isEditing = true }
          .labelStyle(.iconOnly)
          .help("Edit Launcher Links")
          .accessibilityIdentifier("workspace.launcherBar.edit")
      }
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .padding(.horizontal, 8)
    .frame(height: 28)
    .disabled(stateService.isClosed)
    .sheet(isPresented: $isEditing) {
      WorkspaceLauncherEditor(stateService: stateService, undoManager: undoManager)
    }
  }

  /// A text-only button. A colored entry is a prominent button in its color; the title carries
  /// the meaning, so the color is never the only signal.
  @ViewBuilder
  private func entryButton(_ entry: WorkspaceLauncherEntry) -> some View {
    let button = Button {
      runtimeActions()?.openLauncherEntry(entry)
    } label: {
      Text(entry.menuTitle).lineLimit(1)
    }
    Group {
      if let color = entry.color {
        button.buttonStyle(.borderedProminent).tint(color.swiftUIColor)
      } else {
        button.buttonStyle(.bordered)
      }
    }
    .help(entry.helpText)
    .disabled(!entry.isOpenable)
    .contextMenu {
      Button("Edit Launcher…") { isEditing = true }
    }
    .accessibilityIdentifier("workspace.launcherBar.entry")
  }

  /// Opens every entry with a valid URL or with only an application, in order, skipping the rest.
  static func openAll(
    _ entries: [WorkspaceLauncherEntry], with actions: (any WorkspaceRuntimeActions)?
  ) {
    guard let actions else { return }
    for entry in entries where entry.isOpenable {
      actions.openLauncherEntry(entry)
    }
  }

}

extension View {
  /// Puts the Workspace Launcher Bar above this view, which is the Content pane of a Workspace.
  public func workspaceLauncherBar(
    stateService: WorkspaceDocument,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?
  ) -> some View {
    VStack(spacing: 0) {
      WorkspaceLauncherBar(stateService: stateService, runtimeActions: runtimeActions)
      Divider()
      self
    }
  }
}

/// Edits the launcher entries. Every change commits to the Document as one Undo step.
struct WorkspaceLauncherEditor: View {
  let stateService: WorkspaceDocument
  let undoManager: UndoManager?
  @Environment(\.dismiss) private var dismiss
  // fileImporter sets isPresented to false before calling its completion, so the row being
  // edited is kept apart from the presentation flag.
  @State private var isChoosingApplication = false
  @State private var applicationTargetIndex: Int?

  var body: some View {
    let entries = stateService.workspace.launcher.entries
    VStack(alignment: .leading, spacing: 12) {
      Text("Launcher")
        .font(.headline)
      Text(
        "Links opened from the Launcher Bar while working with this Workspace. Leave the URL empty to open only the application."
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
            ForEach(entries.indices, id: \.self) { index in
              entryRow(index: index, entry: entries[index])
              if index < entries.count - 1 { Divider() }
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
      let target = applicationTargetIndex
      applicationTargetIndex = nil
      guard let index = target, case .success(let url) = result else { return }
      let isAccessing = url.startAccessingSecurityScopedResource()
      defer { if isAccessing { url.stopAccessingSecurityScopedResource() } }
      guard let identifier = Bundle(url: url)?.bundleIdentifier else { return }
      edit { entries in
        guard entries.indices.contains(index) else { return }
        entries[index].applicationBundleIdentifier = identifier
      }
    }
  }

  private func entryRow(index: Int, entry: WorkspaceLauncherEntry) -> some View {
    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
      GridRow {
        Text("Name").gridColumnAlignment(.trailing)
        TextField("Name", text: field(index, \.name), prompt: Text("YouTube Studio"))
          .labelsHidden()
        Button("Remove Link", systemImage: "minus.circle") {
          edit { entries in
            guard entries.indices.contains(index) else { return }
            entries.remove(at: index)
          }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .help("Remove this link")
      }
      GridRow {
        Text("URL")
        TextField("URL", text: field(index, \.url), prompt: Text("https://studio.youtube.com/"))
          .labelsHidden()
          .textContentType(.URL)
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
            applicationTargetIndex = index
            isChoosingApplication = true
          }
          Button("Use Default") {
            edit { entries in
              guard entries.indices.contains(index) else { return }
              entries[index].applicationBundleIdentifier = nil
            }
          }
          .disabled(entry.applicationBundleIdentifier == nil)
        }
      }
      GridRow {
        Text("Color")
        Picker("Color", selection: colorField(index)) {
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
        .labelsHidden()
        .fixedSize()
      }
    }
  }

  private func colorField(_ index: Int) -> Binding<WorkspaceLauncherColor?> {
    Binding(
      get: {
        let entries = stateService.workspace.launcher.entries
        return entries.indices.contains(index) ? entries[index].color : nil
      },
      set: { value in
        edit { entries in
          guard entries.indices.contains(index) else { return }
          entries[index].color = value
        }
      })
  }

  private func field(_ index: Int, _ keyPath: WritableKeyPath<WorkspaceLauncherEntry, String>)
    -> Binding<String>
  {
    Binding(
      get: {
        let entries = stateService.workspace.launcher.entries
        return entries.indices.contains(index) ? entries[index][keyPath: keyPath] : ""
      },
      set: { value in
        edit { entries in
          guard entries.indices.contains(index) else { return }
          entries[index][keyPath: keyPath] = value
        }
      })
  }

  private func edit(_ change: (inout [WorkspaceLauncherEntry]) -> Void) {
    stateService.editWorkspace(undoManager: undoManager) { change(&$0.launcher.entries) }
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
