// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXBackgroundSegmentation
import LDTXCapture
import LDTXCorelibs
import LDTXDeviceRegistry
import LDTXInternalProtocols
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXTaskQueue
import LDTXVision
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletUI
import MetalKit
import OSLog
import Observation
import SwiftUI

@MainActor
public final class WorkspaceAppletCoordinator: WorkspaceRuntimeActions {
  // Reuse a live scene connection without creating a parent/child retain cycle.
  weak var documentConnection: WorkspaceDocumentConnection?
  public weak var window: NSWindow?
  weak var workspaceDocument: (any WorkspaceDocumentContext)?
  let deviceRegistry = DeviceRegistryService()
  var peakMeter: ProgramAudioPeakMeter { audioCoordinator.peakMeter }
  var inferenceTask: Task<Void, Never>?
  public let document: WorkspaceDocument
  public let persistenceCoordinator: WorkspaceV4PersistenceCoordinator
  public let appletData: WorkspaceAppletData
  private let transientURL = URL(string: "ldtx-untitled://workspace/\(UUID())")!
  /// Stop and Close can invalidate this attempt until Start joins the command queue.
  var outputStartPreparation: UUID?
  var outputStartInFlight = false
  var outputDialogDestinations: WorkspaceV4RecordingSession.OutputDestinations?
  /// Reads the saved package for each validation before starting output.
  var readWorkspaceForOutput: @MainActor (URL, URL) async throws -> WorkspaceV4Bundle = {
    try await WorkspaceAppletCoordinator.readPersistedWorkspace(at: $0, modelCacheURL: $1)
  }
  /// Saves the document as the Save command does, and returns whether it was saved.
  lazy var saveDocumentForOutput: @MainActor () async throws -> Bool = { [weak self] in
    guard let document = self?.window?.windowController?.document as? NSDocument else {
      throw NSError(
        domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Save the Workspace before starting output."])
    }
    return await WorkspaceDocumentCloseCoordinator.save(document)
  }
  lazy var closeCoordinator = WorkspaceDocumentCloseCoordinator(
    validateClose: { [weak self] in try self?.validateCloseAdmission() },
    closeWorkspace: { [weak self] in
      guard let self else { return false }
      if case .succeeded = await self.closeWorkspace() { return true }
      return false
    }, reportError: { [weak self] in self?.reportError($0) })
  var closeObserver: NSObjectProtocol?
  private weak var observedWindow: NSWindow?
  var outputObservationTask: Task<Void, Never>?

  let pairedPreview: ProgramCanvasPairedPreview
  let layerMeasurer: any VideoLayerMeasuring = WorkspaceVideoLayerMeasurer()
  let previewRenderer: ProgramPairPreviewRenderer
  public var outputStateDidChange: (@MainActor () -> Void)?
  public var screenshotsDidSave: (@MainActor ([WorkspaceScreenshot]) -> Void)?
  @ObservationIgnored var pendingScreenshotCount = 0
  @ObservationIgnored var screenshotDrainWaiters: [CheckedContinuation<Void, Never>] = []
  var onShutdown: (@MainActor () -> Void)?
  let windowRuntime: WorkspaceWindowRuntime
  let recordingSession: WorkspaceV4RecordingSession
  let audioCoordinator: WorkspaceAudioCoordinator
  let visionFeature: WorkspaceV4VisionFeature
  let liveTranscriptionFeature = WorkspaceV4LiveTranscriptionFeature()
  var closeRequestTask: Task<WorkspaceCommandOutcome, Never>?
  public private(set) var shutdownFailureMessage: String?
  var deviceAssignmentsObservationTask: Task<Void, Never>?
  var cameraConnectionObserver: WorkspaceCameraConnectionObserver?
  var preferencesObservationTask: Task<Void, Never>?

  private var audioStatusObserver: NSObjectProtocol?
  private var monitorFailureStatus: Int32?
  var captureFailureIDs: Set<String> = []

  // Resource-operation migration uses this one per-Workspace command queue.
  // Each operation awaits its own resource completion before releasing admission.
  lazy var transactionalCommands = WorkspaceCommandQueue(
    label: "tokyo.kaito.ldtx.workspace.commands"
  ) { [weak self] notifications, cause in
    if let error = WorkspaceCommandFailureNotification.aggregatedError(
      notifications, causedBy: cause)
    {
      guard let self else { return }
      if document.isClosed {
        shutdownFailureMessage = [
          shutdownFailureMessage, error.localizedDescription,
          error.localizedFailureReason, error.localizedRecoverySuggestion,
        ]
        .compactMap { $0 }.joined(separator: "\n\n")
      } else {
        reportError(error)
      }
    }
  }

  func commandFailure(_ command: WorkspaceTransactionalCommand, _ error: Error) -> NSError {
    return WorkspaceCommandFailureNotification.stalledCommands([command])[0]
      .error(causedBy: error as NSError)
  }

  func reportError(_ error: Error) {
    Self.actionLogger.error(
      "workspace operation error closed=\(self.document.isClosed, privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
    )
    guard !document.isClosed else { return }
    document.operationErrors.append(error as NSError)
  }

  func closeErrorPresentation() {
    document.operationErrors.removeAll()
    if let audioStatusObserver {
      NotificationCenter.default.removeObserver(audioStatusObserver)
      self.audioStatusObserver = nil
    }
  }

  public func canRunOCR(visionInternalID: Int64) -> Bool {
    closeRequestTask == nil && !document.isClosed
      && windowRuntime.persistenceCoordinator.hasPersistedWorkspace
      && document.workspaceDefinition.visions.contains {
        guard case .ocrVision(let vision)? = $0.vision else { return false }
        return vision.internalID == visionInternalID
      }
      && visionFeature.canRunOCR(visionInternalID: visionInternalID)
  }

  public func runOCR(visionInternalID: Int64) {
    guard canRunOCR(visionInternalID: visionInternalID) else { return }
    visionFeature.runOCR(visionInternalID: visionInternalID) { [weak document] in
      document?.workspaceDefinition.visions.contains { $0.internalID == visionInternalID }
        ?? false
    }
  }

  public func runInference() {
    guard closeRequestTask == nil, !document.isClosed, inferenceTask == nil else { return }
    inferenceTask = Task { [self] in
      defer { inferenceTask = nil }
      await inferSelectedVision(
        document: document, documentContext: workspaceDocument,
        runtimeWorkspace: { [weak self] in self?.windowRuntime.workspace })
    }
  }

  func updateMonitorFailure(_ status: Int32?) {
    guard !document.isClosed else { return }
    defer { monitorFailureStatus = status }
    guard let status, status != monitorFailureStatus else { return }
    reportError(
      NSError(
        domain: NSOSStatusErrorDomain, code: Int(status),
        userInfo: [
          NSLocalizedDescriptionKey: "Audio monitoring failed.",
          NSLocalizedFailureReasonErrorKey: "Core Audio error \(status).",
          NSLocalizedRecoverySuggestionErrorKey:
            "Check the monitor output device and its connection, then retry monitoring.",
        ]))
  }

  func updateCaptureFailures(_ failures: Set<String>, reportErrors: Bool = true) {
    guard !document.isClosed else { return }
    let newlyFailed = failures.subtracting(captureFailureIDs)
    captureFailureIDs = failures
    refreshUnavailableCameraIDs()
    guard reportErrors, !newlyFailed.isEmpty else { return }
    let descriptions = newlyFailed.sorted().map { uid in
      let names = document.workspaceDefinition.videoComponents.compactMap {
        component -> String? in
        guard case .vfxSource(let source) = component.videoComponent,
          let id = WorkspaceInternalID.checked(source.internalID, of: "VFX Source"),
          appletData.physicalDeviceID(for: id) == .avCaptureDevice(uniqueID: uid)
        else { return nil }
        return component.displayName
      }
      return names.isEmpty ? uid : names.joined(separator: ", ") + " (" + uid + ")"
    }
    reportError(
      NSError(
        domain: "tokyo.kaito.ldtx.WorkspaceCapture", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey: "Camera capture could not be started.",
          NSLocalizedFailureReasonErrorKey: descriptions.joined(separator: "\n"),
          NSLocalizedRecoverySuggestionErrorKey:
            "Check camera connections and permissions, then retry the assignment.",
        ]))
  }

  /// Publishes cameras that could not start at the last assignment together
  /// with cameras that failed while running and are reconnecting.
  func refreshUnavailableCameraIDs() {
    guard !document.isClosed else { return }
    let ids = captureFailureIDs.union(
      windowRuntime.captureSessionCoordinator.reconnectingCameraIDs())
    if document.unavailableCameraIDs != ids {
      document.unavailableCameraIDs = ids
    }
  }

  /// Creates the Workspace's runtime resources once under the application owner.
  public convenience init(
    document: WorkspaceDocument, onShutdown: @escaping @MainActor () -> Void
  ) {
    let capture = WorkspaceCaptureSessionCoordinator()
    let backgroundRemoval: BackgroundRemovalPreprocessorFactory = { device in
      BackgroundRemovalVideoInputPreprocessor(device: device)
    }
    // Both canvases, and component renders below, validate and segment each camera frame once.
    // Both canvases render on one Workspace clock, so frames of the same tick share their PTS.
    let clock = WorkspaceProgramClock(captureSessionCoordinator: capture)
    let landscape: ProgramRuntime
    let portrait: ProgramRuntime
    if let stage = CameraInputStage(backgroundRemovalPreprocessorFactory: backgroundRemoval) {
      landscape = ProgramRuntime(
        captureSessionCoordinator: capture, cameraInputStage: stage, clock: clock)
      portrait = ProgramRuntime(
        captureSessionCoordinator: capture, cameraInputStage: stage, clock: clock)
    } else {
      landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    }
    let metalView = MTKView(frame: .zero, device: nil)
    metalView.isPaused = true
    self.init(
      document: document, landscapeRuntime: landscape, portraitRuntime: portrait,
      metalView: metalView, captureSessionCoordinator: capture,
      onShutdown: onShutdown)
  }

  public convenience init(
    document: WorkspaceDocument, appletData: WorkspaceAppletData = .shared,
    landscapeRuntime: ProgramRuntime, portraitRuntime: ProgramRuntime, metalView: MTKView,
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    onShutdown: @escaping @MainActor () -> Void = {}
  ) {
    document.localStateURL = document.fileURL
    let persistence = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { document.workspace },
      replaceWorkspace: { document.replaceEditingWorkspace($0, undoManager: nil) },
      url: document.fileURL,
      runtimeSnapshot: {
        var workspace = WorkspaceV4Bundle(
          definition: .init(), preferences: .init())
        workspace.preferences = document.workspacePreferences
        workspace.outputSettings = document.workspaceOutputSettings
        return workspace
      })
    var adoptionError: Error?
    if let workspace = document.workspaceSnapshot {
      do { try persistence.adoptRuntimeWorkspace(workspace) } catch { adoptionError = error }
    }
    self.init(
      document: document, persistenceCoordinator: persistence,
      appletData: appletData, documentContext: document,
      landscapeRuntime: landscapeRuntime, portraitRuntime: portraitRuntime, metalView: metalView,
      captureSessionCoordinator: captureSessionCoordinator,
      onShutdown: onShutdown)
    if let adoptionError { reportError(commandFailure(.reconstructRuntime, adoptionError)) }
    windowRuntime.projectionFailureHandler = { [weak self] error in self?.reportError(error) }
    if let url = document.fileURL { adoptDocumentURL(url) }
    let changes = Observations { [weak document] in
      (
        document?.workspaceSnapshot, document?.fileURL,
        document?.lastContentModificationDate, document?.isOutputActive
      )
    }
    documentObservationTask = Task { @MainActor [weak self] in
      for await _ in changes {
        guard let self, !Task.isCancelled else { return }
        await self.refreshPersistedWorkspace()
      }
    }
  }

  public init(
    document: WorkspaceDocument,
    persistenceCoordinator: WorkspaceV4PersistenceCoordinator,
    appletData: WorkspaceAppletData,
    documentContext: any WorkspaceDocumentContext,
    landscapeRuntime: ProgramRuntime, portraitRuntime: ProgramRuntime, metalView: MTKView,
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    onShutdown: @escaping @MainActor () -> Void
  ) {
    self.onShutdown = onShutdown
    self.workspaceDocument = documentContext
    self.document = document
    self.persistenceCoordinator = persistenceCoordinator
    self.appletData = appletData

    let windowRuntime = WorkspaceWindowRuntime(
      persistence: persistenceCoordinator,
      captureSessionCoordinator: captureSessionCoordinator,
      physicalDeviceIDs: { appletData.physicalDeviceIDsByResourceInternalID },
      localState: {
        appletData.state(
          for: document.localStateURL,
          externalID: document.externalID.flatMap(UUID.init(uuidString:)))
      },
      selectProgram: { internalID in
        guard let url = document.localStateURL else { return }
        appletData.updateState(for: url) { $0.selectedProgramInternalID = internalID }
      })

    let recordingSession = WorkspaceV4RecordingSession(
      windowRuntime: windowRuntime,
      physicalDeviceIDs: { appletData.physicalDeviceIDsByResourceInternalID },
      localState: {
        appletData.state(
          for: document.localStateURL,
          externalID: document.externalID.flatMap(UUID.init(uuidString:)))
      },
      streamKeyConfigurations: { try appletData.loadYouTubeStreamKeyConfigurations() },
      twitchStreamKeyConfigurations: { try appletData.loadTwitchStreamKeyConfigurations() })
    let audioCoordinator = WorkspaceAudioCoordinator(
      captureSessionCoordinator: captureSessionCoordinator)
    let visionFeature = WorkspaceV4VisionFeature()

    let componentFrameRenderer: VideoComponentFrameRenderer
    if let stage = landscapeRuntime.cameraInputStage {
      componentFrameRenderer = VideoComponentFrameRenderer(
        captureSessionCoordinator: captureSessionCoordinator, cameraInputStage: stage)
    } else {
      componentFrameRenderer = VideoComponentFrameRenderer(
        captureSessionCoordinator: captureSessionCoordinator,
        backgroundRemovalPreprocessorFactory: { device in
          BackgroundRemovalVideoInputPreprocessor(device: device)
        })
    }
    windowRuntime.installComponentFrameRenderer(componentFrameRenderer)
    windowRuntime.installRuntimes(landscape: landscapeRuntime, portrait: portraitRuntime)
    windowRuntime.updateRuntimes()

    let previewRenderer = ProgramPairPreviewRenderer(
      landscapeRuntime: landscapeRuntime, portraitRuntime: portraitRuntime,
      landscapeSize: CGSize(width: 16, height: 9), portraitSize: CGSize(width: 9, height: 16),
      prefersColor: true)
    self.previewRenderer = previewRenderer
    metalView.device = previewRenderer.device
    let pairedPreview = ProgramCanvasPairedPreview(
      metalView: metalView, delegate: previewRenderer,
      onSelectLandscape: { [weak document] in document?.selectedAudioMix = .landscape },
      onSelectPortrait: { [weak document] in document?.selectedAudioMix = .portrait })
    self.pairedPreview = pairedPreview
    self.windowRuntime = windowRuntime
    persistenceCoordinator.deferredScreenRemovals = { [weak document] in
      document?.deferredScreenRemovals ?? []
    }
    document.willReloadDuringOutput = { [weak persistenceCoordinator] in
      persistenceCoordinator?.retainPresentationBeforeReload()
    }
    document.onScreenCaptureRemoved = {
      [weak document, weak captures = windowRuntime.screenCaptures] id in
      if document?.isOutputActive == true {
        // The document repeats the removal at output end unless the screen returns.
        captures?.cancelSelection(id)
      } else {
        captures?.stop(id, removingComponent: true)
      }
    }
    recordingSession.streamStatusDidChange = { [weak document] status in
      document?.streamStatus = status
    }
    recordingSession.twitchEnhancedBroadcastingDidChange = { [weak document] summary in
      document?.twitchEnhancedBroadcasting = summary
    }
    self.recordingSession = recordingSession
    self.audioCoordinator = audioCoordinator
    self.visionFeature = visionFeature
    recordingSession.confirmOutputStart = { [weak document] plan in
      await document?.confirmOutputStart(plan) ?? false
    }
    deviceRegistry.errorHandler = { [weak self] in self?.reportError($0) }
    windowRuntime.screenCaptures.onStopFailure = { [weak self] error in
      guard let self else { return }
      if isClosing { queueShutdownFailure(error) } else { reportError(error) }
    }
    windowRuntime.captureSessionCoordinator.setReconnectingCamerasDidChange { [weak self] in
      Task { @MainActor in self?.refreshUnavailableCameraIDs() }
    }
    pairedPreview.attachWindow = { [weak self] window in
      self?.attachWindow(window)
      guard let self else { return nil }
      return WorkspaceDocumentActions(
        document: self.document, window: window,
        onSaveSucceeded: { [weak self] in
          Task { await self?.refreshPersistedWorkspace(userInitiated: true) }
        })
    }
    appletData.registerTransientState(at: transientURL)
    if document.localStateURL == nil { document.localStateURL = transientURL }
    let outputChanges = Observations { document.isOutputActive }
    outputObservationTask = Task { @MainActor [weak self] in
      for await isOutputActive in outputChanges {
        guard let self, !Task.isCancelled else { return }
        outputStateDidChange?()
        visionFeature.outputStateDidChange()
        // Re-read current assignments and monitor output after leaving output.
        // Active-output notifications cannot admit resource work; this submits
        // fresh work without reopening Stall or replaying discarded commands.
        if !isOutputActive { synchronizeDeviceAssignments() }
      }
    }

    let engine = captureSessionCoordinator.audioEngine
    engine.setMonitorDeviceChangeHandler { [weak self] in
      Task { @MainActor [weak self] in self?.synchronizeDeviceAssignments() }
    }
    let engineID = engine.statusIdentifier
    audioStatusObserver = NotificationCenter.default.addObserver(
      forName: WorkspaceAudioEngine.statusDidChange, object: nil, queue: nil
    ) { [weak self] notification in
      guard notification.object as? UUID == engineID,
        let failures = notification.userInfo?["failures"] as? [String: Int32]
      else { return }
      Task { @MainActor [weak self] in self?.updateMonitorFailure(failures["Monitor"]) }
    }
    updateMonitorFailure(engine.currentFailures["Monitor"])
    previewRenderer.start()
    // A camera missing at the last synchronization is never requested, so
    // synchronize again when it is connected instead of waiting for Choose….
    cameraConnectionObserver = WorkspaceCameraConnectionObserver(
      pendingCameraIDs: { [weak self] in self?.captureFailureIDs ?? [] },
      retry: { [weak self] in self?.synchronizeDeviceAssignments() })
    synchronizeDeviceAssignments()

    let assignmentChanges = Observations { appletData.physicalDeviceIDsByResourceInternalID }
    deviceAssignmentsObservationTask = Task { @MainActor [weak self] in
      for await _ in assignmentChanges {
        guard !Task.isCancelled, let self else { return }
        synchronizeDeviceAssignments()
      }
    }

    let preferencesChanges = Observations { document.workspacePreferences }
    self.preferencesObservationTask = Task { @MainActor [weak self] in
      var isInitialValue = true
      for await _ in preferencesChanges {
        guard !Task.isCancelled, let self else { return }
        guard !isInitialValue else {
          isInitialValue = false
          continue
        }
        self.updateProgramRuntimes()
        self.updateMixPreferences()
        self.updateAudioMonitorValues()
        // Master meters read post-gain buses; refresh their gains with every edit.
        self.updatePeakMeterGains()
      }
    }

    recordingSession.stateDidChange = { [weak self] (state: WorkspaceRecordingState) in
      guard let self else { return }
      self.document.recordingState = state
      if self.document.outputDialog == nil { self.outputDialogDestinations = nil }
      self.document.isOutputActive = state.isOutputActive
      self.document.isLocalRecording = self.recordingSession.isLocalRecording
      self.visionFeature.outputStateDidChange()
      self.document.outputFailureMessage = {
        guard case .failed(let message) = state else { return nil }
        return message
      }()
    }
    document.recordingState = recordingSession.state
    document.isOutputActive = recordingSession.isRecording
    document.isLocalRecording = recordingSession.isLocalRecording
    if case .failed(let message) = recordingSession.state {
      document.outputFailureMessage = message
    }
    synchronizeVision()
    // App-local data is shared by every window; the first window opened reports what failed.
    for failure in appletData.takeLoadFailures() { reportError(failure) }
  }

  isolated deinit {
    if let audioStatusObserver { NotificationCenter.default.removeObserver(audioStatusObserver) }
    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    documentObservationTask?.cancel()
    outputObservationTask?.cancel()
    deviceAssignmentsObservationTask?.cancel()
    cameraConnectionObserver?.invalidate()
    preferencesObservationTask?.cancel()
    appletData.removeTransientState(at: transientURL)
  }

  var documentObservationTask: Task<Void, Never>?
  private var adoptedContentModificationDate: Date?

  // Runtime adoption is independent of Document's in-memory confirmation.
  func refreshPersistedWorkspace(userInitiated: Bool = false) async {
    guard let url = workspaceDocument?.fileURL else { return }
    await refreshPersistedWorkspace(at: url, userInitiated: userInitiated) { [weak self] in
      self?.workspaceDocument?.fileURL == url
    }
  }

  func refreshPersistedWorkspace(
    at url: URL, userInitiated: Bool = false,
    isCurrent: @escaping @MainActor () -> Bool
  ) async {
    guard closeRequestTask == nil, !document.isOutputActive,
      !transactionalCommands.contains(.startOutputSession)
    else { return }
    do {
      let workspace = try await Self.readPersistedWorkspace(
        at: url, modelCacheURL: document.modelCacheURL)
      // Output may have been requested while the package was being read. Leave
      // adoption to the refresh that follows output stopping.
      guard closeRequestTask == nil, !document.isOutputActive,
        !transactionalCommands.contains(.startOutputSession), isCurrent()
      else { return }
      let modificationDate = workspaceDocument?.lastContentModificationDate
      guard
        userInitiated || workspace != persistenceCoordinator.persistedWorkspace
          || modificationDate != adoptedContentModificationDate
      else { return }
      try WorkspaceV4PersistenceCoordinator.validateRuntimeWorkspace(workspace)
      if transactionalCommands.isStalled {
        guard userInitiated else { return }
        await transactionalCommands.resumeForNewRequests()
      }
      _ = await transactionalCommands.submit(
        .reconstructRuntime,
        validate: {
          try WorkspaceV4PersistenceCoordinator.validateRuntimeWorkspace(workspace)
        },
        operation: { [self] in
          // Output, closure, or Save As can win the race while this request is
          // admitted or queued. That is not a failure: skip adoption without
          // stalling the queue. Stopping output triggers another refresh, and
          // closure or a new URL makes this read obsolete.
          guard closeRequestTask == nil, !document.isClosed, !document.isOutputActive,
            isCurrent()
          else { return }
          guard
            userInitiated || workspace != persistenceCoordinator.persistedWorkspace
              || modificationDate != adoptedContentModificationDate
          else { return }
          try persistenceCoordinator.adoptRuntimeWorkspace(workspace)
          adoptedContentModificationDate = modificationDate
          (workspaceDocument as? WorkspaceDocument)?.confirmPersistedWorkspace(workspace)
          synchronizeVision()
          let cameraIDs = Set(CaptureSessionManager().availableCameras().map(\.id))
          var deviceError: Error?
          do { try await applyDeviceAssignment(availableCameraIDs: cameraIDs) } catch {
            deviceError = error
          }
          await visionFeature.prepareForOutput()
          if let deviceError { throw deviceError }
        })
    } catch {
      // Save As can replace an autosaved URL while its canonical read is in flight.
      // Discard failures from that obsolete location just like successful reads.
      guard isCurrent() else { return }
      reportError(commandFailure(.reconstructRuntime, error))
    }
  }

  /// Reads the saved package and copies its models and images out of it, like Document reads.
  /// It asks for no changes first: otherwise AppKit would save the document's edits as a side
  /// effect of reading, behind the caller that compares the document with the package.
  @concurrent static func readPersistedWorkspace(at url: URL, modelCacheURL: URL)
    async throws -> WorkspaceV4Bundle
  {
    let coordinator = NSFileCoordinator()
    var coordinationError: NSError?
    var result: Result<WorkspaceV4Bundle, Error>?
    coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError)
    { source in
      result = Result { try WorkspaceBundleReaderV4(at: source).read() }
    }
    if let coordinationError { throw coordinationError }
    guard let result else { throw CocoaError(.fileReadUnknown) }
    var workspace = try result.get()
    try workspace.definition.normalizeRichTextVariableIDs()
    workspace.visionModels = try WorkspaceModelFiles.stage(
      workspace.visionModels, in: modelCacheURL)
    workspace.images = try WorkspaceImageFiles.stage(workspace.images, in: modelCacheURL)
    return workspace
  }

  private var pendingShutdownFailures: [String] = []

  func queueShutdownFailure(_ error: NSError) {
    queueShutdownFailure(
      [error.localizedDescription, error.localizedFailureReason, error.localizedRecoverySuggestion]
        .compactMap { $0 }.joined(separator: "\n\n"))
  }

  func queueShutdownFailure(_ message: String) {
    if !pendingShutdownFailures.contains(message) { pendingShutdownFailures.append(message) }
  }

  public func takeShutdownFailureForPresentation() -> String? {
    defer { pendingShutdownFailures.removeAll() }
    return pendingShutdownFailures.isEmpty ? nil : pendingShutdownFailures.joined(separator: "\n\n")
  }

  func attachWindow(_ window: NSWindow?) {
    self.window = window
    closeCoordinator.attach(to: window)
    guard let window, observedWindow !== window else { return }
    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    observedWindow = window
    closeObserver = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { Task { await self?.shutdown() } }
    }
  }

  func adoptDocumentURL(_ url: URL) {
    if let previous = document.localStateURL, previous != url {
      appletData.copyState(from: previous, to: url)
    }
    document.localStateURL = url
    if let id = document.externalID.flatMap(UUID.init(uuidString:)) {
      appletData.migrateOutputData(from: url, externalID: id)
    }
    persistenceCoordinator.setDocumentURL(url)
  }

}
