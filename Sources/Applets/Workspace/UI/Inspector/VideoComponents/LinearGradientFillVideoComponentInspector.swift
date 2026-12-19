// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import SwiftUI

struct LinearGradientFillVideoComponentInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  private var component: Ldtx_Workspace_V4_FillLinearGradientComponent? {
    stateService.videoComponent(internalID)
  }

  private var startX: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.startX ?? .init() }
      ?? .with {
        $0.set(num: 0, den: 1)
      }
  }

  private var startY: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.startY ?? .init() }
      ?? .with {
        $0.set(num: 0, den: 1)
      }
  }

  private var endX: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.endX ?? .init() }
      ?? .with {
        $0.set(num: 1, den: 1)
      }
  }

  private var endY: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.endY ?? .init() }
      ?? .with {
        $0.set(num: 1, den: 1)
      }
  }

  private var startColor: Color {
    component.flatMap { ($0.startExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .black
  }

  private var endColor: Color {
    component.flatMap { ($0.endExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .black
  }

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          stateService: stateService, appletData: appletData, componentID: internalID)
        Section("Linear Gradient Fill") {
          HStack(alignment: .center, spacing: 4) {
            Rectangle()
              .fill(gradient)
              .aspectRatio(16 / 9, contentMode: .fit)
            Rectangle()
              .fill(gradient)
              .aspectRatio(9 / 16, contentMode: .fit)
          }
          .aspectRatio(16 / 9 + 9 / 16, contentMode: .fit)

          TextField(
            "Name",
            text: componentBinding(
              \.displayName, initial: component == nil ? "(invalid)" : "", undoManager: undoManager)
          )
          .groupsWorkspaceEdits()
          LabeledContent("Start X") {
            WorkspaceEditSlider(
              value: componentBinding(\.startX, initial: startX, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("Start Y") {
            WorkspaceEditSlider(
              value: componentBinding(\.startY, initial: startY, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("End X") {
            WorkspaceEditSlider(
              value: componentBinding(\.endX, initial: endX, undoManager: undoManager).sliderValue(
                denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("End Y") {
            WorkspaceEditSlider(
              value: componentBinding(\.endY, initial: endY, undoManager: undoManager).sliderValue(
                denominator: 1_000_000), in: 0...1)
          }
          ColorPicker(
            "Start Color",
            selection: colorBinding(
              \.startExtendedSrgbColor, initial: startColor, undoManager: undoManager),
            supportsOpacity: true)
          ColorPicker(
            "End Color",
            selection: colorBinding(
              \.endExtendedSrgbColor, initial: endColor, undoManager: undoManager),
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
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_FillLinearGradientComponent, Value?>,
    initial: Value, undoManager: UndoManager?
  ) -> Binding<Value> {
    stateService.videoComponentBinding(internalID, keyPath, fallback: nil, undoManager: undoManager)
      .defaulting(to: initial)
  }

  func colorBinding(
    _ keyPath: WritableKeyPath<
      Ldtx_Workspace_V4_FillLinearGradientComponent, Ldtx_Workspace_V4_Color?
    >, initial: Color,
    undoManager: UndoManager?
  ) -> Binding<Color> {
    stateService.videoComponentColorBinding(
      internalID, keyPath, fallback: initial, undoManager: undoManager)
  }

  private var gradient: LinearGradient {
    LinearGradient(
      colors: [startColor, endColor],
      startPoint: UnitPoint(
        x: startX.double,
        y: startY.double),
      endPoint: UnitPoint(
        x: endX.double,
        y: endY.double))
  }
}

#if DEBUG
  #Preview("Default") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .linearGradientFillVideoComponent(5))
    LinearGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 5
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Output Active") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .linearGradientFillVideoComponent(5),
      isOutputActive: true)
    LinearGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 5
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Invalid") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .linearGradientFillVideoComponent(5))
    LinearGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 404
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }
#endif
