// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI
import UniformTypeIdentifiers

/// Opens the links of the Workspace launcher, and edits them in a sheet.
struct WorkspaceLauncherMenu: View {
  let stateService: WorkspaceDocument
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  @Environment(\.undoManager) private var undoManager
  @State private var isEditing = false

  var body: some View {
    let entries = stateService.workspace.launcher.entries
    Menu("Launcher", systemImage: "arrow.up.forward.app") {
      ForEach(entries.indices, id: \.self) { index in
        let entry = entries[index]
        Button(entry.menuTitle) { runtimeActions()?.openLauncherEntry(entry) }
          .disabled(entry.openableURL == nil)
      }
      if entries.count > 1 {
        Divider()
        Button("Open All") {
          for entry in entries where entry.openableURL != nil {
            runtimeActions()?.openLauncherEntry(entry)
          }
        }
        .disabled(!entries.contains { $0.openableURL != nil })
      }
      if !entries.isEmpty { Divider() }
      Button("Edit Launcher…") { isEditing = true }
    }
    .accessibilityIdentifier("workspace.launcher")
    .disabled(stateService.isClosed)
    .sheet(isPresented: $isEditing) {
      WorkspaceLauncherEditor(stateService: stateService, undoManager: undoManager)
    }
  }
}

/// Edits the launcher entries. Every change commits to the Document as one Undo step.
struct WorkspaceLauncherEditor: View {
  let stateService: WorkspaceDocument
  let undoManager: UndoManager?
  @Environment(\.dismiss) private var dismiss
  @State private var choosingApplicationIndex: Int?

  var body: some View {
    let entries = stateService.workspace.launcher.entries
    VStack(alignment: .leading, spacing: 12) {
      Text("Launcher")
        .font(.headline)
      Text("Links opened from the toolbar while working with this Workspace.")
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
    .fileImporter(
      isPresented: Binding(
        get: { choosingApplicationIndex != nil },
        set: { if !$0 { choosingApplicationIndex = nil } }),
      allowedContentTypes: [.application]
    ) { result in
      guard let index = choosingApplicationIndex, case .success(let url) = result else { return }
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
          Button("Choose…") { choosingApplicationIndex = index }
          Button("Use Default") {
            edit { entries in
              guard entries.indices.contains(index) else { return }
              entries[index].applicationBundleIdentifier = nil
            }
          }
          .disabled(entry.applicationBundleIdentifier == nil)
        }
      }
    }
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
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
      return String(localized: "\(identifier) (not installed)")
    }
    return FileManager.default.displayName(atPath: url.path)
  }
}

extension WorkspaceLauncherEntry {
  /// The name, or the URL when the entry has no name.
  var menuTitle: String {
    let name = name.trimmingCharacters(in: .whitespaces)
    if !name.isEmpty { return name }
    let url = url.trimmingCharacters(in: .whitespaces)
    return url.isEmpty ? String(localized: "Untitled Link") : url
  }
}
