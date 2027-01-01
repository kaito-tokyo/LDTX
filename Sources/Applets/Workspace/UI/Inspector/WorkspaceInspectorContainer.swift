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
  private var workspaceURL: URL? { document.localStateURL }
  let deviceRegistry: any WorkspaceDeviceRegistry
  @Bindable var appletData: WorkspaceAppletData
  @Bindable var document: WorkspaceDocument
  @FocusState private var outputStatusKeyFocused: Bool
  @AccessibilityFocusState private var outputStatusFocused: Bool
  private let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  private let variableStore: () -> [LDTXVariableKey: String]?
  private let runtimeWorkspace: () -> WorkspaceV4Bundle?
  private let runInference: () -> Void
  private weak var documentContext: (any WorkspaceDocumentContext)?

  public init(
    deviceRegistry: any WorkspaceDeviceRegistry,
    document: WorkspaceDocument, appletData: WorkspaceAppletData,
    documentContext: (any WorkspaceDocumentContext)? = nil,
    variableStore: @escaping () -> [LDTXVariableKey: String]? = { nil },
    runtimeWorkspace: @escaping () -> WorkspaceV4Bundle? = { nil },
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)? = { nil },
    runInference: @escaping () -> Void = {}
  ) {
    self.variableStore = variableStore
    self.runInference = runInference
    self.documentContext = documentContext
    self.runtimeWorkspace = runtimeWorkspace
    self.runtimeActions = runtimeActions
    self.deviceRegistry = deviceRegistry
    self._appletData = Bindable(wrappedValue: appletData)
    self._document = Bindable(wrappedValue: document)
  }

  public var body: some View {
    if let selector = document.inspectorSelector {
      inspector(for: selector)
        .id(Self.identity(of: selector))
    } else {
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          Text("Inspector")
            .font(.headline)
          Text("Select an item in the Sidebar to view and edit its settings.")
          Text(
            "Select Canvas to configure frame rate, or Output to configure recording, streaming and bit rates. Use the Program buttons to switch Programs and Edit Programs to manage them."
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
      WorkspaceCanvasInspector(document: document)
    case .workspaceOutput:
      VStack(spacing: 0) {
        // Keep status readable while the configuration controls are locked.
        let status = document.outputStatusDescription
        Text(status)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(12)
          .accessibilityLabel("Output Status")
          .accessibilityValue(status)
          .accessibilityIdentifier("output.status")
          // VoiceOver can cache the previous static text even after AXValue changes.
          // Refresh only that text, keeping the focus and request handlers outside it.
          .id(status)
          .focusable()
          .focused($outputStatusKeyFocused)
          .accessibilityFocused($outputStatusFocused)
          .task(id: document.requestsOutputStatus) {
            guard document.requestsOutputStatus else { return }
            // Let the menu return focus to the Workspace and the new inspector
            // join the accessibility tree before requesting focus.
            await Task.yield()
            guard !Task.isCancelled, document.requestsOutputStatus, !document.isClosed else {
              return
            }
            document.requestsOutputStatus = false
            if outputStatusKeyFocused || outputStatusFocused {
              var reading = AttributedString(document.outputStatusDescription)
              reading.accessibilitySpeechAnnouncementPriority = .high
              AccessibilityNotification.Announcement(reading).post()
            }
            outputStatusKeyFocused = true
            outputStatusFocused = true
          }
        Divider()
        if let externalID = document.externalID.flatMap(UUID.init(uuidString:)) {
          WorkspaceOutputInspector(
            outputSettings: document.editingBinding(\.outputSettings, undoManager: undoManager),
            canvasConfiguration: document.editingBinding(
              \.definition.canvasConfiguration, undoManager: undoManager
            ).defaulting(to: .init()),
            externalID: externalID,
            isOutputActive: document.isOutputActive, appletData: appletData,
            reportError: reportError,
            twitchBroadcast: document.twitchEnhancedBroadcasting)
        } else {
          missingExternalIDInspector
        }
      }
    case .audioInputDevice(let internalID):
      AudioInputDeviceInspector(
        documentContext: documentContext, document: document, internalID: internalID,
        deviceRegistry: deviceRegistry,
        appletData: appletData, runtimeActions: runtimeActions)
    case .vfxVideoComponent(let internalID):
      VfxVideoComponentInspector(
        document: document, internalID: internalID,
        deviceRegistry: deviceRegistry, appletData: appletData, runtimeActions: runtimeActions)
    case .solidColorFillVideoComponent(let internalID):
      SolidColorFillVideoComponentInspector(
        document: document,
        appletData: appletData,
        internalID: internalID)
    case .linearGradientFillVideoComponent(let internalID):
      LinearGradientFillVideoComponentInspector(
        document: document,
        appletData: appletData,
        internalID: internalID)
    case .radialGradientFillVideoComponent(let internalID):
      RadialGradientFillVideoComponentInspector(
        document: document,
        appletData: appletData,
        internalID: internalID)
    case .conicGradientFillVideoComponent(let internalID):
      ConicGradientFillVideoComponentInspector(
        document: document,
        appletData: appletData,
        internalID: internalID)
    case .dynamicTextVideoComponent(let internalID):
      DynamicTextInspector(
        document: document, appletData: appletData, internalID: internalID)
    case .clockVideoComponent(let internalID):
      ClockInspector(
        document: document, appletData: appletData, internalID: internalID)
    case .screenCaptureVideoComponent(let internalID):
      ScreenCaptureVideoInspector(
        document: document, appletData: appletData, internalID: internalID,
        runtimeActions: runtimeActions
      )
      .id(internalID)
    case .webWidgetVideoComponent(let internalID):
      WebWidgetInspector(
        document: document, appletData: appletData, internalID: internalID,
        runtimeActions: runtimeActions)
    case .testPatternVideoComponent(let internalID):
      TestPatternInspector(
        document: document, appletData: appletData, internalID: internalID)
    case .imageVideoComponent(let internalID):
      ImageInspector(
        document: document, appletData: appletData, internalID: internalID)
    case .ocrVision(let internalID):
      if let vision = $document.ocrVision(internalID: internalID, undoManager: undoManager) {
        OcrVisionInspector(
          document: document, vision: vision,
          canRun: { runtimeActions()?.canRunOCR(visionInternalID: internalID) ?? false },
          run: { runtimeActions()?.runOCR(visionInternalID: internalID) })
      } else {
        emptyInspector
      }
    case .ldtxSceneDetectorVision(let internalID):
      if let vision = $document.ldtxSceneDetectorVision(
        internalID: internalID, undoManager: undoManager)
      {
        LdtxSceneDetectorVisionInspector(
          videoComponents: document.workspaceDefinition.videoComponents,
          inputSize: vision.wrappedValue.videoComponentInternalIDIfPresent.flatMap { inputID in
            document.workspaceDefinition.videoComponents.first { $0.internalID == inputID }?
              .renderingSize
          },
          vision: vision,
          modelURL: Binding(
            get: { vision.wrappedValue.modelInternalID.flatMap { document.visionModels[$0] } },
            set: { document.setVisionModelURL($0, for: internalID, undoManager: undoManager) }),
          persistedModelURL: vision.wrappedValue.modelInternalID.flatMap {
            runtimeWorkspace()?.visionModels[$0]
          },
          inferenceResult: document.visionResults[internalID],
          inferenceFailure: document.visionFailureMessages[internalID],
          modelPreparationGeneration: document.modelPreparationGeneration,
          canRunInference: {
            document.canRunInference(
              documentContext: documentContext, workspace: runtimeWorkspace(),
              hasRuntimeActions: runtimeActions() != nil)
          },
          runInference: runInference,
          readModelInformation: { url in
            guard let actions = runtimeActions() else { throw CancellationError() }
            return try await actions.readVisionModelInformation(at: url)
          },
          deleteButton: WorkspaceResourceDeleteButton(
            document: document, kind: .vision, id: internalID)
        )
        .environment(\.outputActive, document.isOutputActive)
      } else {
        emptyInspector
      }
    case .liveTranscriptionVision(let internalID):
      if let vision = $document.liveTranscriptionVision(
        internalID: internalID, undoManager: undoManager)
      {
        LiveTranscriptionVisionInspector(document: document, vision: vision)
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
    @Previewable @State var document = WorkspaceSidebarPreviewFixtures.makeUIState(
      inspectorSelector: .solidColorFillVideoComponent(4))

    HStack(spacing: 0) {
      WorkspaceSidebar(
        document: document, deviceRegistry: PreviewDeviceRegistry(),
        appletData: WorkspaceAppletData()
      )
      .frame(width: 230)

      Divider()

      WorkspaceInspectorContainer(
        deviceRegistry: PreviewDeviceRegistry(), document: document,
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
