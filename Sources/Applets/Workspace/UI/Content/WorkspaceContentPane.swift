// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import Observation
import SwiftUI

public struct WorkspaceContentPane: View {
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let peakMeter: any ProgramAudioPeakMeterPresenting
  let reportError: (Error) -> Void
  let pairedPreview: ProgramCanvasPairedPreview
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  @State var layout = WorkspaceContentLayout()
  @State private var landscapeEditor: VideoLayersEditorState
  @State private var portraitEditor: VideoLayersEditorState

  public init(
    stateService: WorkspaceDocument, appletData: WorkspaceAppletData,
    peakMeter: any ProgramAudioPeakMeterPresenting, reportError: @escaping (Error) -> Void,
    pairedPreview: ProgramCanvasPairedPreview,
    layerMeasurer: (any VideoLayerMeasuring)? = nil,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)? = { nil }
  ) {
    self.stateService = stateService
    self.appletData = appletData
    self.peakMeter = peakMeter
    self.reportError = reportError
    self.pairedPreview = pairedPreview
    self.runtimeActions = runtimeActions
    _landscapeEditor = State(
      initialValue: VideoLayersEditorState(
        stateService: stateService, appletData: appletData, target: .landscape,
        layerMeasurer: layerMeasurer))
    _portraitEditor = State(
      initialValue: VideoLayersEditorState(
        stateService: stateService, appletData: appletData, target: .portrait,
        layerMeasurer: layerMeasurer))
  }

  public var body: some View {
    GeometryReader { geometry in
      let minimum = WorkspaceContentLayout.minimumPreviewHeight
      let maximum = max(minimum, geometry.size.height - 1)
      let height = min(max(minimum, layout.previewHeight), maximum)
      VStack(spacing: 0) {
        pairedPreview.content { regions in
          switch layout.selectedEditor {
          case .audio: EmptyView()
          case .landscape:
            VideoLayerFrameOverlay(editor: landscapeEditor, canvas: regions.landscape)
          case .portrait: VideoLayerFrameOverlay(editor: portraitEditor, canvas: regions.portrait)
          }
        }
        .frame(height: height)
        WorkspaceDivider("Preview height", axis: .vertical, value: height) {
          layout.resizePreview(to: min(maximum, $0))
        }
        editors.frame(maxHeight: .infinity)
      }
    }
    .frame(
      minWidth: WorkspaceDocument.minimumContentWidth,
      minHeight: WorkspaceContentLayout.minimumPreviewHeight + 1
    )
    .onChange(of: stateService.externalID, initial: true) { _, id in
      layout.restore(externalID: id)
    }
  }

  private var issues: [WorkspaceIssue] {
    WorkspaceIssues.make(
      definition: stateService.workspaceDefinition,
      physicalDeviceID: appletData.physicalDeviceID(for:),
      unavailableCameraIDs: stateService.unavailableCameraIDs,
      visionFailureMessages: stateService.visionFailureMessages,
      outputFailureMessage: stateService.outputFailureMessage)
  }

  private var editors: some View {
    @Bindable var layout = layout
    let issues = issues
    return VStack(spacing: 0) {
      WorkspaceIssueList(issues: issues) { stateService.inspectorSelector = $0 }
        .modifier(WorkspaceIssueAnnouncer(issues: issues))
      Picker("Content editor", selection: $layout.selectedEditor) {
        Text("Audio").tag(WorkspaceContentLayout.Editor.audio)
        Text("Landscape").tag(WorkspaceContentLayout.Editor.landscape)
        Text("Portrait").tag(WorkspaceContentLayout.Editor.portrait)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .padding(8)
      List(selection: layerSelection) {
        switch layout.selectedEditor {
        case .audio:
          Section {
            MasterVolumeEditor(
              stateService: stateService, appletData: appletData, peakMeter: peakMeter,
              reportError: reportError, runtimeActions: runtimeActions)
            AudioMixEditor(
              stateService: stateService, appletData: appletData, peakMeter: peakMeter,
              runtimeActions: runtimeActions)
          }
        case .landscape:
          VideoLayersEditor(editor: landscapeEditor)
        case .portrait:
          VideoLayersEditor(editor: portraitEditor)
        }
      }
      .listStyle(.inset)
    }
  }

  private var layerSelection: Binding<Int64?> {
    let editor: VideoLayersEditorState? =
      switch layout.selectedEditor {
      case .audio: nil
      case .landscape: landscapeEditor
      case .portrait: portraitEditor
      }
    // NavigationSplitView keeps List selection bindings after the window closes; capturing the
    // editor weakly keeps them from retaining the Document.
    return Binding(
      get: { [weak editor] in editor?.selectedLayerID },
      set: { [weak editor] in editor?.selectedLayerID = $0 })
  }
}

@MainActor @Observable
final class WorkspaceContentLayout {
  init() {}

  enum Editor: Hashable {
    case audio, landscape, portrait
  }

  /// The preview never shrinks below this height, so dragging the divider cannot hide it.
  static let minimumPreviewHeight: CGFloat = 120

  var selectedEditor: Editor = .audio
  var previewHeight: CGFloat = 280
  private var persistenceKey: String?

  func restore(externalID: String?) {
    let key = externalID.map { "WorkspaceContentPane.\($0).previewHeight" }
    guard key != persistenceKey else { return }
    persistenceKey = key
    previewHeight =
      key.flatMap { UserDefaults.standard.object(forKey: $0) as? Double }
      .flatMap { $0.isFinite ? max(Self.minimumPreviewHeight, $0) : nil } ?? 280
    if let key, UserDefaults.standard.object(forKey: key) == nil,
      let externalID,
      let frames = UserDefaults.standard.stringArray(
        forKey: "NSSplitView Subview Frames WorkspaceContentPane.\(externalID)"),
      let first = frames.first
    {
      let fields = first.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      if fields.count >= 4, let height = Double(fields[3]), height.isFinite {
        previewHeight = max(Self.minimumPreviewHeight, height)
        UserDefaults.standard.set(Double(previewHeight), forKey: key)
      }
    }
  }

  func resizePreview(to height: CGFloat) {
    guard height.isFinite else { return }
    previewHeight = max(Self.minimumPreviewHeight, height)
    if let persistenceKey {
      UserDefaults.standard.set(Double(previewHeight), forKey: persistenceKey)
    }
  }
}
