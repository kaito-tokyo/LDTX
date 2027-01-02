// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
public final class WorkspaceDocument: WorkspaceDocumentContext {
  public let runtimeID = UUID()
  /// Copies of this Document's models and images outside its package, which saving replaces.
  /// Models and images never share an ID, so both live here in per-ID directories.
  public nonisolated let modelCacheURL = WorkspaceDocument.makeModelCacheURL()

  /// A new, unused location for model copies outside any Workspace package.
  public nonisolated static func makeModelCacheURL() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("LDTXWorkspaceModels", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
  }
  @ObservationIgnored private var onRelease: (@MainActor (UUID) -> Void)?
  private let configuration: URLDocumentConfiguration?
  @ObservationIgnored public var willReloadDuringOutput: (@MainActor () -> Void)?
  @ObservationIgnored public var onScreenCaptureRemoved: (@MainActor (Int64) -> Void)?
  /// The running output still uses these screens, even if a different
  /// component in the reloaded document has taken the same ID.
  @ObservationIgnored public private(set) var deferredScreenRemovals: Set<Int64> = []
  public private(set) var workspace: WorkspaceV4Bundle {
    didSet {
      // Undo and Redo can remove and restore the same ID before an asynchronous
      // observer runs. Retire its selection at the removal, independently of Save.
      // A pending picker must also expire when a reload removes its screen
      // during output, even though the existing stream is still in use.
      guard let onScreenCaptureRemoved else { return }
      func screenID(_ wrapper: Ldtx_Workspace_V4_VideoComponentWrapper) -> Int64? {
        switch wrapper.videoComponent {
        case .screenCaptureVideo, .directScreenCaptureVideo: wrapper.internalID
        default: nil
        }
      }
      var removed = Set(oldValue.definition.videoComponents.compactMap(screenID))
      guard !removed.isEmpty || !deferredScreenRemovals.isEmpty else { return }
      for component in workspace.definition.videoComponents {
        if let id = screenID(component) {
          removed.remove(id)
          deferredScreenRemovals.remove(id)
        }
      }
      if isOutputActive { deferredScreenRemovals.formUnion(removed) }
      for id in removed { onScreenCaptureRemoved(id) }
    }
  }
  /// Last content read from the canonical package, never a pre-write capture.
  public private(set) var workspaceSnapshot: WorkspaceV4Bundle?
  public var fileURL: URL? { configuration?.fileURL }
  public var lastContentModificationDate: Date? { configuration?.lastContentModificationDate }
  public var localStateURL: URL?

  public var workspaceDefinition: Ldtx_Workspace_V4_WorkspaceDefinitionV4 { workspace.definition }
  public var workspacePreferences: Ldtx_Workspace_V4_WorkspacePreferencesV4 {
    workspace.preferences
  }
  public var workspaceOutputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 {
    workspace.outputSettings
  }
  public var visionModels: [Int64: URL] { workspace.visionModels }
  public var images: [Int64: URL] { workspace.images }
  public var externalID: String? { workspace.definitionExternalID }
  public var preferencesExternalID: String? { workspace.preferencesExternalID }
  public var outputSettingsExternalID: String? { workspace.outputSettingsExternalID }
  public var selectedAudioMix: WorkspaceAudioMaster = .landscape

  public var inspectorSelector: WorkspaceInspectorSelector?
  public var isInspectorVisible = true
  public var isSidebarVisible = true
  /// Whether the launcher editor sheet is shown. Window-local, like the pane visibility.
  public var isEditingLauncher = false

  /// The narrowest width at which the Content pane's editors stay usable.
  public static let minimumContentWidth: CGFloat = 320

  public var isClosed = false
  public var isInferring = false
  public var operationErrors: [NSError] = []

  /// Reports an edit whose target resource no longer exists, instead of dropping it silently.
  public func reportMissingEditTarget(_ internalID: Int64) {
    operationErrors.append(WorkspaceEditTargetMissingError(internalID: internalID) as NSError)
  }

  public var isOutputActive = false {
    didSet {
      // Stop may leave the command queue stalled. Retire removed screens as
      // soon as output ends, independently of the next runtime reconstruction.
      guard oldValue, !isOutputActive, !deferredScreenRemovals.isEmpty else { return }
      let removed = deferredScreenRemovals
      deferredScreenRemovals.removeAll()
      for id in removed { onScreenCaptureRemoved?(id) }
    }
  }
  /// A dialog belongs to this window, never to the saved Workspace.
  public var outputDialog: WorkspaceOutputDialog?
  public var recordingState: WorkspaceRecordingState = .idle {
    didSet {
      if let command = outputDialog?.command, !command.applies(to: recordingState) {
        outputDialog = nil
      }
    }
  }
  public var isLocalRecording = false
  public var requestsOutputStatus = false
  public var streamStatus: [WorkspaceStreamStatus.Destination: WorkspaceStreamStatus] = [:]
  public var outputFailureMessage: String?
  /// Assigned cameras that the last capture synchronization found
  /// disconnected or could not start; runtime status, not undoable.
  public var unavailableCameraIDs: Set<String> = []
  /// The plan output start waits on until the user starts or cancels; see
  /// ``confirmOutputStart(_:)``.
  public private(set) var pendingOutputStart: OutputStartPlan?
  @ObservationIgnored private var outputStartContinuation: CheckedContinuation<Bool, Never>?
  /// The Twitch Enhanced Broadcasting stream being sent; runtime status, not undoable.
  public var twitchEnhancedBroadcasting: TwitchEnhancedBroadcastingSummary?
  public var visionResults: [Int64: String] = [:]
  public var visionFailureMessages: [Int64: String] = [:]
  public var modelPreparationGeneration: UInt64 = 0

  /// Shows the plan and waits until the user starts (`true`) or cancels (`false`).
  /// A plan already shown is cancelled first.
  public func confirmOutputStart(_ plan: OutputStartPlan) async -> Bool {
    resolveOutputStart(proceed: false)
    guard !isClosed, outputDialog == nil || outputDialog?.command == .stop else {
      return false
    }
    return await withCheckedContinuation { continuation in
      outputStartContinuation = continuation
      pendingOutputStart = plan
    }
  }

  /// Ignore buttons belonging to a replaced or interrupted plan.
  func resolveOutputStart(_ plan: OutputStartPlan, proceed: Bool) {
    guard pendingOutputStart?.id == plan.id, outputDialog == nil else { return }
    resolveOutputStart(proceed: proceed)
  }

  /// Answers the shown plan, if any. Stopping output or closing the Workspace cancels it.
  public func resolveOutputStart(proceed: Bool) {
    let continuation = outputStartContinuation
    outputStartContinuation = nil
    pendingOutputStart = nil
    continuation?.resume(returning: proceed)
  }

  /// One logical user operation, including changes spanning multiple fields.
  public func editWorkspace(
    undoManager: UndoManager?, _ edit: (inout WorkspaceV4Bundle) throws -> Void
  ) rethrows {
    var next = workspace
    try edit(&next)
    replaceEditingWorkspace(next, undoManager: undoManager)
  }

  /// Applies `next` as one undoable step. A change that leaves a resource without a valid,
  /// unique internal ID is a bug: it is reported through ``WorkspaceInternalID`` and not applied.
  /// While a continuous edit is open, the change is applied and joins that edit's single step.
  public func replaceEditingWorkspace(_ next: WorkspaceV4Bundle, undoManager: UndoManager?) {
    guard next != workspace else { return }
    let issues = WorkspaceInternalID.issuesIntroduced(
      by: next.definition, over: workspace.definition)
    guard issues.isEmpty else {
      WorkspaceInternalID.reportRejectedChange(issues)
      return
    }
    if let action = continuousEdit?.action {
      if next == action.previous {
        if action.isRegistered {
          action.undoManager?.removeAllActions(withTarget: action)
        }
        continuousEdit?.action = nil
      }
    } else if let undoManager {
      let action = WorkspaceUndoAction(previous: workspace, undoManager: undoManager)
      // Registering a new Undo clears Redo. Wait for a continuous edit to finish
      // when there is already a Redo step to preserve if the edit returns to its start.
      if continuousEdit == nil || !undoManager.canRedo {
        registerUndo(action)
      }
      continuousEdit?.action = action
    }
    workspace = next
  }

  /// A distinct target lets a continuous edit remove only its own history entry.
  private final class WorkspaceUndoAction {
    let previous: WorkspaceV4Bundle
    weak var undoManager: UndoManager?
    var isRegistered = false

    init(previous: WorkspaceV4Bundle, undoManager: UndoManager) {
      self.previous = previous
      self.undoManager = undoManager
    }
  }

  private func registerUndo(_ action: WorkspaceUndoAction) {
    guard let undoManager = action.undoManager else { return }
    action.isRegistered = true
    // The closure keeps the action alive for as long as UndoManager holds the registration.
    undoManager.registerUndo(withTarget: action) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if let pending = self.continuousEdit?.action, !pending.isRegistered {
          self.workspace = pending.previous
        }
        self.continuousEdit = nil
        self.historyRevision &+= 1
        self.replaceEditingWorkspace(action.previous, undoManager: action.undoManager)
      }
    }
    undoManager.setActionName(String(localized: "Edit Workspace"))
  }

  /// Changes when history is replayed so focused controls discard their field editors.
  private(set) var historyRevision: UInt64 = 0

  @ObservationIgnored
  private var continuousEdit: (owner: AnyHashable, action: WorkspaceUndoAction?)?

  /// Starts one Undo step for a continuous operation, such as a slider drag or typing in a
  /// field, owned by `owner`. Edits until ``endContinuousEdit(_:)`` form that step.
  /// The first change registers the step immediately when there is no Redo to preserve.
  public func beginContinuousEdit(_ owner: AnyHashable) {
    if let continuousEdit, continuousEdit.owner == owner { return }
    finishContinuousEdit()
    continuousEdit = (owner, nil)
  }

  /// Ends `owner`'s continuous edit.
  public func endContinuousEdit(_ owner: AnyHashable) {
    guard continuousEdit?.owner == owner else { return }
    finishContinuousEdit()
  }

  private func finishContinuousEdit() {
    let action = continuousEdit?.action
    continuousEdit = nil
    if let action, !action.isRegistered {
      registerUndo(action)
    }
  }

  /// Begins or ends `owner`'s continuous edit; suits `Slider(onEditingChanged:)`.
  public func continuousEditChanged(_ isEditing: Bool, owner: AnyHashable) {
    if isEditing {
      beginContinuousEdit(owner)
    } else {
      endContinuousEdit(owner)
    }
  }

  /// UI bindings explicitly enter the same synchronous document edit operation.
  public func editingBinding<Value>(
    _ keyPath: WritableKeyPath<WorkspaceV4Bundle, Value>, undoManager: UndoManager?
  )
    -> Binding<Value>
  {
    Binding(
      get: { self.workspace[keyPath: keyPath] },
      set: { value in self.editWorkspace(undoManager: undoManager) { $0[keyPath: keyPath] = value }
      })
  }

  public func confirmPersistedWorkspace(_ value: WorkspaceV4Bundle) {
    guard workspaceSnapshot != value else { return }
    workspaceSnapshot = value
  }

  public func setVisionModelURL(_ url: URL?, for visionID: Int64, undoManager: UndoManager?) {
    editWorkspace(undoManager: undoManager) { workspace in
      guard
        let index = workspace.definition.visions.firstIndex(where: { $0.internalID == visionID }),
        case .ldtxSceneDetectorVision(var vision) = workspace.definition.visions[index].vision
      else { return reportMissingEditTarget(visionID) }
      if let url {
        if let id = vision.modelInternalID, workspace.visionModels[id] == url { return }
        let id = WorkspaceInternalIDGenerator.shared.next(in: workspace)
        workspace.visionModels[id] = url
        vision.modelInternalID = id
      } else {
        vision.modelInternalID = nil
      }
      workspace.definition.visions[index].vision = .ldtxSceneDetectorVision(vision)
    }
  }

  /// Assigns the image at `url` to an Image Video Component, as `setVisionModelURL` assigns a
  /// model: a new image gets a new image ID, and earlier images stay in memory for Undo.
  public func setImageURL(_ url: URL?, for componentID: Int64, undoManager: UndoManager?) {
    editWorkspace(undoManager: undoManager) { workspace in
      guard
        let index = workspace.definition.videoComponents.firstIndex(where: {
          $0.internalID == componentID
        }),
        case .image(var image) = workspace.definition.videoComponents[index].videoComponent
      else { return reportMissingEditTarget(componentID) }
      if let url {
        if let id = image.imageInternalID, workspace.images[id] == url { return }
        let id = WorkspaceInternalIDGenerator.shared.next(in: workspace)
        workspace.images[id] = url
        image.imageInternalID = id
      } else {
        image.imageInternalID = nil
      }
      workspace.definition.videoComponents[index].videoComponent = .image(image)
    }
  }

  public static func newWorkspaceDefinition() -> Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
    .with {
      $0.programs = [
        .with {
          $0.internalID = WorkspaceInternalIDGenerator.shared.next()
          $0.displayName = "Default"
        }
      ]
    }
  }

  public init(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4 = .init(),
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4 = .init(),
    inspectorSelector: WorkspaceInspectorSelector? = nil,
    isOutputActive: Bool = false,
    isLocalRecording: Bool = false,
    outputFailureMessage: String? = nil,
    outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 = .init(),
    configuration: URLDocumentConfiguration? = nil,
    onRelease: (@MainActor (UUID) -> Void)? = nil
  ) {
    var definition = definition
    if definition.displayName?.isEmpty != false { definition.displayName = "Untitled" }
    self.workspace = WorkspaceV4Bundle(
      definitionExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      preferencesExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      definition: definition, preferences: preferences,
      outputSettingsExternalID: WorkspaceBundleWriterV4.makeExternalID().uuidString.lowercased(),
      outputSettings: outputSettings)
    self.configuration = configuration
    self.onRelease = onRelease
    self.localStateURL = configuration?.fileURL
    self.inspectorSelector = inspectorSelector
    self.isOutputActive = isOutputActive
    self.isLocalRecording = isLocalRecording
    self.outputFailureMessage = outputFailureMessage
  }
  isolated deinit {
    try? FileManager.default.removeItem(at: modelCacheURL)
    onRelease?(runtimeID)
  }

}

extension WorkspaceDocument: ReadableDocument {
  public nonisolated static let readableContentTypes = [
    UTType(exportedAs: "tokyo.kaito.ldtx.workspace", conformingTo: .package)
  ]

  public struct Reader: DocumentReader {
    /// Where read models are copied so the Snapshot does not reference `source`.
    public let modelCacheURL: URL

    public init(modelCacheURL: URL = WorkspaceDocument.makeModelCacheURL()) {
      self.modelCacheURL = modelCacheURL
    }

    @concurrent
    public func read(from source: sending URL, progress: consuming Subprogress) async throws
      -> sending Snapshot
    {
      var workspace = try WorkspaceBundleReaderV4(at: source).read()
      guard !workspace.definition.programs.isEmpty else {
        throw WorkspaceV4ValidationError(diagnostics: [
          .init(path: "definition.programs", error: .emptyPrograms)
        ])
      }
      try workspace.definition.normalizeRichTextVariableIDs()
      try workspace.definition.validateRichTextDocuments()
      workspace.visionModels = try WorkspaceModelFiles.stage(
        workspace.visionModels, in: modelCacheURL)
      workspace.images = try WorkspaceImageFiles.stage(workspace.images, in: modelCacheURL)
      return workspace
    }

    public typealias Snapshot = WorkspaceV4Bundle
  }

  public nonisolated func reader(configuration: sending ReadConfiguration) -> sending Reader {
    Reader(modelCacheURL: modelCacheURL)
  }

  public func apply(snapshot: sending Reader.Snapshot, previous: sending Reader.Snapshot?)
    async throws
  {
    try snapshot.definition.validateRichTextDocuments()
    if isOutputActive { willReloadDuringOutput?() }
    workspaceSnapshot = snapshot
    workspace = snapshot
  }
}

extension WorkspaceDocument: WritableDocument {
  public struct Writer: DocumentWriter {
    public init() {}

    public typealias Snapshot = WorkspaceV4Bundle

    @concurrent public func write(
      snapshot: sending Snapshot, to destination: sending URL,
      previous: sending Snapshot?, progress: consuming Subprogress
    ) async throws {
      try snapshot.definition.validateRichTextDocuments()
      try WorkspaceBundleWriterV4().write(snapshot, to: destination)
    }
  }

  public nonisolated func writer(configuration: sending WriteConfiguration) -> sending Writer {
    Writer()
  }

  public func snapshot(contentType: UTType) async throws -> sending Writer.Snapshot {
    guard Self.writableContentTypes.contains(contentType) else {
      throw CocoaError(.fileWriteUnsupportedScheme)
    }
    // The Writer gets only this Snapshot, so its models and images must not live in the
    // package being replaced or in a chosen file that may change or disappear.
    var snapshot = workspace
    (snapshot.visionModels, snapshot.images) = try await Self.stageResources(
      models: workspace.visionModels, images: workspace.images, in: modelCacheURL)
    return snapshot
  }

  @concurrent private nonisolated static func stageResources(
    models: [Int64: URL], images: [Int64: URL], in cacheURL: URL
  ) async throws -> (models: [Int64: URL], images: [Int64: URL]) {
    (
      try WorkspaceModelFiles.stage(models, in: cacheURL),
      try WorkspaceImageFiles.stage(images, in: cacheURL)
    )
  }
}

extension WorkspaceDocument: Document {}

/// An edit named a resource that is no longer in the Workspace, typically because another
/// window or an undo removed it while its inspector was open.
public struct WorkspaceEditTargetMissingError: LocalizedError {
  public let internalID: Int64

  public var errorDescription: String? {
    "The edited resource no longer exists, so the change was not applied."
  }
}

extension EnvironmentValues {
  /// The document whose continuous edits the controls below group into single Undo steps.
  @Entry public var workspaceEditGroup: WorkspaceDocument?
}

/// Makes the edits made while this view, typically a text field, has focus one Undo step.
private struct WorkspaceContinuousEditModifier: ViewModifier {
  @Environment(\.workspaceEditGroup) private var document
  @FocusState private var isFocused: Bool
  @State private var owner = UUID()

  func body(content: Content) -> some View {
    content
      .focused($isFocused)
      .onChange(of: isFocused) { _, focused in
        document?.continuousEditChanged(focused, owner: owner)
      }
      .onSubmit {
        guard isFocused else { return }
        document?.endContinuousEdit(owner)
        document?.beginContinuousEdit(owner)
      }
      .onDisappear {
        document?.endContinuousEdit(owner)
      }
      .id(document?.historyRevision)
  }
}

extension View {
  /// Groups the Workspace edits this view makes while it has focus into one Undo step.
  public func groupsWorkspaceEdits() -> some View {
    modifier(WorkspaceContinuousEditModifier())
  }
}

/// A slider whose whole drag is one Undo step of the Workspace in the environment.
public struct WorkspaceEditSlider<Value: BinaryFloatingPoint>: View
where Value.Stride: BinaryFloatingPoint {
  @Binding var value: Value
  let bounds: ClosedRange<Value>
  @Environment(\.workspaceEditGroup) private var document
  @State private var owner = UUID()

  public init(value: Binding<Value>, in bounds: ClosedRange<Value>) {
    _value = value
    self.bounds = bounds
  }

  public var body: some View {
    Slider(value: $value, in: bounds) { editing in
      document?.continuousEditChanged(editing, owner: owner)
    }
    .onDisappear { document?.endContinuousEdit(owner) }
  }
}
