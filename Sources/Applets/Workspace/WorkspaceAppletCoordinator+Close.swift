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
  func validateCloseAdmission() throws {
    guard !document.isOutputActive, !recordingSession.state.isOutputActive,
      !transactionalCommands.contains(.startOutputSession)
    else {
      throw commandFailure(
        .closeWorkspace,
        NSError(
          domain: "WorkspaceClose", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Stop output before closing the Workspace."]))
    }
  }

  @discardableResult
  public func closeWorkspace() async -> WorkspaceCommandOutcome {
    await closeWorkspace(afterCleanup: {})
  }

  func closeWorkspace(
    afterCleanup: @escaping @MainActor () throws -> Void
  ) async -> WorkspaceCommandOutcome {
    if document.isClosed { return .succeeded }
    if let closeRequestTask { return await closeRequestTask.value }
    // Cancel an in-flight boundary before normal close admission rejects output-active state.
    recordingSession.cancelPendingCut()
    do { try validateCloseAdmission() } catch {
      reportError(error)
      return .rejected(error as NSError)
    }
    windowRuntime.screenCaptures.cancelPendingSelections()
    cancelOutputStartPreparation()
    document.outputDialog = nil
    outputDialogDestinations = nil
    let task = Task { @MainActor [self] in
      if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
      let result = await transactionalCommands.submit(
        .closeWorkspace,
        validate: { [self] in try validateCloseAdmission() },
        operation: { [self] in
          do {
            try await drainWorkspaceResources()
            try afterCleanup()
          } catch {
            // A failed close has no owner-release callback. Present its capture
            // failures with the cleanup cause now, and consume them before retry.
            guard let captureFailures = takeShutdownFailureForPresentation() else { throw error }
            let cause = error as NSError
            var userInfo = cause.userInfo
            userInfo[NSLocalizedFailureReasonErrorKey] = [
              cause.localizedFailureReason, captureFailures,
            ]
            .compactMap { $0 }.joined(separator: "\n\n")
            userInfo[NSUnderlyingErrorKey] = cause
            throw NSError(domain: cause.domain, code: cause.code, userInfo: userInfo)
          }
        })
      if case .succeeded = result {
        document.isClosed = true
        document.resolveOutputStart(proceed: false)
        documentConnection?.disconnect()
        closeErrorPresentation()
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        closeCoordinator.detach()
        pairedPreview.metalView.removeFromSuperview()
        let release = onShutdown
        onShutdown = nil
        outputStateDidChange?()
        release?()
      }
      closeRequestTask = nil
      return result
    }
    closeRequestTask = task
    return await task.value
  }

  public func shutdown() async {
    _ = await closeWorkspace()
  }

  static let actionLogger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceAction")

  private static let shutdownLogger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceClose")

  private func drainWorkspaceResources() async throws {
    let closeID = UUID()
    func phase(_ name: String, completed: Bool) {
      Self.shutdownLogger.notice(
        "workspace close id=\(closeID, privacy: .public) phase=\(name, privacy: .public) completed=\(completed)"
      )
    }
    // The output drains first, while the Workspace still works: its failure rejects the close
    // before anything is torn down. Everything after it cannot be undone, so a later failure
    // leaves only a retried close to finish the job.
    phase("output", completed: false)
    let stopResult = await recordingSession.stopWithResult()
    phase("output", completed: true)
    if case .failure(let error) = stopResult {
      Self.shutdownLogger.error(
        "workspace close id=\(closeID, privacy: .public) phase=output code=\(error.code)"
      )
      throw error
    }
    documentObservationTask?.cancel()
    outputObservationTask?.cancel()
    deviceAssignmentsObservationTask?.cancel()
    cameraConnectionObserver?.invalidate()
    preferencesObservationTask?.cancel()
    phase("inference", completed: false)
    await inferenceTask?.value
    phase("inference", completed: true)
    phase("preview", completed: false)
    pairedPreview.stop()
    previewRenderer.stop()
    await previewRenderer.drainDrawing()
    phase("preview", completed: true)
    phase("vision", completed: false)
    await visionFeature.stop()
    // Audio subscriptions end here, before the capture session stops.
    await liveTranscriptionFeature.stop()
    phase("vision", completed: true)
    phase("screenshots", completed: false)
    await drainScreenshotCaptures()
    phase("screenshots", completed: true)
    phase("runtime", completed: false)
    var failures = await windowRuntime.shutdownAndWait(diagnosticID: closeID)
    phase("runtime", completed: true)
    phase("capture", completed: false)
    await withCheckedContinuation { continuation in
      windowRuntime.captureSessionCoordinator.stopAndReset { continuation.resume() }
    }
    phase("capture", completed: true)
    phase("audio", completed: false)
    await audioCoordinator.stopAndReset()
    phase("audio", completed: true)
    if !windowRuntime.captureSessionCoordinator.isFullyStopped()
      || !audioCoordinator.isFullyStopped()
    {
      Self.shutdownLogger.error(
        "workspace close id=\(closeID, privacy: .public) phase=verification code=2")
      failures.append(
        NSError(
          domain: "WorkspaceClose", code: 2,
          userInfo: [NSLocalizedDescriptionKey: "Workspace resources have not finished stopping."]))
    }
    // Keep the first cause for the Close command and present the remaining
    // failures with it, alongside any screenshot errors from this drain.
    if let first = failures.first {
      for error in failures.dropFirst() { queueShutdownFailure(error) }
      throw first
    }
  }
}
