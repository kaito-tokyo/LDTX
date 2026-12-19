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
  static func identity(of selector: WorkspaceInspectorSelector) -> Identity {
    switch selector {
    case .audioInputDevice: .audioInputDevice
    default: .selector(selector)
    }
  }

  enum Identity: Hashable {
    /// Every Audio Input Device Inspector, which keeps its Form across devices.
    case audioInputDevice
    case selector(WorkspaceInspectorSelector)
  }

  @ViewBuilder
  private func inspector(for selector: WorkspaceInspectorSelector) -> some View {
    switch selector {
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
        missingExternalIDInspector
      }
    case .audioInputDevice(let internalID):
      AudioInputDeviceInspector(
        document: document, stateService: stateService, internalID: internalID,
        deviceRegistry: deviceRegistry,
        appletData: appletData, runtimeActions: runtimeActions)
    case .vfxVideoComponent(let internalID):
      VfxVideoComponentInspector(
        stateService: stateService, internalID: internalID,
        deviceRegistry: deviceRegistry, appletData: appletData, runtimeActions: runtimeActions)
    case .solidColorFillVideoComponent(let internalID):
      SolidColorFillVideoComponentInspector(
        stateService: stateService,
        appletData: appletData,
        internalID: internalID)
    case .linearGradientFillVideoComponent(let internalID):
      LinearGradientFillVideoComponentInspector(
        stateService: stateService,
        appletData: appletData,
        internalID: internalID)
    case .radialGradientFillVideoComponent(let internalID):
      RadialGradientFillVideoComponentInspector(
        stateService: stateService,
        appletData: appletData,
        internalID: internalID)
    case .conicGradientFillVideoComponent(let internalID):
      ConicGradientFillVideoComponentInspector(
        stateService: stateService,
        appletData: appletData,
        internalID: internalID)
    case .dynamicTextVideoComponent(let internalID):
      DynamicTextInspector(
        stateService: stateService, appletData: appletData, internalID: internalID)
    case .clockVideoComponent(let internalID):
      ClockInspector(
        stateService: stateService, appletData: appletData, internalID: internalID)
    case .webWidgetVideoComponent(let internalID):
      WebWidgetInspector(
        stateService: stateService, appletData: appletData, internalID: internalID,
        runtimeActions: runtimeActions)
    case .testPatternVideoComponent(let internalID):
      TestPatternInspector(
        stateService: stateService, appletData: appletData, internalID: internalID)
    case .imageVideoComponent(let internalID):
      ImageInspector(
        stateService: stateService, appletData: appletData, internalID: internalID)
    case .ocrVision(let internalID):
      if let vision = $stateService.ocrVision(internalID: internalID, undoManager: undoManager) {
        OcrVisionInspector(
          stateService: stateService, vision: vision,
          canRun: { runtimeActions()?.canRunOCR(visionInternalID: internalID) ?? false },
          run: { runtimeActions()?.runOCR(visionInternalID: internalID) })
      } else {
        emptyInspector
      }
    case .ldtxSceneDetectorVision(let internalID):
      if let vision = $stateService.ldtxSceneDetectorVision(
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
          },
          deleteButton: WorkspaceResourceDeleteButton(
            stateService: stateService, kind: .vision, id: internalID)
        )
        .environment(\.outputActive, stateService.isOutputActive)
      } else {
        emptyInspector
      }
    case .liveTranscriptionVision(let internalID):
      if let vision = $stateService.liveTranscriptionVision(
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

  /// Output settings are stored under the Workspace's external ID, which is missing or invalid.
  private var missingExternalIDInspector: some View {
    Text("Output settings are unavailable because this Workspace has no valid identifier.")
      .foregroundStyle(.secondary)
  }

}

#if DEBUG
  #Preview("Workspace Inspector — Sidebar") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .solidColorFillVideoComponent(4))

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
