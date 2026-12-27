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
      Picker("Frame Rate", selection: frameRateBinding) {
        ForEach(Self.supportedFrameRates, id: \.self) { value in
          Text("\(value) fps").tag(value)
        }
        if !Self.supportedFrameRates.contains(frameRate) {
          Text("\(frameRate) fps (Unsupported)").tag(frameRate).disabled(true)
        }
      }
      .pickerStyle(.menu)
      .disabled(document.isOutputActive)
      LabeledContent("Landscape Profile", value: canvas.landscapeProfileID ?? "")
      LabeledContent("Portrait Profile", value: canvas.portraitProfileID ?? "")
      LabeledContent("Landscape Bit Rate") {
        bitRateField(landscapeBitRateBinding)
      }
      LabeledContent("Portrait Bit Rate") {
        bitRateField(portraitBitRateBinding)
      }
      LabeledContent("Default Bit Rates") {
        HStack {
          Button("Reset") { resetBitRates(undoManager: undoManager) }
            .disabled(!hasConfiguredBitRate)
            .help("Return both Canvases to the default bit rate")
            .accessibilityLabel("Reset Bit Rates")
          HelpLink(destination: Self.bitRateGuideURL)
            .help("How to choose a bit rate")
            .accessibilityLabel("Bit Rate Guide")
        }
      }
      Picker("PTS Master VFX Source", selection: ptsMasterBinding) {
        Text("Automatic").tag(Int64?.none)
        ForEach(videoDevices) { device in
          Text(device.definition.displayName ?? "").tag(Optional(device.id))
        }
        if let selected = ptsMasterBinding.wrappedValue,
          !videoDevices.contains(where: { $0.id == selected })
        {
          Text("Unavailable").tag(Optional(selected))
        }
      }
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

  private func bitRateField(_ value: Binding<Int>) -> some View {
    HStack(spacing: 4) {
      TextField("Bits per second", value: value, format: .number)
        .labelsHidden()
        .groupsWorkspaceEdits()
        .multilineTextAlignment(.trailing)
        .frame(width: 90)
      Text("bps").accessibilityHidden(true)
    }
  }

  /// The published `docs/guides/bit-rate.html`. Released versions open it, so it must not move.
  static let bitRateGuideURL = URL(
    string: "https://kaito-tokyo.github.io/LDTX/guides/bit-rate.html")!

  /// Whether either Canvas has a bit rate of its own instead of the default.
  var hasConfiguredBitRate: Bool {
    canvas.landscapeVideoBitRate ?? 0 != 0 || canvas.portraitVideoBitRate ?? 0 != 0
  }

  /// Returns both Canvases to the default bit rate, as one Undo step. The bit rates are left
  /// unset, so the Workspace follows the default rather than keeping a copy of it.
  func resetBitRates(undoManager: UndoManager?) {
    guard hasConfiguredBitRate else { return }
    document.editWorkspace(undoManager: undoManager) { workspace in
      workspace.definition.canvasConfiguration?.landscapeVideoBitRate = nil
      workspace.definition.canvasConfiguration?.portraitVideoBitRate = nil
    }
  }

  private var landscapeBitRateBinding: Binding<Int> {
    bitRateBinding(\.landscapeVideoBitRate, target: .landscape)
  }

  private var portraitBitRateBinding: Binding<Int> {
    bitRateBinding(\.portraitVideoBitRate, target: .portrait)
  }

  private func bitRateBinding(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?>,
    target: WorkspaceCanvasTarget
  ) -> Binding<Int> {
    Binding(
      get: { target.resolvedVideoBitRate(in: canvas) },
      set: { value in
        let rate = UInt32(min(max(value, 100_000), 100_000_000))
        var definition = document.workspaceDefinition
        var configuration = definition.canvasConfiguration ?? .init()
        configuration[keyPath: keyPath] = rate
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
