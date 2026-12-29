// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

struct WorkspaceCanvasInspector: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument

  var body: some View {
    Form {
      formContent
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    Section("Canvas") {
      WorkspaceChoicePicker(
        "Frame Rate", id: "workspace.canvas.frameRate", selection: frameRateBinding,
        options: Self.supportedFrameRates.map { ($0, "\($0) fps") },
        unavailable: { "\($0) fps (Unsupported)" }
      )
      .pickerStyle(.menu)
      .disabled(document.isOutputActive)
      LabeledContent("Landscape Profile", value: canvas.landscapeProfileID ?? "")
      LabeledContent("Portrait Profile", value: canvas.portraitProfileID ?? "")
      WorkspaceChoicePicker(
        "PTS Master VFX Source", id: "workspace.canvas.ptsMaster", selection: ptsMasterBinding,
        options: [(nil, "Automatic")]
          + videoDevices.map { (Optional($0.id), $0.definition.displayName ?? "") },
        unavailable: { _ in "Unavailable" }
      )
      .pickerStyle(.menu)
    }
    .disabled(document.isOutputActive)

  }

  private var canvas: Ldtx_Workspace_V4_CanvasConfiguration {
    document.workspaceDefinition.canvasConfiguration ?? .init()
  }

  /// The VFX Sources that can be the PTS master, each with its checked internal ID.
  private var videoDevices: [IdentifiedResource<Ldtx_Workspace_V4_VfxSourceComponent>] {
    Self.ptsMasterCandidates(document.workspaceDefinition.videoComponents)
  }

  static func ptsMasterCandidates(
    _ videoComponents: [Ldtx_Workspace_V4_VideoComponentWrapper],
    reportMissingID: (_ index: Int) -> Void = {
      reportMissingInternalID(kind: "Video Component", at: $0)
    }
  ) -> [IdentifiedResource<Ldtx_Workspace_V4_VfxSourceComponent>] {
    // The reported position is the Video Component's, so check before filtering to VFX Sources.
    IdentifiedResource.list(
      videoComponents, internalID: \.internalID, reportMissingID: reportMissingID
    ).compactMap { component in
      guard case .vfxSource(let device) = component.definition.videoComponent else { return nil }
      return IdentifiedResource(id: component.id, definition: device)
    }
  }

  /// The Workspace frame rates offered for editing. A Workspace saved with another rate keeps
  /// it until the user picks one of these.
  static let supportedFrameRates = [30, 60]

  private var frameRate: Int {
    let value = document.workspaceDefinition.canvasConfiguration?.frameRate ?? 0
    return value == 0 ? 60 : Int(value)
  }

  private var frameRateBinding: Binding<Int> {
    Binding(
      get: { frameRate },
      set: { value in
        var definition = document.workspaceDefinition
        var configuration = definition.canvasConfiguration ?? .init()
        configuration.frameRate = UInt32(value)
        definition.canvasConfiguration = configuration
        document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.definition = definition
        }
      }
    )
  }

  private var ptsMasterBinding: Binding<Int64?> {
    Binding(
      get: {
        canvas.ptsMasterVfxSourceInternalID
      },
      set: { internalID in
        var definition = document.workspaceDefinition
        var configuration = definition.canvasConfiguration ?? .init()
        if let internalID {
          configuration.ptsMasterVfxSourceInternalID = internalID
        } else {
          configuration.ptsMasterVfxSourceInternalID = nil
        }
        definition.canvasConfiguration = configuration
        document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.definition = definition
        }
      }
    )
  }
}
