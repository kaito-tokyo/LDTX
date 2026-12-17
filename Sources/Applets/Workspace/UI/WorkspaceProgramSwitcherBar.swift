// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

/// Selects, adds, renames and deletes the Programs of one Workspace window.
///
/// The Program Switcher Bar and the Programs editor sheet share these operations, so both
/// apply the same output restrictions and name validation.
@MainActor
struct WorkspaceProgramActions {
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  private var workspaceURL: URL? { stateService.localStateURL }

  var canSelectProgram: Bool {
    workspaceURL != nil && runtimeActions() != nil
      && stateService.recordingState.canSelectProgram
  }

  var canEditPrograms: Bool { !stateService.isOutputActive && !stateService.isClosed }

  /// The Program shown as selected: the saved selection when it is still defined, otherwise the
  /// first Program. Reading it never rewrites the saved selection.
  var selectedProgramID: Int64? {
    appletData.selectedProgram(in: stateService.workspaceDefinition, for: workspaceURL)?
      .internalID
  }

  func selectProgram(internalID: Int64) throws {
    guard let runtimeActions = runtimeActions() else {
      throw WorkspaceSelectionError(message: "Workspace runtime is unavailable.")
    }
    try runtimeActions.selectProgram(internalID: internalID)
  }

  func renameProgram(internalID: Int64, name: String, undoManager: UndoManager? = nil) throws {
    guard !stateService.isOutputActive else {
      throw WorkspaceSelectionError(message: "Programs cannot be edited during output.")
    }
    guard
      let index = stateService.workspaceDefinition.programs.firstIndex(where: {
        $0.internalID == internalID
      })
    else {
      throw WorkspaceSelectionError(message: "The Program is no longer available.")
    }
    let candidate = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !candidate.isEmpty, isNameAvailable(candidate, renaming: internalID) else {
      throw WorkspaceSelectionError(message: "Enter a unique, nonempty Program name.")
    }
    stateService.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition.programs[index].displayName = candidate
    }
    runtimeActions()?.updateProgramRuntimes()
  }

  func isNameAvailable(_ name: String, renaming internalID: Int64) -> Bool {
    var definition = stateService.workspaceDefinition
    definition.programs.removeAll { $0.internalID == internalID }
    return !WorkspaceResourceAddition.existingNames(definition).contains(name)
  }

  @discardableResult
  func addProgram(undoManager: UndoManager?) throws -> Int64 {
    guard canEditPrograms else {
      throw WorkspaceSelectionError(message: "Programs cannot be edited during output.")
    }
    let id = WorkspaceResourceFactory.nextInternalID(in: stateService.workspaceDefinition)
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = id
    program.displayName = uniqueProgramDisplayName("Program")
    var definition = stateService.workspaceDefinition
    definition.programs.append(program)
    stateService.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition = definition
    }
    if let workspaceURL {
      var state = appletData.state(for: workspaceURL)
      if state.selectedProgramInternalID == nil {
        state.selectedProgramInternalID = id
        appletData.setState(state, for: workspaceURL)
        runtimeActions()?.updateProgramRuntimes()
      }
    }
    return id
  }

  func deleteProgram(internalID: Int64, undoManager: UndoManager?) throws {
    guard let runtimeActions = runtimeActions() else {
      throw WorkspaceSelectionError(message: "Workspace runtime is unavailable.")
    }
    try runtimeActions.removeProgram(internalID: internalID, undoManager: undoManager)
  }

  func uniqueProgramDisplayName(_ base: String) -> String {
    let names = WorkspaceResourceAddition.existingNames(stateService.workspaceDefinition)
    guard names.contains(base) else { return base }
    var suffix = 2
    while names.contains("\(base) \(suffix)") { suffix += 1 }
    return "\(base) \(suffix)"
  }
}

/// The Rename and Delete dialogs for one Program, shared by the bar and the editor sheet.
private struct ProgramDialogs: ViewModifier {
  struct Target: Identifiable {
    let id: Int64
    let name: String
  }

  let actions: WorkspaceProgramActions
  @Binding var renameTarget: Target?
  @Binding var deleteTarget: Target?
  @State private var nameDraft = ""
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError

  func body(content: Content) -> some View {
    content
      .sheet(item: $renameTarget) { target in
        ItemNameDialog(
          name: $nameDraft, title: "Rename Program", fieldTitle: "Name", submitTitle: "Rename",
          isNameAvailable: { actions.isNameAvailable($0, renaming: target.id) },
          submit: { name in
            do {
              try actions.renameProgram(internalID: target.id, name: name, undoManager: undoManager)
              renameTarget = nil
            } catch { reportError(error) }
          }, cancel: { renameTarget = nil }
        )
        .onAppear { nameDraft = target.name }
      }
      .alert(
        "Delete Program?",
        isPresented: Binding(
          get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
        presenting: deleteTarget
      ) { target in
        Button("Delete", role: .destructive) {
          do {
            try actions.deleteProgram(internalID: target.id, undoManager: undoManager)
          } catch { reportError(error) }
        }
        Button("Cancel", role: .cancel) {}
      } message: { target in
        Text("Delete “\(target.name)” and its saved preferences?")
      }
  }
}

/// A fixed row at the top of the Content pane that switches the Workspace's Program.
///
/// Each Program is one button, so switching is a single click whatever pane is shown. Adding,
/// renaming and deleting Programs happen in the Programs editor sheet.
struct WorkspaceProgramSwitcherBar: View {
  let actions: WorkspaceProgramActions
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError
  @State private var isEditing = false
  @State private var renameTarget: ProgramDialogs.Target?
  @State private var deleteTarget: ProgramDialogs.Target?

  var body: some View {
    let programs = actions.stateService.workspaceDefinition.programs
    HStack(spacing: 6) {
      if programs.isEmpty {
        Button("Add Program…", systemImage: "plus") { isEditing = true }
          .foregroundStyle(.secondary)
          .accessibilityIdentifier("workspace.programSwitcher.add")
        Spacer(minLength: 0)
      } else {
        let selectedID = actions.selectedProgramID
        let canSelect = actions.canSelectProgram
        ScrollView(.horizontal) {
          HStack(spacing: 6) {
            ForEach(Array(programs.enumerated()), id: \.offset) { _, program in
              programButton(
                program, isSelected: program.internalID == selectedID, canSelect: canSelect)
            }
          }
          .padding(.vertical, 1)
        }
        .scrollIndicators(.never)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Program")
        // Pinned after a divider in the accessory bar action style: it has no resting bezel, so it
        // never reads as a Program to switch to, yet highlights on hover and press.
        Divider().frame(height: 16)
        Button("Edit Programs…") { isEditing = true }
          .buttonStyle(.accessoryBarAction)
          .accessibilityIdentifier("workspace.programSwitcher.edit")
      }
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .padding(.horizontal, 8)
    .frame(height: 28)
    .disabled(actions.stateService.isClosed)
    .sheet(isPresented: $isEditing) {
      WorkspaceProgramsEditor(actions: actions)
    }
    .modifier(
      ProgramDialogs(actions: actions, renameTarget: $renameTarget, deleteTarget: $deleteTarget))
  }

  /// A text-only button. The selected Program is a prominent button and carries the selected
  /// accessibility trait, so its fill is not the only signal.
  @ViewBuilder
  private func programButton(
    _ program: Ldtx_Workspace_V4_ProgramDefinition, isSelected: Bool, canSelect: Bool
  ) -> some View {
    let name = program.displayName ?? ""
    let button = Button {
      guard let id = program.internalID, !isSelected else { return }
      do { try actions.selectProgram(internalID: id) } catch { reportError(error) }
    } label: {
      // Each button carries the Programs icon, so it still reads as a Program however far it
      // scrolls from the start of the row. The icon is decorative; the name identifies it.
      HStack(spacing: 3) {
        Image(systemName: "rectangle.stack").accessibilityHidden(true)
        Text(name).lineLimit(1)
      }
    }
    Group {
      if isSelected {
        button.buttonStyle(.borderedProminent)
      } else {
        button.buttonStyle(.bordered)
      }
    }
    .disabled(!canSelect || program.internalID == nil)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    .contextMenu {
      Button("Rename…") {
        guard let id = program.internalID else { return }
        renameTarget = .init(id: id, name: name)
      }
      .disabled(!actions.canEditPrograms || program.internalID == nil)
      Button("Delete…") {
        guard let id = program.internalID else { return }
        deleteTarget = .init(id: id, name: name)
      }
      .disabled(!actions.canEditPrograms || program.internalID == nil)
      Divider()
      Button("Edit Programs…") { isEditing = true }
    }
    .accessibilityIdentifier("workspace.programSwitcher.program")
  }
}

/// Lists the Workspace's Programs to add, rename and delete them. Every change is one Undo step.
struct WorkspaceProgramsEditor: View {
  let actions: WorkspaceProgramActions
  @Environment(\.dismiss) private var dismiss
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError
  @State private var renameTarget: ProgramDialogs.Target?
  @State private var deleteTarget: ProgramDialogs.Target?

  var body: some View {
    let programs = actions.stateService.workspaceDefinition.programs
    let canEdit = actions.canEditPrograms
    VStack(alignment: .leading, spacing: 0) {
      Text("Programs").font(.headline).padding([.horizontal, .top], 20)
      Form {
        if programs.isEmpty {
          Text("No Program").foregroundStyle(.secondary)
        }
        ForEach(Array(programs.enumerated()), id: \.offset) { _, program in
          let name = program.displayName ?? ""
          HStack {
            Text(name)
            Spacer()
            Button("Rename…") {
              guard let id = program.internalID else { return }
              renameTarget = .init(id: id, name: name)
            }
            Button("Delete…", role: .destructive) {
              guard let id = program.internalID else { return }
              deleteTarget = .init(id: id, name: name)
            }
          }
          .disabled(!canEdit || program.internalID == nil)
        }
        Button("Add Program") {
          do { try actions.addProgram(undoManager: undoManager) } catch { reportError(error) }
        }
        .disabled(!canEdit)
        if actions.stateService.isOutputActive {
          Text("Programs cannot be edited during output.").foregroundStyle(.secondary)
        }
      }
      .formStyle(.grouped)
      .frame(minHeight: 120, maxHeight: 400)
      HStack {
        Spacer()
        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
      }
      .padding([.horizontal, .bottom], 20)
    }
    .frame(width: 420)
    .modifier(
      ProgramDialogs(actions: actions, renameTarget: $renameTarget, deleteTarget: $deleteTarget))
  }
}

extension View {
  /// Puts the Program Switcher Bar above this view, at the top of a Workspace's Content pane.
  public func workspaceProgramSwitcherBar(
    stateService: WorkspaceDocument, appletData: WorkspaceAppletData,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?
  ) -> some View {
    VStack(spacing: 0) {
      WorkspaceProgramSwitcherBar(
        actions: WorkspaceProgramActions(
          stateService: stateService, appletData: appletData, runtimeActions: runtimeActions))
      Divider()
      self
    }
  }
}
