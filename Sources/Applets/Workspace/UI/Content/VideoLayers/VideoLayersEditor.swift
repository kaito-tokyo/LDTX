// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import Observation
import SwiftUI

@MainActor @Observable
final class VideoLayersEditorState {
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let target: WorkspaceCanvasTarget
  let layerMeasurer: (any VideoLayerMeasuring)?
  private let screenResolution: (Int64) -> CGSize?
  private(set) var rows: [Int64: VideoLayersTableRowState] = [:]
  var failure: String?
  var selectedLayerID: Int64?

  var programID: Int64? {
    appletData.selectedProgram(
      in: document.workspaceDefinition, for: document.localStateURL)?.internalID
  }
  var preferences: Ldtx_Workspace_V4_ProgramPreferences {
    programID.flatMap { document.workspacePreferences[keyPath: target.preferences][$0] }
      ?? .init()
  }
  /// Layer IDs in back-to-front compositing order, as stored in the preferences.
  var layerIDs: [Int64] { preferences.videoLayerInternalIds }
  /// Layer IDs in the order they are listed: frontmost first.
  var displayedLayerIDs: [Int64] { layerIDs.reversed() }
  var canvasWidth: Int { target.defaultProfile.width }
  var canvasHeight: Int { target.defaultProfile.height }

  /// The selected layer's frame, or nil when it cannot be shown on the preview.
  var selectedFrame: VideoLayerFrame? {
    guard let selectedLayerID, layerIDs.contains(selectedLayerID) else { return nil }
    let component = document.workspaceDefinition.videoComponents
      .first { $0.internalID == selectedLayerID }?.videoComponent
    let measuredSize: CGSize? =
      switch component {
      case .clock(let clock): layerMeasurer?.naturalPixelSize(of: clock)
      case .screenCaptureVideo(let screen) where screen.usesAutomaticSize:
        screenResolution(selectedLayerID)
      default: nil
      }
    return VideoLayerFrame(
      component: component,
      transform: preferences.videoLayerTransforms[selectedLayerID] ?? .init(),
      canvasWidth: Double(canvasWidth), canvasHeight: Double(canvasHeight),
      measuredSize: measuredSize)
  }

  /// Saves a frame dragged on the preview as the selected layer's transform.
  func commitSelectedFrame(_ frame: VideoLayerFrame, undoManager: UndoManager? = nil) {
    guard let programID, let id = selectedLayerID, layerIDs.contains(id) else { return }
    let previous = preferences.videoLayerTransforms[id] ?? .init()
    let transform = frame.applied(
      to: previous, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
    guard transform != previous else { return }
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.preferences[keyPath: target.preferences][programID, default: .init()]
        .videoLayerTransforms[id] = transform
    }
    if let row = rows[id], !row.isEditing {
      row.display(transform, canvasWidth: Double(canvasWidth), canvasHeight: Double(canvasHeight))
    }
  }

  private var displayedProgramID: Int64?
  init(
    document: WorkspaceDocument, appletData: WorkspaceAppletData,
    target: WorkspaceCanvasTarget, layerMeasurer: (any VideoLayerMeasuring)? = nil,
    screenResolution: @escaping (Int64) -> CGSize? = { _ in nil }
  ) {
    self.document = document
    self.appletData = appletData
    self.target = target
    self.layerMeasurer = layerMeasurer
    self.screenResolution = screenResolution
    synchronizeRows()
  }

  func move(
    fromOffsets source: IndexSet, toOffset destination: Int, undoManager: UndoManager? = nil
  ) {
    guard let programID,
      !source.isEmpty,
      source.allSatisfy({ layerIDs.indices.contains($0) }),
      (0...layerIDs.count).contains(destination)
    else { return }
    var order = layerIDs
    order.move(fromOffsets: source, toOffset: destination)
    do {
      try commitLayerOrder(order, programID: programID, undoManager: undoManager)
      failure = nil
    } catch {
      failure = error.localizedDescription
    }
  }

  enum LayerMove: CaseIterable {
    case toFront, forward, backward, toBack

    func title(for layer: String) -> String {
      switch self {
      case .toFront: "Bring \(layer) to Front"
      case .forward: "Bring \(layer) Forward"
      case .backward: "Send \(layer) Backward"
      case .toBack: "Send \(layer) to Back"
      }
    }
  }

  func canMoveSelectedLayer(_ move: LayerMove) -> Bool {
    destination(of: move) != nil
  }

  func availableMoves(for id: Int64) -> [LayerMove] {
    guard selectedLayerID == id else { return [] }
    return LayerMove.allCases.filter { canMoveSelectedLayer($0) }
  }

  func moveSelectedLayer(_ move: LayerMove, undoManager: UndoManager? = nil) {
    guard let (index, destination) = destination(of: move) else { return }
    self.move(
      fromOffsets: IndexSet(integer: index), toOffset: destination, undoManager: undoManager)
  }

  /// Returns the source index and `Array.move` destination for the selected layer.
  private func destination(of move: LayerMove) -> (Int, Int)? {
    guard let selectedLayerID, let index = layerIDs.firstIndex(of: selectedLayerID) else {
      return nil
    }
    let last = layerIDs.count - 1
    switch move {
    case .toFront: return index < last ? (index, layerIDs.count) : nil
    case .forward: return index < last ? (index, index + 2) : nil
    case .backward: return index > 0 ? (index, index - 1) : nil
    case .toBack: return index > 0 ? (index, 0) : nil
    }
  }

  func commitLayerOrder(_ ids: [Int64], programID: Int64, undoManager: UndoManager? = nil) throws {
    guard document.workspaceDefinition.programs.contains(where: { $0.internalID == programID })
    else { throw WorkspaceSelectionError(message: "The Program is unavailable.") }
    let current =
      document.workspacePreferences[keyPath: target.preferences][programID]?
      .videoLayerInternalIds ?? []
    guard current.sorted() == ids.sorted() else {
      throw WorkspaceSelectionError(message: "The video layer order changed.")
    }
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.preferences[keyPath: target.preferences][programID, default: .init()]
        .videoLayerInternalIds = ids
    }
  }

  func synchronizeRows() {
    if displayedProgramID != programID {
      rows = [:]
      failure = nil
      selectedLayerID = nil
      displayedProgramID = programID
    }
    rows = rows.filter { layerIDs.contains($0.key) }
    if let selectedLayerID, !layerIDs.contains(selectedLayerID) {
      self.selectedLayerID = nil
    }
    let program = programID
    for id in layerIDs {
      let row = rows[id] ?? VideoLayersTableRowState()
      let component = document.workspaceDefinition.videoComponents.first { $0.internalID == id }
      row.name = component?.displayName ?? "Missing Video Layer"
      switch component?.videoComponent {
      case .vfxSource, .image, .clock, .dynamicText, .webWidget, .screenCaptureVideo:
        row.supportsPlacement = true
      default: row.supportsPlacement = false
      }
      // Match the inputs that apply source insets in the compositor.
      switch component?.videoComponent {
      case .vfxSource, .image, .screenCaptureVideo:
        row.supportsCrop = true
      default: row.supportsCrop = false
      }
      row.isHidden = preferences.videoLayerHidden[id] ?? false
      if !row.hasLocalTextChanges && !row.isEditing {
        row.display(
          preferences.videoLayerTransforms[id] ?? .init(),
          canvasWidth: Double(canvasWidth), canvasHeight: Double(canvasHeight))
      }
      row.onCommit = { [weak self, weak row] undoManager in
        guard let self, let row, row.hasLocalTextChanges, let program,
          self.programID == program,
          self.rows[id] === row,
          self.document.workspacePreferences[keyPath: self.target.preferences][program]?
            .videoLayerInternalIds.contains(id) == true
        else { return }
        let (transform, incomplete) = self.parsedTransform(for: row)
        let previous = row.transform
        if (transform.translationX?.double ?? 0)
          == (previous.translationX?.double ?? 0),
          (transform.translationY?.double ?? 0)
            == (previous.translationY?.double ?? 0),
          (transform.scaleX?.double ?? 1)
            == (previous.scaleX?.double ?? 1),
          (transform.scaleY?.double ?? 1)
            == (previous.scaleY?.double ?? 1),
          (transform.topInset?.double ?? 0) == (previous.topInset?.double ?? 0),
          (transform.rightInset?.double ?? 0) == (previous.rightInset?.double ?? 0),
          (transform.bottomInset?.double ?? 0) == (previous.bottomInset?.double ?? 0),
          (transform.leftInset?.double ?? 0) == (previous.leftInset?.double ?? 0)
        {
          row.hasLocalTextChanges = incomplete
          return
        }
        self.document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences[keyPath: self.target.preferences][program, default: .init()]
            .videoLayerTransforms[id] = transform
        }
        row.transform = transform
        row.hasLocalTextChanges = incomplete
      }
      row.onSetHidden = { [weak self, weak row] hidden, undoManager in
        guard let self, let row, let program, self.programID == program,
          self.rows[id] === row,
          self.document.workspacePreferences[keyPath: self.target.preferences][program]?
            .videoLayerInternalIds.contains(id) == true
        else { return }
        self.document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences[keyPath: self.target.preferences][program, default: .init()]
            .videoLayerHidden[id] = hidden
        }
        row.isHidden = hidden
      }
      rows[id] = row
    }
  }

  private func parsedTransform(for state: VideoLayersTableRowState)
    -> (Ldtx_Workspace_V4_BasicTransform, Bool)
  {
    var hasIncompleteText = false
    let previous = state.transform
    let previousInsets = [
      previous.topInset, previous.rightInset, previous.bottomInset, previous.leftInset,
    ]
    let fallback =
      [
        previous.translationX ?? .init(), previous.translationY ?? .init(),
        Ldtx_Workspace_V4_Rational32.with {
          $0.set(num: previous.scaleX?.num ?? 1, den: previous.scaleX?.den ?? 1)
        },
        Ldtx_Workspace_V4_Rational32.with {
          $0.set(num: previous.scaleY?.num ?? 1, den: previous.scaleY?.den ?? 1)
        },
      ] + previousInsets.map { $0 ?? .init() }
    let values = state.strings.enumerated().map { index, text in
      do {
        if index >= VideoLayersTableRowState.Field.cropTop.rawValue {
          return try Self.cropInset(text)
        }
        if index < 2 {
          let size = UInt32(index == 0 ? canvasWidth : canvasHeight)
          guard let pixels = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
          else {
            throw WorkspaceSelectionError(
              message: "Enter an integer pixel position.")
          }
          var value = Ldtx_Workspace_V4_Rational32()
          value.set(num: pixels, den: size)
          return value
        }
        guard !text.contains("/") else {
          throw WorkspaceSelectionError(message: "Enter a decimal scale.")
        }
        guard
          let decimal = Decimal(
            string: text.trimmingCharacters(in: .whitespacesAndNewlines),
            locale: Locale(identifier: "en_US_POSIX")),
          (try? RationalParseStrategy().parse(text)) != nil
        else { throw RationalInputError.invalidNumber }
        var value = Ldtx_Workspace_V4_Rational32()
        try value.set(decimal: decimal)
        return value
      } catch {
        hasIncompleteText = true
        return fallback[index]
      }
    }
    var transform = state.transform
    transform.translationX = values[0]
    transform.translationY = values[1]
    transform.scaleX = .init(value: values[2])
    transform.scaleY = .init(value: values[3])
    // Keep an absent inset absent unless its value changed.
    let insets = (0..<4).map { offset -> Ldtx_Workspace_V4_Rational32? in
      let value = values[VideoLayersTableRowState.Field.cropTop.rawValue + offset]
      let current = previousInsets[offset]
      return value.double == (current?.double ?? 0) ? current : value
    }
    transform.topInset = insets[0]
    transform.rightInset = insets[1]
    transform.bottomInset = insets[2]
    transform.leftInset = insets[3]
    return (transform, hasIncompleteText)
  }

  /// Parses a crop percentage in [0, 100] into an inset, a fraction of the content.
  private static func cropInset(_ text: String) throws -> Ldtx_Workspace_V4_Rational32 {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.contains("/") else {
      throw WorkspaceSelectionError(message: "Enter a decimal crop percentage.")
    }
    guard
      let percentage = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")),
      (try? RationalParseStrategy().parse(trimmed)) != nil
    else { throw RationalInputError.invalidNumber }
    guard percentage >= 0, percentage <= 100 else {
      throw WorkspaceSelectionError(message: "Enter a crop percentage from 0 to 100.")
    }
    var value = Ldtx_Workspace_V4_Rational32()
    try value.set(decimal: percentage / 100)
    return value
  }

}

struct VideoLayersEditor: View {
  let editor: VideoLayersEditorState

  var body: some View {
    VStack(spacing: 0) {
      VideoLayersHeader(editor: editor)
      List(selection: layerSelection) {
        ForEach(editor.displayedLayerIDs, id: \.self) { id in
          if let row = editor.rows[id] {
            VideoLayersTableRowContent(state: row, editor: editor, id: id).tag(id)
          }
        }
        if let message = editor.failure {
          Text(message).foregroundStyle(.secondary)
        } else if editor.programID == nil {
          Text("No program selected").foregroundStyle(.secondary)
        } else if editor.layerIDs.isEmpty {
          Text("No video layers").foregroundStyle(.secondary)
        }
        placement
      }
      .listStyle(.inset)
      .id(editor.programID)
    }
    // The document can load before the first layer row exists. Observe it
    // outside the lazy list so an empty list can populate itself.
    .onChange(of: editor.programID, initial: true) { _, _ in
      editor.synchronizeRows()
    }
    .onChange(of: editor.preferences) { _, _ in editor.synchronizeRows() }
    .onChange(of: editor.document.workspaceDefinition) { _, _ in editor.synchronizeRows() }
  }

  private var layerSelection: Binding<Int64?> {
    // NavigationSplitView can retain a List selection binding after closing.
    Binding(
      get: { [weak editor] in editor?.selectedLayerID },
      set: { [weak editor] in editor?.selectedLayerID = $0 })
  }

  private var placement: some View {
    Section {
      if let id = editor.selectedLayerID, let row = editor.rows[id] {
        // A String identity keeps List from matching this row to the Int64 layer selection.
        VideoLayersPlacementEditor(state: row)
          .id("placement-\(id)")
          .selectionDisabled()
      } else {
        Text("Select a layer to edit its placement.").foregroundStyle(.secondary)
          .selectionDisabled()
      }
    } header: {
      Text("Placement")
    }
  }
}

/// List merges the controls in a header or a row into static text. Keep the heading
/// outside the list so each move has an independent button, name and enabled state.
struct VideoLayersHeader: View {
  @Environment(\.undoManager) private var undoManager
  let editor: VideoLayersEditorState

  var body: some View {
    HStack(spacing: 4) {
      HStack(spacing: 6) {
        Text("Video Layers").accessibilityAddTraits(.isHeader)
        Text("Front to back")
      }
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
      Spacer(minLength: 0)
      moveButtons
    }
    .padding(.horizontal, 12)
  }

  private var moveButtons: some View {
    HStack(spacing: 2) {
      ForEach(VideoLayersEditorState.LayerMove.allCases, id: \.self) { move in
        Button {
          editor.moveSelectedLayer(move, undoManager: undoManager)
        } label: {
          switch move {
          case .toFront: Label("Bring to Front", systemImage: "arrow.up.to.line")
          case .forward: Label("Bring Forward", systemImage: "arrow.up")
          case .backward: Label("Send Backward", systemImage: "arrow.down")
          case .toBack: Label("Send to Back", systemImage: "arrow.down.to.line")
          }
        }
        .labelStyle(.iconOnly)
        .accessibilityLabel(move.title(for: selectedLayerName))
        .accessibilityIdentifier("layers.\(move)")
        .disabled(!editor.canMoveSelectedLayer(move))
        .help(helpText(move))
      }
    }
    .controlSize(.small)
    .fixedSize()
  }

  private var selectedLayerName: String {
    editor.selectedLayerID.flatMap { editor.rows[$0]?.name } ?? "Selected Layer"
  }

  private func helpText(_ move: VideoLayersEditorState.LayerMove) -> String {
    switch move {
    case .toFront: "Bring the selected layer to the front"
    case .forward: "Bring the selected layer forward one step"
    case .backward: "Send the selected layer backward one step"
    case .toBack: "Send the selected layer to the back"
    }
  }
}
