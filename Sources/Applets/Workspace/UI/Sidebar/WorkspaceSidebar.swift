// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletInterface
import SwiftUI

public struct WorkspaceSidebar: View {
  @Environment(\.undoManager) private var undoManager
  @Bindable var stateService: WorkspaceDocument
  private let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  private let deviceRegistry: any WorkspaceDeviceRegistry
  private let appletData: WorkspaceAppletData
  private weak var document: (any WorkspaceDocumentContext)?
  @State private var addSheet: WorkspaceAddSheet?
  @State private var draft = WorkspaceAddDraft()
  @State private var additionFailure: String?

  public init(
    stateService: WorkspaceDocument, deviceRegistry: any WorkspaceDeviceRegistry,
    appletData: WorkspaceAppletData,
    document: (any WorkspaceDocumentContext)? = nil,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)? = { nil }
  ) {
    self.document = document
    self.runtimeActions = runtimeActions
    self.deviceRegistry = deviceRegistry
    self.appletData = appletData
    self._stateService = Bindable(wrappedValue: stateService)
  }

  /// The rows of one sidebar section, keyed by checked internal IDs. A resource without an
  /// internal ID is a bug: it is reported and not shown.
  static func rows<Value>(
    _ values: [Value], kind: StaticString, internalID: (Value) -> Int64?,
    reportMissingID: ((_ index: Int) -> Void)? = nil
  ) -> [IdentifiedResource<Value>] {
    IdentifiedResource.list(
      values, internalID: internalID,
      reportMissingID: reportMissingID ?? { reportMissingInternalID(kind: kind, at: $0) })
  }

  // NavigationSplitView keeps List selection bindings after the window closes; capturing the
  // Document weakly keeps them from retaining it.
  private var inspectorSelection: Binding<WorkspaceInspectorSelector?> {
    Binding(
      get: { [weak stateService] in stateService?.inspectorSelector },
      set: { [weak stateService] in stateService?.inspectorSelector = $0 })
  }

  public var body: some View {
    let inputDevices = Self.rows(
      stateService.workspaceDefinition.audioDevices, kind: "Audio Input Device",
      internalID: \.internalID)
    let videoComponents = Self.rows(
      stateService.workspaceDefinition.videoComponents, kind: "Video Component",
      internalID: \.internalID)
    let visions = Self.rows(
      stateService.workspaceDefinition.visions, kind: "Vision", internalID: \.internalID)

    VStack {
      List(selection: inspectorSelection) {
        Section {
          Label("Canvas", systemImage: "rectangle.on.rectangle")
            .tag(WorkspaceInspectorSelector(kind: .workspaceCanvas))
          Label("Output", systemImage: "dot.radiowaves.left.and.right")
            .tag(WorkspaceInspectorSelector(kind: .workspaceOutput))
          Label("Variables", systemImage: "list.bullet.rectangle")
            .tag(WorkspaceInspectorSelector(kind: .variableStore))
        } header: {
          Text("WORKSPACE")
        }

        Section {
          ForEach(inputDevices) { row in
            Label(row.definition.displayName ?? "(invalid)", systemImage: "waveform")
              .tag(WorkspaceInspectorSelector(kind: .audioInputDevice, internalID: row.id))
          }

          Button {
            beginAdding(.device)
          } label: {
            Label("Add audio device...", systemImage: "plus")
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .disabled(!canAddResource)
        } header: {
          Text("AUDIO DEVICES")
        }

        Section {
          ForEach(videoComponents) { row in
            switch row.definition.videoComponent {
            case .vfxSource(let source):
              Label(source.displayName ?? "(invalid)", systemImage: "play.rectangle")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .vfxVideoComponent, internalID: row.id))
            case .solidColorFill(let fill):
              Label(fill.displayName ?? "(invalid)", systemImage: "paintpalette")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .solidColorFillVideoComponent, internalID: row.id))
            case .linearGradientFill(let fill):
              Label(fill.displayName ?? "(invalid)", systemImage: "paintpalette")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .linearGradientFillVideoComponent, internalID: row.id))
            case .radialGradientFill(let fill):
              Label(fill.displayName ?? "(invalid)", systemImage: "paintpalette")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .radialGradientFillVideoComponent, internalID: row.id))
            case .conicGradientFill(let fill):
              Label(fill.displayName ?? "(invalid)", systemImage: "paintpalette")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .conicGradientFillVideoComponent, internalID: row.id))
            case .clock(let clock):
              Label(clock.displayName ?? "(invalid)", systemImage: "clock")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .clockVideoComponent, internalID: row.id))
            case .dynamicText(let text):
              Label(text.displayName ?? "(invalid)", systemImage: "text.badge.plus")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .dynamicTextVideoComponent, internalID: row.id))
            case .testPattern(let testPattern):
              Label(testPattern.displayName ?? "(invalid)", systemImage: "testtube.2")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .testPatternVideoComponent, internalID: row.id))
            case .webWidget(let widget):
              Label(widget.displayName ?? "(invalid)", systemImage: "globe")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .webWidgetVideoComponent, internalID: row.id))
            case .image(let image):
              Label(image.displayName ?? "(invalid)", systemImage: "photo")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .imageVideoComponent, internalID: row.id))
            case nil:
              Label("(invalid)", systemImage: "questionmark.square.dashed")
            }
          }

          Button {
            beginAdding(.videoComponent)
          } label: {
            Label("Add video component...", systemImage: "plus")
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .disabled(!canAddResource)
        } header: {
          Text("VIDEO COMPONENTS")
        }

        Section {
          ForEach(visions) { row in
            switch row.definition.vision {
            case .ocrVision(let ocrVision):
              Label(ocrVision.displayName ?? "(invalid)", systemImage: "eye")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .ocrVision, internalID: row.id))
            case .ldtxSceneDetectorVision(let classifierVision):
              Label(classifierVision.displayName ?? "(invalid)", systemImage: "eye")
                .tag(
                  WorkspaceInspectorSelector(
                    kind: .ldtxSceneDetectorVision,
                    internalID: row.id))
            case .liveTranscriptionVision(let transcriptionVision):
              Label(
                transcriptionVision.displayName ?? "(invalid)", systemImage: "captions.bubble"
              )
              .tag(
                WorkspaceInspectorSelector(
                  kind: .liveTranscriptionVision,
                  internalID: row.id))
            case nil:
              Label("(invalid)", systemImage: "questionmark.square.dashed")
            }
          }

          Button {
            beginAdding(.vision)
          } label: {
            Label("Add vision...", systemImage: "plus")
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .disabled(!canAddResource)
        } header: {
          Text("VISIONS")
        }
      }
    }
    .listStyle(.sidebar)
    .sheet(item: $addSheet) { sheet in
      WorkspaceAddResourceSheet(
        sheet: sheet, draft: $draft, devices: deviceOptions,
        videoComponents: stateService.workspaceDefinition.videoComponents,
        audioDevices: stateService.workspaceDefinition.audioDevices,
        validationMessage: document == nil
          ? "The Workspace document is unavailable."
          : additionFailure
            ?? WorkspaceResourceAddition.validationMessage(
              sheet: sheet, draft: draft, devices: deviceOptions, stateService: stateService,
              audioDiscoveryError: deviceRegistry.errorMessage),
        submit: { submitResource(sheet) }, cancel: { addSheet = nil },
        refresh: {
          deviceRegistry.refresh()
        }, deviceDiscoveryMessage: deviceRegistry.errorMessage)
    }
  }

  private var deviceOptions: [WorkspaceAddDeviceOption] {
    deviceRegistry.audioInputDevices.map {
      .init(id: .coreAudioDevice(uid: $0.id), name: $0.name)
    }
      + deviceRegistry.cameras.map {
        .init(
          id: .avCaptureDevice(uniqueID: $0.id), name: $0.name,
          width: UInt32(exactly: $0.width) ?? 0, height: UInt32(exactly: $0.height) ?? 0)
      }
  }

  var canAddResource: Bool { document != nil && !stateService.isOutputActive }

  private func beginAdding(_ sheet: WorkspaceAddSheet) {
    guard canAddResource else { return }
    if sheet == .device || sheet == .videoComponent { deviceRegistry.refresh() }
    additionFailure = nil
    draft = WorkspaceAddDraft()
    if sheet == .videoComponent { draft.name = draft.componentKind.rawValue }
    if sheet == .vision { draft.name = "OCR Vision" }
    addSheet = sheet
  }

  private func submitResource(_ sheet: WorkspaceAddSheet) {
    do {
      try addResource(sheet, draft: draft)
      addSheet = nil
    } catch {
      additionFailure = error.localizedDescription
    }
  }

  func addResource(_ sheet: WorkspaceAddSheet, draft: WorkspaceAddDraft) throws {
    guard document != nil else {
      throw WorkspaceSelectionError(message: "The Workspace document is unavailable.")
    }
    let selectsCamera = sheet == .videoComponent && draft.componentKind == .vfxSource
    if sheet == .device || selectsCamera {
      deviceRegistry.refresh(reportErrors: false)
      if sheet == .device, let error = deviceRegistry.error { throw error }
    }
    let id = try WorkspaceResourceAddition.add(
      sheet: sheet, draft: draft, devices: deviceOptions, stateService: stateService,
      undoManager: undoManager,
      audioDiscoveryError: deviceRegistry.errorMessage)
    if sheet == .device || selectsCamera {
      appletData.setPhysicalDeviceID(draft.physicalDeviceID, for: id)
      try runtimeActions()?.updateDeviceAssignments(
        availableCameraIDs: Set(deviceRegistry.cameras.map(\.id)))
    }
  }

}

#if DEBUG
  #Preview("Workspace Sidebar") {
    @Previewable @State var stateService = WorkspaceSidebarPreviewFixtures.makeUIState()
    WorkspaceSidebar(
      stateService: stateService, deviceRegistry: PreviewDeviceRegistry(),
      appletData: WorkspaceAppletData()
    )
    .frame(width: 260, height: 640)
  }
#endif
