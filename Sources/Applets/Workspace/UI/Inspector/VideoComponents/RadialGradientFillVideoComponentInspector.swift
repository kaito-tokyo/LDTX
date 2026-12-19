// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import SwiftUI

struct RadialGradientFillVideoComponentInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  private var component: Ldtx_Workspace_V4_FillRadialGradientComponent? {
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

  private var innerRadius: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.innerRadius ?? .init() }
      ?? .with {
        $0.set(num: 0, den: 1)
      }
  }

  private var outerRadius: Ldtx_Workspace_V4_Rational32 {
    component.map { $0.outerRadius ?? .init() }
      ?? .with {
        $0.set(num: 18, den: 25)
      }
  }

  private var innerColor: Color {
    component.flatMap { ($0.innerExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .white
  }

  private var outerColor: Color {
    component.flatMap { ($0.outerExtendedSrgbColor ?? .init()).extendedSRGBSwiftUIColor } ?? .black
  }

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          stateService: stateService, appletData: appletData, componentID: internalID)
        Section("Radial Gradient Fill") {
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
          LabeledContent("Inner Radius") {
            WorkspaceEditSlider(
              value: componentBinding(\.innerRadius, initial: innerRadius, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          LabeledContent("Outer Radius") {
            WorkspaceEditSlider(
              value: componentBinding(\.outerRadius, initial: outerRadius, undoManager: undoManager)
                .sliderValue(denominator: 1_000_000), in: 0...1)
          }
          ColorPicker(
            "Inner Color",
            selection: colorBinding(
              \.innerExtendedSrgbColor, initial: innerColor, undoManager: undoManager),
            supportsOpacity: true)
          ColorPicker(
            "Outer Color",
            selection: colorBinding(
              \.outerExtendedSrgbColor, initial: outerColor, undoManager: undoManager),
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
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_FillRadialGradientComponent, Value?>,
    initial: Value, undoManager: UndoManager?
  ) -> Binding<Value> {
    stateService.videoComponentBinding(internalID, keyPath, fallback: nil, undoManager: undoManager)
      .defaulting(to: initial)
  }

  func colorBinding(
    _ keyPath: WritableKeyPath<
      Ldtx_Workspace_V4_FillRadialGradientComponent, Ldtx_Workspace_V4_Color?
    >, initial: Color,
    undoManager: UndoManager?
  ) -> Binding<Color> {
    stateService.videoComponentColorBinding(
      internalID, keyPath, fallback: initial, undoManager: undoManager)
  }

  private var gradient: RadialGradient {
    RadialGradient(
      colors: [innerColor, outerColor],
      center: UnitPoint(
        x: centerX.double,
        y: centerY.double),
      startRadius: CGFloat(innerRadius.double) * 96,
      endRadius: CGFloat(outerRadius.double) * 96)
  }
}

#if DEBUG
  #Preview("Default") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .radialGradientFillVideoComponent(6))
    RadialGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 6
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Output Active") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .radialGradientFillVideoComponent(6),
      isOutputActive: true)
    RadialGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 6
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }

  #Preview("Invalid") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .radialGradientFillVideoComponent(6))
    RadialGradientFillVideoComponentInspector(
      stateService: stateService, appletData: WorkspaceAppletData(), internalID: 404
    )
    .padding(16)
    .frame(width: 480, height: 640, alignment: .topLeading)
    .background(Color(nsColor: .controlBackgroundColor))
  }
#endif
