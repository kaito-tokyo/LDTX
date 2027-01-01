// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

/// The Delete button at the end of a video component, audio device or Vision inspector.
struct WorkspaceResourceDeleteButton: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let kind: WorkspaceRemovableResource
  let id: Int64
  var onDeleted: (() -> Void)? = nil

  var body: some View {
    Section {
      HStack {
        Spacer()
        Button("Delete", role: .destructive) {
          if WorkspaceResourceDeletion.delete(
            id, kind: kind, from: document, undoManager: undoManager)
          {
            onDeleted?()
          }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.red)
        .accessibilityLabel(deleteLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
      }
      if WorkspaceResourceDeletion.isInUse(id, kind: kind, in: document) {
        Text(inUseMessage)
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .disabled(!WorkspaceResourceDeletion.canDelete(id, kind: kind, in: document))
  }

  private var deleteLabel: String {
    let definition = document.workspaceDefinition
    switch kind {
    case .videoComponent:
      let name = definition.videoComponents.first { $0.internalID == id }?.displayName
      return "Delete Video Component \(name ?? "")"
    case .audioDevice:
      let name = definition.audioDevices.first { $0.internalID == id }?.displayName
      return "Delete Audio Device \(name ?? "")"
    case .vision:
      let name = definition.visions.first { $0.internalID == id }?.displayName
      return "Delete Vision \(name ?? "")"
    }
  }

  private var inUseMessage: LocalizedStringKey {
    switch kind {
    case .videoComponent: "Change the input of Visions using this component before deleting it."
    case .audioDevice: "Change the audio input of Visions using this device before deleting it."
    case .vision: "Remove this Vision's values from Dynamic Texts before deleting it."
    }
  }

  private var accessibilityIdentifier: String {
    switch kind {
    case .videoComponent: "deleteVideoComponent"
    case .audioDevice: "deleteAudioInputDevice"
    case .vision: "deleteVision"
    }
  }
}

/// Deletes resources from the document by the rule of ``WorkspaceV4Bundle/removeResource(_:kind:)``.
@MainActor
enum WorkspaceResourceDeletion {
  /// True when a Vision reads the resource, or a Dynamic Text shows the Vision, or a Dynamic Text
  /// cannot be read to tell.
  static func isInUse(
    _ id: Int64, kind: WorkspaceRemovableResource, in document: WorkspaceDocument
  ) -> Bool {
    let definition = document.workspaceDefinition
    switch kind {
    case .videoComponent, .audioDevice: return definition.isVisionInput(id)
    case .vision: return (try? definition.isShownByDynamicText(id)) ?? true
    }
  }

  static func canDelete(
    _ id: Int64, kind: WorkspaceRemovableResource, in document: WorkspaceDocument
  ) -> Bool {
    let definition = document.workspaceDefinition
    let exists =
      switch kind {
      case .videoComponent: definition.videoComponents.contains { $0.internalID == id }
      case .audioDevice: definition.audioDevices.contains { $0.internalID == id }
      case .vision: definition.visions.contains { $0.internalID == id }
      }
    return exists && !document.isOutputActive && !document.isClosed
      && !isInUse(id, kind: kind, in: document)
  }

  /// Deletes the resource as one Undo step and clears the inspector if it showed it. App-local
  /// device assignments stay so that Undo restores the resource with its device.
  @discardableResult static func delete(
    _ id: Int64, kind: WorkspaceRemovableResource, from document: WorkspaceDocument,
    undoManager: UndoManager? = nil
  ) -> Bool {
    guard canDelete(id, kind: kind, in: document) else { return false }
    do {
      try document.editWorkspace(undoManager: undoManager) {
        try $0.removeResource(id, kind: kind)
      }
    } catch {
      document.operationErrors.append(error as NSError)
      return false
    }
    if document.inspectorSelector?.internalID == id {
      document.inspectorSelector = nil
    }
    return true
  }
}
