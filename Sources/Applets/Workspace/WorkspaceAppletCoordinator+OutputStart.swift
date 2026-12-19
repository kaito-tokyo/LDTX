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
    try validateOutputStartAdmission()
    try await validateOutputWorkspace()
    if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
    var began = false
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
        try await recordingSession.startWithResult().get()
      })
    switch result {
    case .succeeded: return
    case .failed(let error), .rejected(let error): throw error
    }
  }

  private func validateOutputStartAdmission() throws {
    guard closeRequestTask == nil, !document.isClosed, !document.isOutputActive,
      recordingSession.state.canStart, !transactionalCommands.contains(.startOutputSession)
    else {
      throw NSError(
        domain: "WorkspaceOutput", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Output is already active or transitioning."])
    }
    let output = windowRuntime.workspace.outputSettings
    guard
      (output.recordingEnabled == true
        && (output.recordingSettings?.recordsLandscape == true
          || output.recordingSettings?.recordsPortrait == true))
        || output.youtubeEnabled == true || output.twitchEnabled == true
    else {
      throw NSError(
        domain: "WorkspaceOutput", code: 2,
        userInfo: [
          NSLocalizedDescriptionKey: "Enable recording or streaming before starting output."
        ])
    }
    guard
      let programID = appletData.selectedProgram(
        in: windowRuntime.definition, for: document.localStateURL)?.internalID
    else {
      throw NSError(
        domain: "WorkspaceOutput", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "Select a Program before starting output."])
    }
    _ = try validatedProgramSelectionURL(internalID: programID)
  }

  func validateOutputWorkspace() async throws {
    guard let documentContext = workspaceDocument, let url = documentContext.fileURL,
      documentContext.workspaceSnapshot != nil, persistenceCoordinator.hasPersistedWorkspace
    else {
      throw NSError(
        domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Save the Workspace before starting output."])
    }
    let disk = try await Self.readPersistedWorkspace(
      at: url, modelCacheURL: document.modelCacheURL)
    let runtime = windowRuntime.workspace
    func matches(_ workspace: WorkspaceV4Bundle) -> Bool {
      workspace.definition == disk.definition && workspace.preferences == disk.preferences
        && workspace.outputSettings == disk.outputSettings
        && workspace.definitionExternalID == disk.definitionExternalID
        && workspace.preferencesExternalID == disk.preferencesExternalID
        && workspace.outputSettingsExternalID == disk.outputSettingsExternalID
        && Set(workspace.visionModels.keys) == Set(disk.visionModels.keys)
        && Set(workspace.images.keys) == Set(disk.images.keys)
    }
    guard documentContext.fileURL == url, let snapshot = documentContext.workspaceSnapshot,
      matches(snapshot), matches(runtime)
    else {
      throw NSError(
        domain: "tokyo.kaito.ldtx.WorkspaceOutput", code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "The document, runtime, and saved Workspace must match before starting output. Wait for saving to finish or save the Workspace again."
        ])
    }
  }
}
