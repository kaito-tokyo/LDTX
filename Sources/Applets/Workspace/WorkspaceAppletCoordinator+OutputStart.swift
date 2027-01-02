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
  public func startOutput() async throws {
    try await startOutput(requestedSettings: document.workspaceOutputSettings)
  }

  public func startOutput(requestedSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4)
    async throws
  {
    try await startOutput(requestedSettings: requestedSettings, using: nil)
  }

  /// Every failure is reported once: a rejection before the command is submitted here, a failed
  /// save by AppKit, and everything after that by the command queue. A start that the user
  /// cancelled is thrown without being reported.
  ///
  /// Output starts from the saved Workspace, so unsaved changes are saved first.
  func startOutput(
    requestedSettings settings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4? = nil,
    confirmedDestinations: WorkspaceV4RecordingSession.OutputDestinations? = nil,
    using start: (@MainActor () async throws -> Void)?
  ) async throws {
    guard !outputStartInFlight, document.outputDialog == nil else {
      throw CocoaError(.userCancelled)
    }
    outputStartInFlight = true
    let preparation = UUID()
    outputStartPreparation = preparation
    let requestedSettings = settings ?? document.workspaceOutputSettings
    let requestedDestinations: WorkspaceV4RecordingSession.OutputDestinations
    var attemptedStart = false
    defer {
      if !attemptedStart, document.recordingState == .starting {
        document.recordingState = recordingSession.state
      }
      outputStartPreparation = nil
      outputStartInFlight = false
    }
    do {
      // Reject a stale sheet before saving changes or preparing any outputs.
      try validateOutputSettings(requestedSettings, includingRuntime: false)
      try validateOutputStartAdmission()
      requestedDestinations = try recordingSession.outputDestinations(
        for: requestedSettings, matching: confirmedDestinations)
      _ = try savedWorkspaceURL()
      // Offer Stop throughout preparation, including the first read of an
      // unchanged package. The session itself stays idle or paused until admission.
      document.recordingState = .starting
      if hasUnsavedChanges { try await saveChangesForOutput(preparation) }
      try await validateOutputWorkspace()
    } catch let error as CocoaError where error.code == .userCancelled {
      throw error
    } catch let error as WorkspaceNotSavedForOutputError {
      throw error
    } catch {
      // A late read failure belongs to the cancelled attempt.
      try checkOutputStartPreparation(preparation)
      reportError(commandFailure(.startOutputSession, error))
      throw error
    }
    try checkOutputStartPreparation(preparation)
    if transactionalCommands.isStalled {
      await transactionalCommands.resumeForNewRequests()
      try checkOutputStartPreparation(preparation)
    }
    // Admission can wait for queue recovery. Once admitted, Stop queues behind Start.
    var cancellation: (any Error)?
    let result = await transactionalCommands.submit(
      .startOutputSession,
      validate: { [self] in
        try checkOutputStartPreparation(preparation)
        try validateOutputStartAdmission()
      },
      reconcile: { [self] in
        // Preparation can fail while Resume still owns an untouched paused session.
        if attemptedStart, recordingSession.state != .paused {
          _ = await recordingSession.stopWithResult()
        }
      },
      operation: { [self] in
        document.recordingState = .starting
        document.isOutputActive = true
        defer {
          document.recordingState = recordingSession.state
          document.isOutputActive = recordingSession.state.isOutputActive
        }
        windowRuntime.updateRuntimes()
        await visionFeature.prepareForOutput()
        try await validateOutputWorkspace()
        // An external edit during preparation must not swap the confirmed
        // destinations or change an Enhanced start to one without a plan sheet.
        try validateOutputSettings(requestedSettings, includingRuntime: true)
        _ = try recordingSession.outputDestinations(
          for: requestedSettings, matching: requestedDestinations)
        attemptedStart = true
        do {
          if let start {
            try await start()
          } else {
            try await recordingSession.startWithResult(
              confirmedDestinations: requestedDestinations
            ).get()
          }
        } catch let error as CocoaError where error.code == .userCancelled {
          // The user's choice is not a failure of the command: failing it would present an
          // error and discard the commands behind it, such as the Stop that cancelled.
          cancellation = error
        }
      })
    switch result {
    case .succeeded:
      if let cancellation { throw cancellation }
    case .failed(let error), .rejected(let error): throw error
    }
  }

  /// The log names the check that failed, because the public error diagnostic redacts these
  /// domains and leaves only their codes.
  private func rejectedOutputStart(_ reason: String, domain: String, code: Int, _ message: String)
    -> NSError
  {
    Self.actionLogger.notice("output start rejected reason=\(reason, privacy: .public)")
    return NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private func validateOutputSettings(
    _ requested: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4, includingRuntime: Bool
  ) throws {
    guard document.workspaceOutputSettings == requested,
      !includingRuntime || windowRuntime.workspace.outputSettings == requested
    else {
      Self.actionLogger.notice("output start rejected reason=outputSettingsChanged")
      throw WorkspaceV4RecordingSession.outputSettingsChanged
    }
  }

  private func validateOutputStartAdmission() throws {
    guard closeRequestTask == nil, !document.isClosed, !document.isOutputActive,
      recordingSession.state.canStart, !transactionalCommands.contains(.startOutputSession)
    else {
      throw rejectedOutputStart(
        "outputNotIdle", domain: "WorkspaceOutput", code: 1,
        "Output is already active or transitioning.")
    }
    let output = windowRuntime.workspace.outputSettings
    guard
      (output.recordingEnabled == true
        && (output.recordingSettings?.recordsLandscape == true
          || output.recordingSettings?.recordsPortrait == true))
        || output.youtubeEnabled == true || output.twitchEnabled == true
    else {
      throw rejectedOutputStart(
        "outputDisabled", domain: "WorkspaceOutput", code: 2,
        "Enable recording or streaming before starting output.")
    }
    guard
      let programID = appletData.selectedProgram(
        in: windowRuntime.definition, for: document.localStateURL)?.internalID
    else {
      throw rejectedOutputStart(
        "programNotSelected", domain: "WorkspaceOutput", code: 3,
        "Select a Program before starting output.")
    }
    _ = try validatedProgramSelectionURL(internalID: programID)
  }

  /// The location of a Workspace that has been saved and adopted at least once.
  private func savedWorkspaceURL() throws -> URL {
    guard let documentContext = workspaceDocument, let url = documentContext.fileURL,
      documentContext.workspaceSnapshot != nil, persistenceCoordinator.hasPersistedWorkspace
    else {
      throw rejectedOutputStart(
        "workspaceNotSaved", domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 1,
        "Save the Workspace before starting output.")
    }
    return url
  }

  /// Whether the document differs from the Workspace last read from disk. A new model or image
  /// always gets a new ID in the definition.
  private var hasUnsavedChanges: Bool {
    guard let saved = workspaceDocument?.workspaceSnapshot else { return false }
    let current = document.workspace
    return current.definition != saved.definition || current.preferences != saved.preferences
      || current.outputSettings != saved.outputSettings || current.launcher != saved.launcher
      || current.definitionExternalID != saved.definitionExternalID
      || current.preferencesExternalID != saved.preferencesExternalID
      || current.outputSettingsExternalID != saved.outputSettingsExternalID
  }

  /// Saves the unsaved changes, and returns once the runtime has adopted the saved Workspace.
  /// Throws `CocoaError.userCancelled` when output is stopped or the Workspace is closed in the
  /// meantime.
  private func saveChangesForOutput(_ preparation: UUID) async throws {
    let didSave = try await saveDocumentForOutput()
    try checkOutputStartPreparation(preparation)
    guard didSave else {
      Self.actionLogger.notice("output start stopped because the Workspace was not saved")
      throw WorkspaceNotSavedForOutputError()
    }
    await refreshPersistedWorkspace(userInitiated: true)
    try checkOutputStartPreparation(preparation)
  }

  private func checkOutputStartPreparation(_ preparation: UUID) throws {
    guard outputStartPreparation == preparation else { throw CocoaError(.userCancelled) }
  }

  /// Let an in-progress save or read finish, but prevent it from starting output.
  func cancelOutputStartPreparation() {
    outputStartPreparation = nil
  }

  func validateOutputWorkspace() async throws {
    let url = try savedWorkspaceURL()
    guard let documentContext = workspaceDocument else { throw CocoaError(.userCancelled) }
    let disk = try await readWorkspaceForOutput(url, document.modelCacheURL)
    let runtime = windowRuntime.workspace
    /// The parts of a Workspace that differ from the saved one, by fixed names safe to log.
    func mismatches(_ workspace: WorkspaceV4Bundle) -> [String] {
      [
        ("definition", workspace.definition == disk.definition),
        ("preferences", workspace.preferences == disk.preferences),
        ("outputSettings", workspace.outputSettings == disk.outputSettings),
        ("definitionID", workspace.definitionExternalID == disk.definitionExternalID),
        ("preferencesID", workspace.preferencesExternalID == disk.preferencesExternalID),
        ("outputSettingsID", workspace.outputSettingsExternalID == disk.outputSettingsExternalID),
        ("visionModels", Set(workspace.visionModels.keys) == Set(disk.visionModels.keys)),
        ("images", Set(workspace.images.keys) == Set(disk.images.keys)),
      ].compactMap { $0.1 ? nil : $0.0 }
    }
    let isSameFile = documentContext.fileURL == url
    let documentMismatches =
      documentContext.workspaceSnapshot.map(mismatches) ?? ["snapshotUnavailable"]
    let runtimeMismatches = mismatches(runtime)
    guard isSameFile, documentMismatches.isEmpty, runtimeMismatches.isEmpty else {
      Self.actionLogger.notice(
        "output start workspace mismatch sameFile=\(isSameFile, privacy: .public) document=\(documentMismatches.joined(separator: ","), privacy: .public) runtime=\(runtimeMismatches.joined(separator: ","), privacy: .public)"
      )
      throw rejectedOutputStart(
        "workspaceMismatch", domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 2,
        "The document, runtime, and saved Workspace must match before starting output. Wait for saving to finish or save the Workspace again."
      )
    }
  }
}

/// AppKit has already told the user why saving failed or let them cancel it, so this only stays in
/// the issue list.
private struct WorkspaceNotSavedForOutputError: LocalizedError {
  var errorDescription: String? { "The Workspace was not saved, so output did not start." }
}
