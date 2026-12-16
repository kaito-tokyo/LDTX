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
  /// Copies of this Document's models outside its package, which saving replaces.
  public nonisolated let modelCacheURL = WorkspaceDocument.makeModelCacheURL()

  /// A new, unused location for model copies outside any Workspace package.
  public nonisolated static func makeModelCacheURL() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("LDTXWorkspaceModels", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
  }
  @ObservationIgnored private var onRelease: (@MainActor (UUID) -> Void)?
  private let configuration: URLDocumentConfiguration?
  public private(set) var workspace: WorkspaceV4Bundle
  /// Last content read from the canonical package, never a pre-write capture.
  public private(set) var workspaceSnapshot: WorkspaceV4Bundle?
  public var fileURL: URL? { configuration?.fileURL }
  public var lastContentModificationDate: Date? { configuration?.lastContentModificationDate }
  public var runtimeWorkspace: WorkspaceV4Bundle? { workspaceSnapshot }
  public var localStateURL: URL?
  // Compatibility for scene/controller clients: this is the Document itself.
  public var stateService: WorkspaceDocument { self }
  public var editingWorkspace: WorkspaceV4Bundle { workspace }

  public var workspaceDefinition: Ldtx_Workspace_V4_WorkspaceDefinitionV4 { workspace.definition }
  public var workspacePreferences: Ldtx_Workspace_V4_WorkspacePreferencesV4 {
    workspace.preferences
  }
  public var workspaceOutputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 {
    workspace.outputSettings
  }
  public var visionModels: [Int64: URL] { workspace.visionModels }
  public var externalID: String? { workspace.definitionExternalID }
  public var preferencesExternalID: String? { workspace.preferencesExternalID }
  public var outputSettingsExternalID: String? { workspace.outputSettingsExternalID }
  public var selectedAudioMix: WorkspaceAudioMaster = .landscape

  public var inspectorSelector: WorkspaceInspectorSelector?
  public var isInspectorVisible = true
  public var isSidebarVisible = true

  /// The narrowest width at which the Content pane's editors stay usable.
  public static let minimumContentWidth: CGFloat = 320

  public var isClosed = false
  public var isInferring = false
  public var operationErrors: [NSError] = []

  public var isOutputActive = false
  public var recordingState: WorkspaceRecordingState = .idle
  public var isLocalRecording = false
  public var outputFailureMessage: String?
  /// Assigned cameras that the last capture synchronization found
  /// disconnected or could not start; runtime status, not undoable.
  public var unavailableCameraIDs: Set<String> = []
  /// A warning output start waits on until the user continues or cancels; see
  /// ``confirmOutputWarning(_:)``.
  public private(set) var pendingOutputWarning: WorkspaceOutputWarning?
  @ObservationIgnored private var outputWarningContinuation: CheckedContinuation<Bool, Never>?
  /// The Twitch Enhanced Broadcasting stream being sent; runtime status, not undoable.
  public var twitchEnhancedBroadcasting: TwitchEnhancedBroadcastingSummary?
  public var visionResults: [Int64: String] = [:]
  public var visionFailureMessages: [Int64: String] = [:]
  public var modelPreparationGeneration: UInt64 = 0

  /// Shows a warning and waits until the user continues (`true`) or cancels (`false`).
  /// A warning already shown is cancelled first.
  public func confirmOutputWarning(_ warning: WorkspaceOutputWarning) async -> Bool {
    resolveOutputWarning(proceed: false)
    guard !isClosed else { return false }
    return await withCheckedContinuation { continuation in
      outputWarningContinuation = continuation
      pendingOutputWarning = warning
    }
  }

  /// Answers the shown warning, if any. Stopping output or closing the Workspace cancels it.
  public func resolveOutputWarning(proceed: Bool) {
    let continuation = outputWarningContinuation
    outputWarningContinuation = nil
    pendingOutputWarning = nil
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

  public func replaceEditingWorkspace(_ next: WorkspaceV4Bundle, undoManager: UndoManager?) {
    guard next != workspace else { return }
    let previous = workspace
    workspace = next
    undoManager?.registerUndo(withTarget: self) { [weak undoManager] document in
      MainActor.assumeIsolated {
        document.replaceEditingWorkspace(previous, undoManager: undoManager)
      }
    }
    undoManager?.setActionName(String(localized: "Edit Workspace"))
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
      else { return }
      if let url {
        if let id = vision.modelInternalID, workspace.visionModels[id] == url { return }
        let id = WorkspaceResourceFactory.nextInternalID(
          in: workspace.definition, additionalIDs: Set(workspace.visionModels.keys))
        workspace.visionModels[id] = url
        vision.modelInternalID = id
      } else {
        vision.modelInternalID = nil
      }
      workspace.definition.visions[index].vision = .ldtxSceneDetectorVision(vision)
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
      try workspace.definition.validateRichTextDocuments()
      workspace.visionModels = try WorkspaceModelFiles.stage(
        workspace.visionModels, in: modelCacheURL)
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
    // The Writer gets only this Snapshot, so its models must not live in the
    // package being replaced or in a chosen file that may change or disappear.
    var snapshot = workspace
    snapshot.visionModels = try await Self.stageModels(
      workspace.visionModels, in: modelCacheURL)
    return snapshot
  }

  @concurrent private nonisolated static func stageModels(
    _ models: [Int64: URL], in cacheURL: URL
  ) async throws -> [Int64: URL] {
    try WorkspaceModelFiles.stage(models, in: cacheURL)
  }
}

extension WorkspaceDocument: Document {}

/// A warning about output the user may accept before output starts.
public struct WorkspaceOutputWarning: Identifiable, Equatable, Sendable {
  public let id = UUID()
  public var title: String
  public var message: String

  public init(title: String, message: String) {
    self.title = title
    self.message = message
  }
}
