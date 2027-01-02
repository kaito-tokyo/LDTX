// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel

extension WorkspaceRuntimeActions {
  @MainActor public func inferSelectedVision(
    document: WorkspaceDocument, documentContext: (any WorkspaceDocumentContext)?,
    runtimeWorkspace: @escaping () -> WorkspaceV4Bundle?
  ) async {
    guard !document.isClosed, !document.isInferring,
      let request = document.inferenceRequest(
        documentContext: documentContext, workspace: runtimeWorkspace())
    else { return }
    guard let id = WorkspaceInternalID.checked(request.vision.internalID, of: "Vision") else {
      return
    }
    let editingVision = document.workspaceDefinition.visions.first { $0.internalID == id }
    func isCurrent() -> Bool {
      guard !document.isClosed,
        let current = document.inferenceRequest(
          documentContext: documentContext, workspace: runtimeWorkspace())
      else { return false }
      return current.vision == request.vision && current.url == request.url
        && document.workspaceDefinition.visions.first { $0.internalID == id } == editingVision
    }
    document.isInferring = true
    document.visionResults.removeValue(forKey: id)
    document.visionFailureMessages.removeValue(forKey: id)
    defer { document.isInferring = false }
    do {
      let result = try await classify(vision: request.vision, modelURL: request.url)
      guard isCurrent() else { return }
      document.visionResults[id] = result
    } catch is CancellationError {
      return
    } catch {
      guard isCurrent() else { return }
      document.visionFailureMessages[id] = error.localizedDescription
    }
  }

  @MainActor public func toggleOutput(
    document: WorkspaceDocument, documentContext: (any WorkspaceDocumentContext)?,
    start: (@MainActor () async throws -> Void)? = nil
  ) async {
    guard
      WorkspaceOutputControls(
        document: document, hasSavedURL: documentContext?.fileURL != nil
      ).startPauseEnabled
    else { return }
    let state = document.recordingState
    if state == .recording {
      await pauseOutput()
    } else {
      do {
        if let start {
          try await start()
        } else {
          try await startOutput(requestedSettings: document.workspaceOutputSettings)
        }
      } catch {
        let error = error as NSError
        // The user cancelled the start, for example at a warning; there is nothing to report.
        guard !(error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError) else {
          return
        }
        document.outputFailureMessage = error.localizedDescription
      }
    }
  }
}

/// Shared toolbar and hardware-button admission. Runtime operations still revalidate.
public struct WorkspaceOutputControls: Equatable, Sendable {
  public let stopEnabled: Bool
  public let startPauseEnabled: Bool
  public let screenshotEnabled: Bool
  public let showsPause: Bool

  public func state(for action: WorkspaceAction, hasRecording: Bool) -> WorkspaceActionState {
    let enabled: Bool
    switch action {
    case .stopOutput: enabled = stopEnabled
    case .startPauseOutput: enabled = startPauseEnabled
    case .captureScreenshots: enabled = screenshotEnabled
    case .showRecordingInFinder: enabled = screenshotEnabled && hasRecording
    }
    return .init(isEnabled: enabled, showsPause: showsPause)
  }

  @MainActor public init(
    document: WorkspaceDocument, hasSavedURL: Bool, isClosing: Bool = false
  ) {
    let state = document.recordingState
    let available = !document.isClosed && !isClosing
    let outputAvailable = available && document.outputDialog == nil
    stopEnabled = outputAvailable && state.canStop
    startPauseEnabled =
      outputAvailable
      && ((state.canStart && hasSavedURL) || state == .recording)
    screenshotEnabled = available
    showsPause = state == .recording
  }
}
