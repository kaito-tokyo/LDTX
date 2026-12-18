// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI
import os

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

  /// The Workspace's Programs in order, each with its internal ID checked once, for the Program
  /// lists to key their rows by.
  var identifiedPrograms: [IdentifiedProgram] {
    IdentifiedProgram.list(stateService.workspaceDefinition.programs)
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
    let id = WorkspaceResourceFactory.nextInternalID(
      in: stateService.workspaceDefinition, additionalIDs: stateService.workspace.resourceIDs)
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

/// A Program whose internal ID has been checked once, so the views built from it never handle
/// `nil`.
///
/// A Program's internal ID is never `nil` by rule. The proto type admits `nil`, but one appearing
/// in the app is a bug. ``list(_:reportMissingID:)`` checks every Program where a Program list is
/// built, reports a Program without an internal ID and leaves it out.
struct IdentifiedProgram: Identifiable {
  let id: Int64
  let definition: Ldtx_Workspace_V4_ProgramDefinition

  static func list(
    _ programs: [Ldtx_Workspace_V4_ProgramDefinition],
    reportMissingID: (_ index: Int) -> Void = reportMissingProgramInternalID(at:)
  ) -> [IdentifiedProgram] {
    programs.enumerated().compactMap { index, program in
      guard let id = program.internalID else {
        reportMissingID(index)
        return nil
      }
      return IdentifiedProgram(id: id, definition: program)
    }
  }
}

private let programListLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "ProgramList")

/// Reports a Program without an internal ID. A debug build stops at an assertion; a release build
/// records a fault. Only the Program's position is logged, never its name.
func reportMissingProgramInternalID(at index: Int) {
  #if DEBUG
    assertionFailure("The Program at index \(index) has no internal ID.")
  #else
    programListLogger.fault(
      "The Program at index \(index, privacy: .public) has no internal ID.")
  #endif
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

/// A fixed bar at the top of the Content pane that switches the Workspace's Program.
///
/// Each Program is one button, so switching is a single click whatever pane is shown. The
/// buttons wrap onto further rows instead of scrolling, so every Program, the selected one
/// included, stays visible. Adding, renaming and deleting Programs happen in the Programs editor
/// sheet.
struct WorkspaceProgramSwitcherBar: View {
  let actions: WorkspaceProgramActions
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError
  @State private var isEditing = false
  @State private var renameTarget: ProgramDialogs.Target?
  @State private var deleteTarget: ProgramDialogs.Target?

  var body: some View {
    let programs = actions.stateService.workspaceDefinition.programs
    Group {
      if programs.isEmpty {
        HStack(spacing: 6) {
          Button("Add Program…", systemImage: "plus") { isEditing = true }
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("workspace.programSwitcher.add")
          Spacer(minLength: 0)
        }
      } else {
        let selectedID = actions.selectedProgramID
        let canSelect = actions.canSelectProgram
        WorkspaceProgramSwitcherLayout {
          // Pinned at the leading edge, before a divider, so it never moves however many
          // Programs there are. It uses the accessory bar action style: it has no resting bezel,
          // so it never reads as a Program to switch to, yet highlights on hover and press.
          HStack(spacing: 6) {
            Button("Edit Programs…", systemImage: "pencil") { isEditing = true }
              .labelStyle(.iconOnly)
              .buttonStyle(.accessoryBarAction)
              .help("Edit Programs…")
              .accessibilityIdentifier("workspace.programSwitcher.edit")
            Divider().frame(height: 16)
          }
          ForEach(actions.identifiedPrograms) { entry in
            programButton(
              entry.definition, isSelected: entry.id == selectedID, canSelect: canSelect)
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Program")
      }
    }
    .buttonStyle(.borderless)
    .controlSize(.small)
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .frame(minHeight: 28)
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
      // sits from the start of the bar. The icon is decorative; the name identifies it.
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

/// Arranges the Program Switcher Bar without scrolling. The first subview, the Edit Programs
/// accessory, stays at the leading edge of the first row. The Program buttons after it flow left
/// to right in the remaining width and wrap onto a new row at the trailing edge; every row starts
/// at the same indent, beside the accessory.
struct WorkspaceProgramSwitcherLayout: Layout {
  var spacing: CGFloat = 6
  var rowSpacing: CGFloat = 4

  struct Arrangement: Equatable {
    var accessory: CGRect
    var items: [CGRect]
    var size: CGSize
  }

  /// Places the accessory and items for a container `width` wide. A `nil` or infinite width
  /// puts every item on one row. Any finite width wraps, and a width too narrow for the
  /// accessory and one item, such as the zero-width minimum-size probe, reports one row as wide
  /// as the accessory, so many Programs never raise the Content pane's minimum size. An item
  /// wider than a row takes a row of its own, narrowed to the row's width.
  static func arrange(
    accessory: CGSize, items sizes: [CGSize], width: CGFloat?, spacing: CGFloat,
    rowSpacing: CGFloat
  ) -> Arrangement {
    let indent = accessory.width + (sizes.isEmpty ? 0 : spacing)
    let rowWidth: CGFloat
    if let width, width.isFinite {
      guard width > indent else {
        let height = max(accessory.height, sizes.map(\.height).max() ?? 0)
        return Arrangement(
          accessory: CGRect(
            x: 0, y: (height - accessory.height) / 2, width: accessory.width,
            height: accessory.height),
          items: sizes.map {
            CGRect(x: indent, y: (height - $0.height) / 2, width: 0, height: $0.height)
          },
          size: CGSize(width: accessory.width, height: height))
      }
      rowWidth = width - indent
    } else {
      rowWidth = .infinity
    }

    // Break the items into rows, then center each item vertically in its row.
    var rows: [[Int]] = [[]]
    var rowEnd: CGFloat = 0
    var widths: [CGFloat] = []
    for (index, size) in sizes.enumerated() {
      let itemWidth = min(size.width, rowWidth)
      widths.append(itemWidth)
      if !rows[rows.count - 1].isEmpty, rowEnd + itemWidth > rowWidth {
        rows.append([])
        rowEnd = 0
      }
      rows[rows.count - 1].append(index)
      rowEnd += itemWidth + spacing
    }
    var items = [CGRect](repeating: .zero, count: sizes.count)
    var y: CGFloat = 0
    var usedWidth: CGFloat = 0
    var firstRowHeight = accessory.height
    for (rowIndex, row) in rows.enumerated() {
      var rowHeight = row.map { sizes[$0].height }.max() ?? 0
      if rowIndex == 0 {
        rowHeight = max(rowHeight, accessory.height)
        firstRowHeight = rowHeight
      }
      var x = indent
      for index in row {
        items[index] = CGRect(
          x: x, y: y + (rowHeight - sizes[index].height) / 2, width: widths[index],
          height: sizes[index].height)
        x += widths[index] + spacing
      }
      usedWidth = max(usedWidth, row.isEmpty ? accessory.width : x - spacing)
      y += rowHeight + rowSpacing
    }
    let containerWidth: CGFloat =
      if let width, width.isFinite { width } else { usedWidth }
    return Arrangement(
      accessory: CGRect(
        x: 0, y: (firstRowHeight - accessory.height) / 2, width: accessory.width,
        height: accessory.height),
      items: items, size: CGSize(width: containerWidth, height: y - rowSpacing))
  }

  private func arrangement(width: CGFloat?, subviews: Subviews) -> Arrangement {
    guard let accessory = subviews.first else {
      return Arrangement(accessory: .zero, items: [], size: .zero)
    }
    return Self.arrange(
      accessory: accessory.sizeThatFits(.unspecified),
      items: subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }, width: width,
      spacing: spacing, rowSpacing: rowSpacing)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrangement(width: proposal.width, subviews: subviews).size
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let arrangement = arrangement(width: bounds.width, subviews: subviews)
    let frames = [arrangement.accessory] + arrangement.items
    for (subview, frame) in zip(subviews, frames) {
      subview.place(
        at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
        proposal: ProposedViewSize(frame.size))
    }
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
        ForEach(actions.identifiedPrograms) { entry in
          let program = entry.definition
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
