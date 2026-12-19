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
  public func removeProgram(internalID: Int64, undoManager: UndoManager? = nil) throws {
    guard !document.isClosed, closeRequestTask == nil, !document.isOutputActive else {
      throw NSError(
        domain: "WorkspaceProgramDeletion", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey: "Programs cannot be deleted during output or shutdown."
        ])
    }
    try windowRuntime.removeProgram(internalID: internalID, applyRuntimeChanges: false) {
      workspace in
      self.document.replaceEditingWorkspace(workspace, undoManager: undoManager)
    }
  }

  @discardableResult
  public func selectProgram(internalID: Int64) throws -> Task<WorkspaceCommandQueue.Outcome, Never>
  {
    do {
      _ = try validatedProgramSelectionURL(internalID: internalID)
    } catch {
      throw commandFailure(.switchProgram, error)
    }
    return Task { @MainActor [self] in
      // A new explicit user request can reopen admission, but never reuses any
      // item invalidated by the previous Stall.
      if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
      return await transactionalCommands.submit(
        .switchProgram,
        validate: { [self] in _ = try validatedProgramSelectionURL(internalID: internalID) },
        operation: { [self] in try await applyProgramSelection(internalID: internalID) })
    }
  }

  public var programSelectionState: WorkspaceCommandState<Int64?> {
    let selected = document.localStateURL.flatMap {
      appletData.state(for: $0).selectedProgramInternalID
    }
    let programs = document.workspaceDefinition.programs
    return .init(
      value: (programs.first { $0.internalID == selected } ?? programs.first)?.internalID,
      retryNumber: transactionalCommands.retryNumber)
  }

  func validatedProgramSelectionURL(internalID: Int64, admitted: Bool = false) throws -> URL {
    guard let documentContext = workspaceDocument else {
      throw NSError(
        domain: "WorkspaceProgramSelection", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "The Workspace document is unavailable."])
    }
    guard admitted || closeRequestTask == nil, !document.isClosed,
      recordingSession.state.canSelectProgram
    else {
      throw NSError(
        domain: "WorkspaceProgramSelection", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey: "Program selection is unavailable during an output transition."
        ])
    }
    guard
      document.workspaceDefinition.programs.contains(where: { $0.internalID == internalID }),
      let url = documentContext.fileURL ?? document.localStateURL
    else {
      throw NSError(
        domain: "WorkspaceProgramSelection", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "The selected Program is unavailable."])
    }
    if persistenceCoordinator.hasPersistedWorkspace,
      windowRuntime.definition.programs.contains(where: { $0.internalID == internalID })
    {
      for target in [WorkspaceCanvasTarget.landscape, .portrait] {
        let canvas = try WorkspaceProgramCanvasSnapshot(
          definition: windowRuntime.definition,
          preferences: windowRuntime.preferences, programInternalID: internalID, target: target)
        _ = try WorkspaceV4RenderGraph(
          definition: windowRuntime.definition, canvas: canvas,
          variableStore: windowRuntime.variableStore)
      }
    }
    return url
  }

  private func applyProgramSelection(internalID: Int64) async throws {
    let url = try validatedProgramSelectionURL(internalID: internalID, admitted: true)
    if !persistenceCoordinator.hasPersistedWorkspace
      || !windowRuntime.definition.programs.contains(where: { $0.internalID == internalID })
    {
      appletData.updateState(for: url) { $0.selectedProgramInternalID = internalID }
      return
    }
    let previousSelection = appletData.state(for: url).selectedProgramInternalID
    do {
      for target in [WorkspaceCanvasTarget.landscape, .portrait] {
        _ = try windowRuntime.runtimeProjection(programInternalID: internalID, target: target)
      }
      appletData.updateState(for: url) { $0.selectedProgramInternalID = internalID }
      windowRuntime.updateRuntimes()
      try await recordingSession.reconfigureProgramOutputAndWait()
      // Selection does not change the Workspace-wide device or Vision inventory.
      // Only the peak-meter projection changes; do not restart input resources.
      updatePeakMeterGains()
    } catch {
      // Repair only selection and its projections after application began.
      // Preserve edits and output failure/finalization; never restart output.
      appletData.updateState(for: url) { $0.selectedProgramInternalID = previousSelection }
      windowRuntime.updateRuntimes()
      throw error
    }
  }
}
