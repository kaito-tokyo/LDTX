// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

struct VideoComponentProgramLayers: View {
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let componentID: Int64

  private var internalID: Int64? {
    guard
      let component = document.workspaceDefinition.videoComponents.first(where: {
        $0.internalID == componentID
      })
    else { return nil }
    return component.internalID
  }

  var body: some View {
    Section("Video Layers") {
      if let program = appletData.selectedProgram(
        in: document.workspaceDefinition, for: document.localStateURL),
        let programID = WorkspaceInternalID.checked(program.internalID, of: "Program")
      {
        LabeledContent("Program", value: program.displayName ?? "")
        let name =
          document.workspaceDefinition.videoComponents.first { $0.internalID == componentID }?
          .displayName ?? ""
        Toggle("Landscape", isOn: membership(for: programID, target: .landscape))
          .accessibilityLabel("Include \(name) in Landscape")
        Toggle("Portrait", isOn: membership(for: programID, target: .portrait))
          .accessibilityLabel("Include \(name) in Portrait")
      } else {
        Text("No program selected").foregroundStyle(.secondary)
        Toggle("Landscape", isOn: .constant(false)).disabled(true)
        Toggle("Portrait", isOn: .constant(false)).disabled(true)
      }
    }
    .disabled(document.isOutputActive || internalID == nil)
  }

  func setIncluded(_ included: Bool, programID: Int64, target: WorkspaceCanvasTarget) throws {
    guard !document.isOutputActive,
      document.workspaceDefinition.programs.contains(where: { $0.internalID == programID }),
      internalID != nil
    else { throw WorkspaceSelectionError(message: "Video layer membership cannot be changed now.") }
    var ids =
      document.workspacePreferences[keyPath: target.preferences][programID]?
      .videoLayerInternalIds ?? []
    if included {
      guard !ids.contains(componentID) else { return }
      ids.append(componentID)
    } else {
      guard ids.contains(componentID) else { return }
      ids.removeAll { $0 == componentID }
    }
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.preferences[keyPath: target.preferences][programID, default: .init()]
        .videoLayerInternalIds = ids
    }
  }

  func membership(for programID: Int64, target: WorkspaceCanvasTarget) -> Binding<Bool> {
    Binding(
      get: {
        guard let id = internalID,
          let program = document.workspaceDefinition.programs.first(where: {
            $0.internalID == programID
          }
          )
        else { return false }
        return document.workspacePreferences[keyPath: target.preferences][programID]?
          .videoLayerInternalIds.contains(id) ?? false
      },
      set: { value in
        do {
          guard internalID != nil,
            appletData.selectedProgram(
              in: document.workspaceDefinition, for: document.localStateURL)?.internalID
              == programID
          else {
            throw WorkspaceSelectionError(message: "The Program or Video Component is unavailable.")
          }
          try setIncluded(value, programID: programID, target: target)
        } catch { reportError(error) }
      })
  }
}

#if DEBUG
  #Preview("Video Layer Membership") {
    @Previewable @State var service = WorkspaceSidebarPreviewFixtures.makeUIState()
    Form {
      VideoComponentProgramLayers(
        document: service, appletData: WorkspaceAppletData(), componentID: 4)
    }
    .formStyle(.grouped)
    .frame(width: 320, height: 240)
    .onAppear {
      var program = Ldtx_Workspace_V4_ProgramDefinition()
      program.internalID = 100
      program.displayName = "Studio"
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [program]
      }
      service.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[100] = .with {
          $0.videoLayerInternalIds = [4]
        }
      }
    }
  }
#endif
