// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXRichText
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import SwiftUI

public struct WorkspaceInspectorContainer: View {
  @Environment(\.undoManager) private var undoManager
  @Environment(\.workspaceReportError) private var reportError
  private var workspaceURL: URL? { stateService.localStateURL }
  let deviceRegistry: any WorkspaceDeviceRegistry
  @Bindable var appletData: WorkspaceAppletData
  @Bindable var stateService: WorkspaceDocument
  private let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  private let variableStore: () -> [LDTXVariableKey: String]?
  private let runtimeWorkspace: () -> WorkspaceV4Bundle?
  private let runInference: () -> Void
  private weak var document: (any WorkspaceDocumentContext)?

  public init(
    deviceRegistry: any WorkspaceDeviceRegistry,
    stateService: WorkspaceDocument, appletData: WorkspaceAppletData,
    document: (any WorkspaceDocumentContext)? = nil,
    variableStore: @escaping () -> [LDTXVariableKey: String]? = { nil },
    runtimeWorkspace: @escaping () -> WorkspaceV4Bundle? = { nil },
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)? = { nil },
    runInference: @escaping () -> Void = {}
  ) {
    self.variableStore = variableStore
    self.runInference = runInference
    self.document = document
    self.runtimeWorkspace = runtimeWorkspace
    self.runtimeActions = runtimeActions
    self.deviceRegistry = deviceRegistry
    self._appletData = Bindable(wrappedValue: appletData)
    self._stateService = Bindable(wrappedValue: stateService)
  }

  public var body: some View {
    if let selector = stateService.inspectorSelector {
      inspector(for: selector)
        .id(Self.identity(of: selector))
    } else {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text("Inspector")
            .font(.headline)
          Text("Select an item in the Sidebar to view and edit its settings.")
          Text(
            "Select Canvas to configure frame rate and bit rate, or Output to configure recording and streaming. Programs are switched and edited above the preview."
          )
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
  }

  /// The view identity of the Inspector shown for `selector`.
  ///
  /// Most Inspectors keep per-item view state, so selecting another item
  /// recreates them. Audio Input Device Inspectors reset their per-item state
  /// themselves, so switching between devices keeps the Form and only updates
  /// its values, which keeps sidebar selection responsive.
  static func identity(of selector: WorkspaceInspectorSelector) -> WorkspaceInspectorSelector {
    switch selector.kind {
    case .audioInputDevice:
      WorkspaceInspectorSelector(kind: selector.kind)
    default:
      selector
    }
  }

  @ViewBuilder
  private func inspector(for selector: WorkspaceInspectorSelector) -> some View {
    switch selector.kind {
    case .invalid:
      emptyInspector
    case .variableStore:
      LDTXVariableStoreInspector(store: variableStore)
    case .workspaceCanvas:
      WorkspaceCanvasInspector(stateService: stateService)
    case .workspaceOutput:
      if let externalID = stateService.externalID.flatMap(UUID.init(uuidString:)) {
        WorkspaceOutputInspector(
          outputSettings: stateService.editingBinding(\.outputSettings, undoManager: undoManager),
          externalID: externalID,
          isOutputActive: stateService.isOutputActive, appletData: appletData,
          reportError: reportError,
          twitchBroadcast: stateService.twitchEnhancedBroadcasting)
      } else {
        unavailablePreviewInspector
      }
    case .audioInputDevice:
      if let internalID = selector.internalID {
        AudioInputDeviceInspector(
          document: document, stateService: stateService, internalID: internalID,
          deviceRegistry: deviceRegistry,
          appletData: appletData, runtimeActions: runtimeActions)
      } else {
        emptyInspector
      }
    case .vfxVideoComponent:
      if let internalID = selector.internalID {
        VfxVideoComponentInspector(
          stateService: stateService, internalID: internalID,
          deviceRegistry: deviceRegistry, appletData: appletData, runtimeActions: runtimeActions)
      } else {
        emptyInspector
      }
    case .solidColorFillVideoComponent:
      if let internalID = selector.internalID {
        SolidColorFillVideoComponentInspector(
          stateService: stateService,
          appletData: appletData,
          videoComponentID: internalID)
      } else {
        emptyInspector
      }
    case .linearGradientFillVideoComponent:
      if let internalID = selector.internalID {
        LinearGradientFillVideoComponentInspector(
          stateService: stateService,
          appletData: appletData,
          videoComponentID: internalID)
      } else {
        emptyInspector
      }
    case .radialGradientFillVideoComponent:
      if let internalID = selector.internalID {
        RadialGradientFillVideoComponentInspector(
          stateService: stateService,
          appletData: appletData,
          videoComponentID: internalID)
      } else {
        emptyInspector
      }
    case .conicGradientFillVideoComponent:
      if let internalID = selector.internalID {
        ConicGradientFillVideoComponentInspector(
          stateService: stateService,
          appletData: appletData,
          videoComponentID: internalID)
      } else {
        emptyInspector
      }
    case .dynamicTextVideoComponent:
      if let internalID = selector.internalID {
        DynamicTextInspector(
          stateService: stateService, appletData: appletData, internalID: internalID)
      } else {
        emptyInspector
      }
    case .clockVideoComponent:
      if let internalID = selector.internalID {
        ClockInspector(
          stateService: stateService, appletData: appletData, internalID: internalID)
      } else {
        emptyInspector
      }
    case .webWidgetVideoComponent:
      if let internalID = selector.internalID {
        WebWidgetInspector(
          stateService: stateService, appletData: appletData, internalID: internalID,
          runtimeActions: runtimeActions)
      } else {
        emptyInspector
      }
    case .testPatternVideoComponent:
      if let internalID = selector.internalID {
        TestPatternInspector(
          stateService: stateService, appletData: appletData, internalID: internalID)
      } else {
        emptyInspector
      }
    case .imageVideoComponent:
      if let internalID = selector.internalID {
        ImageInspector(
          stateService: stateService, appletData: appletData, internalID: internalID)
      } else {
        emptyInspector
      }
    case .ocrVision:
      if let internalID = selector.internalID,
        let vision = $stateService.ocrVision(internalID: internalID, undoManager: undoManager)
      {
        OcrVisionInspector(
          stateService: stateService, vision: vision,
          canRun: { runtimeActions()?.canRunOCR(visionInternalID: internalID) ?? false },
          run: { runtimeActions()?.runOCR(visionInternalID: internalID) })
      } else {
        emptyInspector
      }
    case .ldtxSceneDetectorVision:
      if let internalID = selector.internalID,
        let vision = $stateService.ldtxSceneDetectorVision(
          internalID: internalID, undoManager: undoManager)
      {
        LdtxSceneDetectorVisionInspector(
          videoComponents: stateService.workspaceDefinition.videoComponents,
          inputSize: vision.wrappedValue.videoComponentInternalIDIfPresent.flatMap { inputID in
            stateService.workspaceDefinition.videoComponents.first { $0.internalID == inputID }?
              .renderingSize
          },
          vision: vision,
          modelURL: Binding(
            get: { vision.wrappedValue.modelInternalID.flatMap { stateService.visionModels[$0] } },
            set: { stateService.setVisionModelURL($0, for: internalID, undoManager: undoManager) }),
          persistedModelURL: vision.wrappedValue.modelInternalID.flatMap {
            runtimeWorkspace()?.visionModels[$0]
          },
          inferenceResult: stateService.visionResults[internalID],
          inferenceFailure: stateService.visionFailureMessages[internalID],
          modelPreparationGeneration: stateService.modelPreparationGeneration,
          canRunInference: {
            stateService.canRunInference(
              document: document, workspace: runtimeWorkspace(),
              hasRuntimeActions: runtimeActions() != nil)
          },
          runInference: runInference,
          readModelInformation: { url in
            guard let actions = runtimeActions() else { throw CancellationError() }
            return try await actions.readVisionModelInformation(at: url)
          }
        )
        .environment(\.outputActive, stateService.isOutputActive)
      } else {
        emptyInspector
      }
    case .liveTranscriptionVision:
      if let internalID = selector.internalID,
        let vision = $stateService.liveTranscriptionVision(
          internalID: internalID, undoManager: undoManager)
      {
        LiveTranscriptionVisionInspector(stateService: stateService, vision: vision)
      } else {
        emptyInspector
      }
    }
  }

  private var emptyInspector: some View {
    Text("Select a Workspace item to inspect it.")
      .foregroundStyle(.secondary)
  }

  private var unavailablePreviewInspector: some View {
    Text("This Inspector requires a Workspace URL.")
      .foregroundStyle(.secondary)
  }

}

#if DEBUG
  #Preview("Workspace Inspector — Sidebar") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .init(kind: .solidColorFillVideoComponent, internalID: 4))

    HStack(spacing: 0) {
      WorkspaceSidebar(
        stateService: stateService, deviceRegistry: PreviewDeviceRegistry(),
        appletData: WorkspaceAppletData()
      )
      .frame(width: 230)

      Divider()

      WorkspaceInspectorContainer(
        deviceRegistry: PreviewDeviceRegistry(), stateService: stateService,
        appletData: WorkspaceAppletData()
      )
      .padding(16)
      .frame(width: 260)
      .frame(maxHeight: .infinity, alignment: .topLeading)
      .background(Color(nsColor: .windowBackgroundColor))
    }
    .frame(minWidth: 520, minHeight: 640)
  }
#endif
