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
    try await startOutput { [self] in try await recordingSession.startWithResult().get() }
  }

  /// Every failure is reported once: a rejection before the command is submitted here, and
  /// everything after that by the command queue. A start that the user cancelled is thrown
  /// without being reported.
  func startOutput(using start: @escaping @MainActor () async throws -> Void) async throws {
    do {
      try validateOutputStartAdmission()
      try await validateOutputWorkspace()
    } catch {
      reportError(commandFailure(.startOutputSession, error))
      throw error
    }
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    var began = false
    var cancellation: (any Error)?
    let result = await transactionalCommands.submit(
      .startOutputSession,
      validate: { [self] in try validateOutputStartAdmission() },
      reconcile: { [self] in
        if began { _ = await recordingSession.stopWithResult() }
      },
      operation: { [self] in
        began = true
        document.recordingState = .starting
        document.isOutputActive = true
        defer {
          document.recordingState = recordingSession.state
          document.isOutputActive = recordingSession.state.isOutputActive
        }
        windowRuntime.updateRuntimes()
        await visionFeature.prepareForOutput()
        try await validateOutputWorkspace()
        do { try await start() } catch let error as CocoaError where error.code == .userCancelled {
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

  func validateOutputWorkspace() async throws {
    guard let documentContext = workspaceDocument, let url = documentContext.fileURL,
      documentContext.workspaceSnapshot != nil, persistenceCoordinator.hasPersistedWorkspace
    else {
      throw rejectedOutputStart(
        "workspaceNotSaved", domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 1,
        "Save the Workspace before starting output.")
    }
    let disk = try await Self.readPersistedWorkspace(
      at: url, modelCacheURL: document.modelCacheURL)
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
