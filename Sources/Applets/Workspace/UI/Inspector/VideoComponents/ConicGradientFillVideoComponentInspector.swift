// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import SwiftUI

struct ConicGradientFillVideoComponentInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  private var component: Ldtx_Workspace_V4_FillConicGradientComponent? {
    stateService.videoComponent(internalID)
  }

  private var centerX: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.centerX ?? .init() }
      ?? .with {
        $0.set(num: 1, den: 2)
      }
  }

  private var centerY: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.centerY ?? .init() }
      ?? .with {
        $0.set(num: 1, den: 2)
      }
  }

  private var startAngleRadians: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.startAngleRadians ?? .init() }
      ?? .with {
        $0.set(num: 0, den: 1)
      }
  }

  private var startColor: Color {
    component.flatMap { ($0.startExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .black
  }

  private var endColor: Color {
    component.flatMap { ($0.endExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .white
  }

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          stateService: stateService, appletData: appletData, componentID: internalID)
        Section("Conic Gradient Fill") {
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
          LabeledContent("Center X") {
            WorkspaceEditSlider(
              value: componentBinding(\.centerX, initial: centerX, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("Center Y") {
            WorkspaceEditSlider(
              value: componentBinding(\.centerY, initial: centerY, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("Start Angle") {
            WorkspaceEditSlider(
              value: componentBinding(
                \.startAngleRadians, initial: startAngleRadians, undoManager: undoManager
              ).sliderValue(denominator: 1_000_000), in: 0...(Double.pi * 2))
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
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_FillConicGradientComponent, Value?>,
    initial: Value, undoManager: UndoManager?
  ) -> Binding<Value> {
    stateService.videoComponentBinding(internalID, keyPath, fallback: nil, undoManager: undoManager)
      .defaulting(to: initial)
  }

  func colorBinding(
    _ keyPath: WritableKeyPath<
      Ldtx_Workspace_V4_FillConicGradientComponent, Ldtx_Workspace_V4_Color?
    >, initial: Color,
    undoManager: UndoManager?
  ) -> Binding<Color> {
    stateService.videoComponentColorBinding(
      internalID, keyPath, fallback: initial, undoManager: undoManager)
  }

  private var gradient: AngularGradient {
    AngularGradient(
      colors: [startColor, endColor],
      center: UnitPoint(
        x: centerX.double,
        y: centerY.double),
      startAngle: .radians(startAngleRadians.double),
      endAngle: .radians(
        startAngleRadians.double + 2 * .pi))
  }
}

#if DEBUG
  #Preview("Default") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .conicGradientFillVideoComponent(7))
    ConicGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 7
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Output Active") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .conicGradientFillVideoComponent(7),
      isOutputActive: true)
    ConicGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 7
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }
#endif
