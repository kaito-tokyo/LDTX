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
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletUI
import MetalKit
import OSLog
import Observation
import SwiftUI

extension WorkspaceAppletCoordinator {
  public func pauseOutput() async {
    recordingSession.cancelPendingCut()
    guard recordingSession.state == .recording else { return }
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    _ = await transactionalCommands.submit(
      .stopOutputSession,
      validate: { [self] in try validateOutputStop() },
      operation: { [self] in try await recordingSession.pauseWithResult().get() })
  }

  public func stopOutput() async {
    cancelOutputStartPreparation()
    document.resolveOutputStart(proceed: false)
    recordingSession.cancelPendingCut()
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    _ = await transactionalCommands.submit(
      .stopOutputSession,
      validate: { [self] in try validateOutputStop() },
      operation: { [self] in try await recordingSession.stopWithResult().get() })
  }

  private func validateOutputStop() throws {
    guard closeRequestTask == nil, !document.isClosed else {
      throw NSError(
        domain: "WorkspaceOutput", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The Workspace is closing."])
    }
  }

  public func updateMixPreferences() {
    recordingSession.updateMixPreferences()
  }

  public var isClosing: Bool { closeRequestTask != nil }

  public var canCutRecording: Bool {
    !isClosing && !document.isClosed && document.outputDialog == nil
      && recordingSession.canCutRecording
      && !transactionalCommands.contains(.cutRecording)
      && !transactionalCommands.contains(.stopOutputSession)
  }

  public func cutRecording() async {
    guard canCutRecording else { return }
    _ = await cutRecording { [self] in try await recordingSession.cutWithResult().get() }
  }

  @discardableResult
  func cutRecording(using cut: @escaping @MainActor () async throws -> Void) async
    -> WorkspaceCommandOutcome
  {
    let requestedState = recordingSession.state
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    return await transactionalCommands.submit(
      .cutRecording,
      validate: { [self] in try validateOutputStop() },
      operation: { [self] in
        // Stop or Close can supersede a queued Cut.
        guard !isClosing, recordingSession.state == requestedState,
          !transactionalCommands.contains(.stopOutputSession)
        else { return }
        try await cut()
      })
  }

  public func actionState(_ action: WorkspaceAction) -> WorkspaceActionState {
    let controls = WorkspaceOutputControls(
      document: document, hasSavedURL: workspaceDocument?.fileURL != nil,
      isClosing: closeRequestTask != nil)
    return controls.state(for: action, hasRecording: latestRecordingBundleURL != nil)
  }

  @discardableResult
  public func perform(_ action: WorkspaceAction) async -> [WorkspaceScreenshot]? {
    guard actionState(action).isEnabled else { return nil }
    switch action {
    case .stopOutput, .startPauseOutput:
      await requestOutputCommand(action)
    case .captureScreenshots:
      do { return try await captureScreenshots() } catch {
        // A closing capture is retained for application-level presentation.
        if !isClosing { reportError(error) }
      }
    case .showRecordingInFinder:
      let url = latestRecordingBundleURL
      Self.actionLogger.notice(
        "show recording in Finder hasRecording=\(url != nil, privacy: .public) exists=\(url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false, privacy: .public)"
      )
      if let url {
        NSWorkspace.shared.activateFileViewerSelecting([url])
      }
    }
    return nil
  }

  private func requestOutputCommand(_ action: WorkspaceAction) async {
    let command: WorkspaceOutputCommand
    if action == .stopOutput {
      command = .stop
    } else if document.recordingState == .recording {
      command = .pause
    } else {
      guard !outputStartInFlight else { return }
      command = document.recordingState == .paused ? .resume : .start
      let settings = document.workspaceOutputSettings
      if settings.twitchEnabled == true
        && settings.twitchSettings?.mode?.usesEnhancedBroadcasting == true
      {
        // The plan sheet is the confirmation for Enhanced Broadcasting and Dual Format.
        await toggleOutput(document: document, documentContext: workspaceDocument) { [self] in
          try await startOutput(requestedSettings: settings)
        }
        return
      }
      do {
        outputDialogDestinations = try recordingSession.outputDestinations(for: settings)
      } catch {
        reportError(commandFailure(.startOutputSession, error))
        document.outputFailureMessage = error.localizedDescription
        return
      }
    }
    document.outputDialog = .init(command, settings: document.workspaceOutputSettings)
  }

  func resolveOutputDialog(_ dialog: WorkspaceOutputDialog, proceed: Bool) async {
    guard document.outputDialog?.id == dialog.id, !document.isClosed, !isClosing else { return }
    let destinations = outputDialogDestinations
    outputDialogDestinations = nil
    document.outputDialog = nil
    let command = dialog.command
    guard proceed, command.isEnabled(in: self) else { return }
    switch command {
    case .stop: await stopOutput()
    case .pause: await pauseOutput()
    case .start, .resume:
      guard let destinations else { return }
      await toggleOutput(document: document, documentContext: workspaceDocument) { [self] in
        try await startOutput(
          requestedSettings: dialog.settings, confirmedDestinations: destinations, using: nil)
      }
    }
  }

  public func captureScreenshots() async throws -> [WorkspaceScreenshot] {
    try await captureScreenshots { try await self.recordingSession.captureScreenshots() }
  }

  func captureScreenshots(
    using capture: @MainActor () async throws -> [WorkspaceScreenshot]
  ) async throws -> [WorkspaceScreenshot] {
    guard !isClosing, !document.isClosed else {
      throw NSError(
        domain: "WorkspaceScreenshot", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The Workspace is closing."])
    }
    pendingScreenshotCount += 1
    defer {
      pendingScreenshotCount -= 1
      if pendingScreenshotCount == 0 {
        let waiters = screenshotDrainWaiters
        screenshotDrainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
      }
    }
    let screenshots: [WorkspaceScreenshot]
    do {
      screenshots = try await capture()
    } catch {
      if isClosing { queueShutdownFailure(error as NSError) }
      throw error
    }
    if !screenshots.isEmpty { screenshotsDidSave?(screenshots) }
    return screenshots
  }

  // Close admission is already shut. Wait through result/error propagation and
  // the success callback, including global captures accepted while output is idle.
  func drainScreenshotCaptures() async {
    guard pendingScreenshotCount > 0 else { return }
    await withCheckedContinuation { screenshotDrainWaiters.append($0) }
  }

  public func openScreenshotsDirectory() {
    if let url = recordingSession.screenshotsDirectory {
      NSWorkspace.shared.open(url)
    }
  }

  public func openLauncherEntry(_ entry: WorkspaceLauncherEntry) {
    let workspace = NSWorkspace.shared
    let applicationURL = entry.applicationBundleIdentifier.flatMap {
      workspace.urlForApplication(withBundleIdentifier: $0)
    }
    if entry.opensApplicationOnly {
      openLauncherApplication(entry, at: applicationURL)
      return
    }
    guard let url = entry.openableURL else {
      reportError(WorkspaceLauncherOpenError(name: entry.name, isInvalidURL: true))
      return
    }
    guard let applicationURL else {
      if !workspace.open(url) { reportError(WorkspaceLauncherOpenError(name: entry.name)) }
      return
    }
    let name = entry.name
    workspace.open(
      [url], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration()
    ) { [weak self] _, error in
      guard let error else { return }
      Task { @MainActor [weak self] in
        self?.reportError(WorkspaceLauncherOpenError(name: name, underlyingError: error))
      }
    }
  }

  /// Opens the application of an entry that has no URL. Without a URL there is no default
  /// application to fall back to, so an application that is not installed is an error.
  private func openLauncherApplication(_ entry: WorkspaceLauncherEntry, at applicationURL: URL?) {
    guard let applicationURL else {
      reportError(WorkspaceLauncherOpenError(name: entry.name, isApplicationMissing: true))
      return
    }
    let name = entry.name
    NSWorkspace.shared.openApplication(
      at: applicationURL, configuration: NSWorkspace.OpenConfiguration()
    ) { [weak self] _, error in
      guard let error else { return }
      Task { @MainActor [weak self] in
        self?.reportError(WorkspaceLauncherOpenError(name: name, underlyingError: error))
      }
    }
  }

  public var latestRecordingBundleURL: URL? {
    recordingSession.latestRecordingBundleURL
  }

  public var outputScreenInputs: [(id: Int64, name: String?)] {
    guard document.isOutputActive, let saved = persistenceCoordinator.persistedWorkspace else {
      return []
    }
    return saved.definition.videoComponents.compactMap { component in
      guard let id = component.internalID,
        windowRuntime.screenCaptures.savedSettings(for: id) != nil
      else { return nil }
      return (id, component.displayName)
    }
  }

  public func screenCaptureStatus(_ id: Int64) -> WorkspaceScreenCaptureStatus? {
    let pool = windowRuntime.screenCaptures
    guard !isClosing, !document.isClosed, persistenceCoordinator.hasPersistedWorkspace,
      pool.savedSettings(for: id) != nil
    else { return nil }
    let state: WorkspaceScreenCaptureStatus.State
    if pool.isSelecting(id) {
      let current = pool.state(for: id)
      state = current == .capturing || current == .unavailable ? .changingContent : .selecting
    } else {
      switch pool.state(for: id) {
      case .unselected: state = .unselected
      case .selecting: state = .selecting
      case .starting: state = .starting
      case .capturing: state = .capturing
      case .unavailable: state = .unavailable
      case .failed(let message): state = .failed(message)
      }
    }
    return .init(
      state: state, resolution: pool.resolution(for: id), captureError: pool.captureErrors[id],
      selectionError: pool.selectionErrors[id], timing: pool.timing(for: id))
  }

  public func selectScreenContent(_ id: Int64) -> Bool {
    guard screenCaptureStatus(id) != nil,
      let component = document.workspaceDefinition.videoComponents.first(where: {
        $0.internalID == id
      })
    else { return false }
    switch component.videoComponent {
    case .screenCaptureVideo, .directScreenCaptureVideo: break
    default: return false
    }
    return windowRuntime.screenCaptures.select(id) { [weak self] error in
      guard let self, !isClosing else { return }
      reportError(error)
    }
  }

  public func stopScreenCapture(_ id: Int64) {
    windowRuntime.screenCaptures.stop(id)
  }

  public func webWidgetStatus(internalID: Int64) -> WorkspaceWebWidgetStatus? {
    switch windowRuntime.webWidgets.status(named: WorkspaceRuntimeKey.key(for: internalID)) {
    case .loading: .loading
    case .running: .running
    case .retrying(let failures): .retrying(failures: failures)
    case .failedToStart(let message): .failedToStart(message: message)
    case nil: nil
    }
  }

  public func reloadWebWidget(internalID: Int64) {
    windowRuntime.webWidgets.reload(named: WorkspaceRuntimeKey.key(for: internalID))
  }

  public var hasWebWidgets: Bool { windowRuntime.webWidgets.hasRuntimes }

  public func reloadAllWebWidgets() {
    windowRuntime.webWidgets.reloadAll()
  }
}

/// A launcher entry could not be opened.
struct WorkspaceLauncherOpenError: LocalizedError, CustomNSError {
  let name: String
  var isInvalidURL = false
  var isApplicationMissing = false
  var underlyingError: (any Error)?

  var errorDescription: String? {
    name.isEmpty
      ? String(localized: "The launcher link could not be opened.")
      : String(localized: "“\(name)” could not be opened.")
  }

  var failureReason: String? {
    if isInvalidURL {
      return String(
        localized: "The link must be an http or https URL, or empty to open only the application.")
    }
    if isApplicationMissing {
      return String(localized: "The application is not installed.")
    }
    return nil
  }

  var errorUserInfo: [String: Any] {
    var userInfo: [String: Any] = [:]
    if let underlyingError { userInfo[NSUnderlyingErrorKey] = underlyingError as NSError }
    return userInfo
  }
}
