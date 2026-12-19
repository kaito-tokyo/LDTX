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
  public func classify(
    vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision, modelURL: URL
  ) async throws -> String {
    guard let visionID = WorkspaceInternalID.checked(vision.internalID, of: "Vision") else {
      throw WorkspaceRuntimeError.missingInternalID
    }
    guard let modelID = vision.modelInternalID else { throw CocoaError(.fileReadCorruptFile) }
    let context = windowRuntime.visionFeatureContext
    let service: VisionImageClassifierService
    do {
      guard
        windowRuntime.definition.visions.contains(where: {
          $0.vision == .ldtxSceneDetectorVision(vision)
        }), let url = windowRuntime.workspace.visionModels[modelID],
        url.standardizedFileURL == modelURL.standardizedFileURL
      else { throw CocoaError(.fileReadNoSuchFile) }
      guard
        let preparedService = await visionFeature.classifierService(
          modelID: modelID, url: modelURL)
      else { throw CocoaError(.fileReadNoSuchFile) }
      guard context.isCurrent() else { throw CancellationError() }
      service = preparedService
    } catch {
      guard context.isCurrent() else { throw CancellationError() }
      if !(error is CancellationError) { context.reportFailure(visionID, error) }
      throw error
    }
    return try await windowRuntime.classify(vision: vision, service: service)
  }

  func synchronizeVision() {
    guard closeRequestTask == nil, !document.isClosed else { return }
    let ids = Set(
      windowRuntime.definition.visions.compactMap {
        $0.internalID
      })
    document.visionResults = document.visionResults.filter { ids.contains($0.key) }
    document.visionFailureMessages = document.visionFailureMessages.filter {
      ids.contains($0.key)
    }
    var context = windowRuntime.visionFeatureContext
    let isCurrent = context.isCurrent
    context.isCurrent = { [weak self] in
      guard let self else { return false }
      return closeRequestTask == nil && !document.isClosed && isCurrent()
    }
    // The UI's starting status includes preparation. Vision must still prepare
    // models before the actual output service enters its starting state.
    context.isOutputActive = { [weak self] in self?.recordingSession.state.isOutputActive ?? false }
    context.reportModelPrepared = { [weak document] _ in
      document?.modelPreparationGeneration &+= 1
    }
    let reportPreparationRecovered = context.reportPreparationRecovered
    context.reportPreparationRecovered = { [weak document] id in
      reportPreparationRecovered(id)
      document?.visionFailureMessages.removeValue(forKey: id)
    }
    let reportResult = context.reportResult
    let reportFailure = context.reportFailure
    context.reportResult = { [weak document] id, output in
      reportResult(id, output)
      document?.visionResults[id] = output
      document?.visionFailureMessages.removeValue(forKey: id)
    }
    context.reportFailure = { [weak document] id, error in
      reportFailure(id, error)
      document?.visionResults.removeValue(forKey: id)
      document?.visionFailureMessages[id] = error.localizedDescription
    }
    let visions =
      windowRuntime.persistenceCoordinator.hasPersistedWorkspace
      ? windowRuntime.definition.visions : []
    // Live Transcription runs continuously from audio; the Vision feature
    // schedules the Visions that analyze Video Component frames.
    visionFeature.synchronize(
      visions: visions.filter {
        if case .liveTranscriptionVision? = $0.vision { return false }
        return true
      },
      context: context)
    liveTranscriptionFeature.synchronize(
      visions: visions, context: windowRuntime.liveTranscriptionContext(visionContext: context))
  }

  func synchronizeDeviceAssignments() {
    guard closeRequestTask == nil, !document.isClosed, !document.isOutputActive else {
      return
    }
    // Observation can update an accepting queue, but never resumes a stalled
    // queue or replays work merely because retryNumber changed.
    Task { @MainActor [weak self] in
      guard let self, !transactionalCommands.isStalled, !transactionalCommands.isRecovering else {
        return
      }
      let cameraIDs = Set(CaptureSessionManager().availableCameras().map(\.id))
      _ = await transactionalCommands.submit(
        .updateDeviceAssignment,
        validate: { [self] in try validateDeviceAssignment() },
        operation: { [self] in try await applyDeviceAssignment(availableCameraIDs: cameraIDs) })
    }
  }

  private func validateDeviceAssignment() throws {
    guard closeRequestTask == nil, !document.isClosed, !document.isOutputActive else {
      throw NSError(
        domain: "WorkspaceDeviceAssignment", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Pause output before changing device assignments."])
    }
  }

  @discardableResult
  public func updateDeviceAssignments(availableCameraIDs: Set<String>) throws -> Task<
    WorkspaceCommandOutcome, Never
  > {
    guard closeRequestTask == nil else { throw CocoaError(.userCancelled) }
    try validateDeviceAssignment()
    return Task { @MainActor [self] in
      if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
      return await transactionalCommands.submit(
        .updateDeviceAssignment,
        validate: { [self] in try validateDeviceAssignment() },
        operation: { [self] in
          try await applyDeviceAssignment(availableCameraIDs: availableCameraIDs)
        })
    }
  }

  func applyDeviceAssignment(availableCameraIDs: Set<String>) async throws {
    // Output or closure can win the race while this request is admitted or
    // queued. That is not a failure: skip without stalling the queue. Leaving
    // output synchronizes assignments again, and closure makes the work obsolete.
    guard !document.isClosed, !document.isOutputActive else { return }
    // Live Transcription follows the new assignments, and a session whose
    // audio capture failed retries with the capture this operation restarts.
    defer { synchronizeVision() }
    windowRuntime.updateRuntimes()
    // Both configurations are captured before this operation first suspends.
    // Launch the monitor task, start Capture, and join both terminal results.
    let audio = makeAudioMonitorTask(reportErrors: false)
    let capture = await withCheckedContinuation { continuation in
      windowRuntime.synchronizeCaptureInputsReportingResult(availableCameraIDs: availableCameraIDs)
      {
        continuation.resume(returning: $0)
      }
    }
    let audioResult = await audio.value
    updateAudioMonitorValues()
    updateCaptureFailures(capture.unavailableOrFailedCameraIDs, reportErrors: false)
    if let error = capture.operationError { throw error }
    if let first = capture.failures.sorted(by: { $0.key < $1.key }).first {
      throw NSError(
        domain: first.value.domain, code: first.value.code,
        userInfo: [
          NSLocalizedDescriptionKey: "Camera assignment failed.",
          NSLocalizedFailureReasonErrorKey: capture.failures.keys.sorted().joined(separator: ", "),
          NSUnderlyingErrorKey: first.value,
        ])
    }
    try audioResult.get()
  }

  public func updateProgramRuntimes() {
    windowRuntime.updateRuntimes()
  }

  public func synchronizeCaptureInputs(
    availableCameraIDs: Set<String>,
    completionHandler: @escaping @Sendable (Set<String>) -> Void
  ) {
    Task { @MainActor [self] in
      do {
        _ = await (try updateDeviceAssignments(availableCameraIDs: availableCameraIDs)).value
      } catch {
        reportError(error)
      }
      completionHandler(captureFailureIDs)
    }
  }

  func updatePeakMeterGains() {
    let audioChannels = WorkspaceV4RenderGraph.audioChannels(windowRuntime.definition)
    let programInternalID = appletData.selectedProgram(
      in: windowRuntime.definition, for: document.localStateURL)?.internalID
    let projection = programInternalID.flatMap {
      try? windowRuntime.runtimeProjection(programInternalID: $0, target: .landscape)
    }
    let portraitProjection = programInternalID.flatMap {
      try? windowRuntime.runtimeProjection(programInternalID: $0, target: .portrait)
    }
    audioCoordinator.peakMeter.updateMasterGains(
      landscapeChannels: audioChannels,
      portraitChannels: portraitProjection?.configuration.audioChannels ?? [],
      landscape: projection?.preferences ?? .init(),
      portrait: portraitProjection?.preferences ?? .init())
  }

  public func synchronizeAudioMonitor() {
    Task { @MainActor [weak self] in
      guard let self, closeRequestTask == nil else { return }
      do { try validateDeviceAssignment() } catch {
        reportError(error)
        return
      }
      if transactionalCommands.isStalled { await transactionalCommands.resumeForNewRequests() }
      _ = await transactionalCommands.submit(
        .updateDeviceAssignment,
        validate: { [self] in try validateDeviceAssignment() },
        operation: { [self] in
          try await makeAudioMonitorTask(reportErrors: false).value.get()
          updateAudioMonitorValues()
        })
    }
  }

  public func updateAudioMonitorValues() {
    guard !document.isClosed else { return }
    let local = document.localStateURL.map { appletData.state(for: $0) } ?? .init()
    let channels = WorkspaceV4RenderGraph.audioChannels(windowRuntime.definition)
    let preferences = WorkspaceV4RenderGraph.monitorPreferences(
      definition: windowRuntime.definition, preferences: document.workspacePreferences,
      volumeDecibels: local.monitorVolume ?? 0)
    audioCoordinator.monitor.updateValues(audioChannels: channels, preferences: preferences)
  }

  private func makeAudioMonitorTask(reportErrors: Bool) -> Task<Result<Void, NSError>, Never> {
    let localState = document.localStateURL.map { appletData.state(for: $0) } ?? .init()
    let audioChannels = WorkspaceV4RenderGraph.audioChannels(windowRuntime.definition)
    let audioDeviceIDs = WorkspaceRuntimeKey.coreAudioDeviceUIDs(
      of: windowRuntime.definition, physicalDeviceID: appletData.physicalDeviceID(for:))
    // Audio Input Devices and Web Widgets that capture audio share the Monitor selection.
    let monitoredKeys = Set(
      (WorkspaceInternalID.checkedIDs(
        windowRuntime.definition.audioDevices, of: "Audio Input Device", internalID: \.internalID)
        + WorkspaceV4RenderGraph.audioCapturingWebWidgetIDs(windowRuntime.definition))
        .filter { localState.monitorAudioInputDeviceInternalIDs.contains($0) }
        .map { WorkspaceRuntimeKey.key(for: $0) })
    updatePeakMeterGains()
    let preferences = WorkspaceV4RenderGraph.monitorPreferences(
      definition: windowRuntime.definition, preferences: document.workspacePreferences,
      volumeDecibels: localState.monitorVolume ?? 0)
    return audioCoordinator.restart(
      audioChannels: audioChannels,
      inputAudioDeviceMappings: audioDeviceIDs,
      programPreferences: preferences,
      inputPassthroughChannelKeys: monitoredKeys,
      shouldRemainRunning: { true },
      failureHandler: { _ in },
      errorHandler: { [weak self] error in
        guard reportErrors, let self else { return }
        // Restart completion reports orchestration errors; hardware errors arrive via status.
        reportError(error)
      })
  }
}
