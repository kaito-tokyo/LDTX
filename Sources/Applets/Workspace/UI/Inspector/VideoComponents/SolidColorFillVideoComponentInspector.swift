// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import SwiftUI

struct SolidColorFillVideoComponentInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  private var component: Ldtx_Workspace_V4_FillSolidColorComponent? {
    stateService.videoComponent(internalID)
  }

  private var color: Color {
    component.flatMap { ($0.extendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor }
      ?? Color(red: 1, green: 0, blue: 1)
  }

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          stateService: stateService, appletData: appletData, componentID: internalID)
        Section("Solid Color Fill") {
          HStack(alignment: .center, spacing: 4) {
            Rectangle()
              .fill(color)
              .aspectRatio(16 / 9, contentMode: .fit)
            Rectangle()
              .fill(color)
              .aspectRatio(9 / 16, contentMode: .fit)
          }
          .aspectRatio(16 / 9 + 9 / 16, contentMode: .fit)

          TextField(
            "Name",
            text: componentBinding(\.displayName, initial: "(invalid)", undoManager: undoManager)
          )
          .groupsWorkspaceEdits()

          ColorPicker(
            "Color",
            selection: colorBinding(\.extendedSrgbColor, initial: color, undoManager: undoManager),
            supportsOpacity: true)
        }
        WorkspaceResourceDeleteButton(
          stateService: stateService, kind: .videoComponent, id: internalID)
      }
      .disabled(stateService.isOutputActive || component == nil)
    }
    .formStyle(.grouped)
  }

  func componentBinding<Value>(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_FillSolidColorComponent, Value?>, initial: Value,
    undoManager: UndoManager?
  ) -> Binding<Value> {
    stateService.videoComponentBinding(internalID, keyPath, fallback: nil, undoManager: undoManager)
      .defaulting(to: initial)
  }

  func colorBinding(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_FillSolidColorComponent, Ldtx_Workspace_V4_Color?>,
    initial: Color,
    undoManager: UndoManager?
  ) -> Binding<Color> {
    stateService.videoComponentColorBinding(
      internalID, keyPath, fallback: initial, undoManager: undoManager)
  }

}

#if DEBUG
  #Preview("Default") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .solidColorFillVideoComponent(4))
    SolidColorFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 4
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Output Active") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .solidColorFillVideoComponent(4),
      isOutputActive: true)
    SolidColorFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 4
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Invalid") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .solidColorFillVideoComponent(4))
    SolidColorFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 404
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }
#endif
