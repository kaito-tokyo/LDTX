// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

extension Binding {
  /// Resolves a display value without inserting it into the stored document.
  /// Only an actual edit writes a value into an absent field.
  func defaulting<Wrapped>(to value: Wrapped) -> Binding<Wrapped> where Value == Wrapped? {
    Binding<Wrapped>(get: { wrappedValue ?? value }, set: { wrappedValue = $0 })
  }
}

/// The message of one kind of Vision, as the Inspectors read and edit it.
protocol WorkspaceVisionCase {
  init?(_ vision: Ldtx_Workspace_V4_VisionWrapper.Vision)
  var wrapped: Ldtx_Workspace_V4_VisionWrapper.Vision { get }
  var internalID: Int64? { get }
}

extension Ldtx_Workspace_V4_OcrVision: WorkspaceVisionCase {
  init?(_ vision: Ldtx_Workspace_V4_VisionWrapper.Vision) {
    guard case .ocrVision(let value) = vision else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VisionWrapper.Vision { .ocrVision(self) }
}

extension Ldtx_Workspace_V4_LdtxSceneDetectorVision: WorkspaceVisionCase {
  init?(_ vision: Ldtx_Workspace_V4_VisionWrapper.Vision) {
    guard case .ldtxSceneDetectorVision(let value) = vision else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VisionWrapper.Vision { .ldtxSceneDetectorVision(self) }
}

extension Ldtx_Workspace_V4_LiveTranscriptionVision: WorkspaceVisionCase {
  init?(_ vision: Ldtx_Workspace_V4_VisionWrapper.Vision) {
    guard case .liveTranscriptionVision(let value) = vision else { return nil }
    self = value
  }
  var wrapped: Ldtx_Workspace_V4_VisionWrapper.Vision { .liveTranscriptionVision(self) }
}

extension Bindable where Value == WorkspaceDocument {
  /// A binding to the Vision `internalID` of kind `Vision`, or nil when there is none. A removed
  /// Vision may still be read while SwiftUI tears down its Inspector, so reads fall back to the
  /// Vision as it was when the binding was made.
  @MainActor
  func vision<Vision: WorkspaceVisionCase>(
    internalID: Int64, as _: Vision.Type = Vision.self, undoManager: UndoManager? = nil
  ) -> Binding<Vision>? {
    let store = wrappedValue
    func current() -> (index: Int, vision: Vision)? {
      for (index, wrapper) in store.workspaceDefinition.visions.enumerated() {
        if let vision = wrapper.vision.flatMap(Vision.init), vision.internalID == internalID {
          return (index, vision)
        }
      }
      return nil
    }
    guard let initial = current()?.vision else { return nil }
    return Binding(
      get: { current()?.vision ?? initial },
      set: { updated in
        guard updated.internalID == internalID, let index = current()?.index else { return }
        store.editWorkspace(undoManager: undoManager) { workspace in
          workspace.definition.visions[index].vision = updated.wrapped
        }
      })
  }

  @MainActor
  func ocrVision(internalID: Int64, undoManager: UndoManager? = nil)
    -> Binding<Ldtx_Workspace_V4_OcrVision>?
  { vision(internalID: internalID, undoManager: undoManager) }

  @MainActor
  func ldtxSceneDetectorVision(internalID: Int64, undoManager: UndoManager? = nil)
    -> Binding<Ldtx_Workspace_V4_LdtxSceneDetectorVision>?
  { vision(internalID: internalID, undoManager: undoManager) }

  @MainActor
  func liveTranscriptionVision(internalID: Int64, undoManager: UndoManager? = nil)
    -> Binding<Ldtx_Workspace_V4_LiveTranscriptionVision>?
  { vision(internalID: internalID, undoManager: undoManager) }
}
