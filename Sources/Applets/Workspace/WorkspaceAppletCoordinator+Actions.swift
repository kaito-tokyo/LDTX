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
    !isClosing && !document.isClosed && recordingSession.canCutRecording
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
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    return await transactionalCommands.submit(
      .cutRecording,
      validate: { [self] in try validateOutputStop() },
      operation: { [self] in
        // A Stop or Close may have arrived while this Cut waited in the queue.
        guard !isClosing, !transactionalCommands.contains(.stopOutputSession)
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
    case .stopOutput: await stopOutput()
    case .startPauseOutput:
      await toggleOutput(document: document, documentContext: workspaceDocument)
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
      if isClosing {
        let error = error as NSError
        queueShutdownFailure(
          [
            error.localizedDescription, error.localizedFailureReason,
            error.localizedRecoverySuggestion,
          ]
          .compactMap { $0 }.joined(separator: "\n\n"))
      }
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

  public var latestRecordingBundleURL: URL? {
    recordingSession.latestRecordingBundleURL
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
