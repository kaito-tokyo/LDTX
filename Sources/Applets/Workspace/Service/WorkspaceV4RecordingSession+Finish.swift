// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFAudio
import AVFoundation
import CoreImage
import Foundation
import LDTXBackgroundSegmentation
import LDTXCapture
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXRecording
import LDTXTaskQueue
import LDTXTwitchEnhancedBroadcasting
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import OSLog
import Observation
import Synchronization

extension WorkspaceV4RecordingSession {
  public func pause() async { _ = await pauseWithResult() }

  public func pauseWithResult() async -> Result<Void, NSError> {
    guard state == .recording else { return .success(()) }
    return await finishOutput(pausing: true)
  }

  public func stop() async { _ = await stopWithResult() }

  public func stopWithResult() async -> Result<Void, NSError> {
    if state == .paused {
      state = .idle
      return .success(())
    }
    let result = await finishOutput(pausing: false)
    // A stop that joined Pause must also leave the session idle.
    if state == .paused { state = .idle }
    return result
  }

  private func finishOutput(pausing: Bool) async -> Result<Void, NSError> {
    if let stoppingTask { return await stoppingTask.value }
    guard state == .starting || state == .recording || isFailed else { return .success(()) }
    // A previously reported failure must not make every later Workspace close fail.
    // The first cleanup already drained these resources and retained its diagnostics.
    if isFailed, hasCompletedOutputCleanup {
      return .success(())
    }
    return await beginFinishingOutput(pausing: pausing, priorFailure: nil).value
  }

  func beginFinishingOutput(pausing: Bool, priorFailure: (any Error)?) -> Task<
    Result<Void, NSError>, Never
  > {
    // Lock out another request before the task reaches its first suspension.
    cleanupPriorFailureMessage = failureMessage
    if let priorFailure { recordFailure(priorFailure, phase: .output) }
    state = pausing ? .pausing : .stopping
    let task = Task { @MainActor in
      let result = await finishStopping(pausing: pausing)
      stoppingTask = nil
      return result
    }
    stoppingTask = task
    return task
  }

  private func finishStopping(pausing: Bool) async -> Result<Void, NSError> {
    cancelPendingCut()
    if isCutPending {
      await withCheckedContinuation { cutDrainWaiters.append($0) }
    }
    windowRuntime.visionArchivePackageURL = nil
    windowRuntime.visionArchiveHandler = nil
    windowRuntime.visionArchiveTimedHandler = nil
    windowRuntime.visionArchiveTimelineProvider = nil
    cleanupPhase("active-output", completed: false)
    if let activeSession { await stop(activeSession) }
    cleanupPhase("active-output", completed: true)
    cleanupPhase("subscriptions", completed: false)
    await unsubscribeAndDrain()
    recordMediaCore.enqueueRollbackPendingCut()
    if case .failure(let error) = await recordMediaCore.closeAndDrain() {
      recordFailure(error, phase: .output)
      recordService?.abandonAfterMediaDrainTimeout()
    }
    cleanupPhase("subscriptions", completed: true)
    // Disconnect the live streams before recording finalization, which can take
    // a while and has no bearing on what viewers receive. Finish both at once, so a
    // reconnecting YouTube does not keep Twitch live.
    let twitchService = twitchRTMPSService
    let twitchMultitrack = twitchMultitrackService
    async let twitchResult: Result<Void, any Error>? = twitchService?.finish()
    async let twitchMultitrackResult: Result<Void, any Error>? = twitchMultitrack?.finish()
    if let youtubeRTMPSService {
      await finishYouTubeOutput {
        await youtubeRTMPSService.finish().mapError {
          WorkspaceStreamingOutputError.youtube(tagging: $0)
        }
      }
    }
    let streamsToTwitch = twitchService != nil || twitchMultitrack != nil
    if streamsToTwitch { cleanupPhase("twitch", completed: false) }
    for result in [await twitchResult, await twitchMultitrackResult] {
      if case .failure(let error)? = result {
        recordFailure(
          WorkspaceStreamingOutputError.twitch(tagging: error), phase: .twitchFinalization)
      }
    }
    if streamsToTwitch { cleanupPhase("twitch", completed: true) }
    cleanupPhase("vision-archive", completed: false)
    await withCheckedContinuation { continuation in
      visionArchiveQueue.async { continuation.resume() }
    }
    if let error = visionArchiveFailure.error.withLock({ error in
      defer { error = nil }
      return error
    }) {
      recordFailure(error, phase: .visionArchive)
    }
    cleanupPhase("vision-archive", completed: true)
    cleanupPhase("package-screenshots", completed: false)
    if let recordService { await drainPackageScreenshots(for: recordService) }
    cleanupPhase("package-screenshots", completed: true)
    if let recordService {
      cleanupPhase("recording", completed: false)
      await finalize(recordService)
      cleanupPhase("recording", completed: true)
    }
    clearSessionReferences()
    sleepInhibitor.stop()
    hasCompletedOutputCleanup = true
    startStep = nil
    Self.outputLogger.notice(
      "output finished attempt=\(self.outputAttemptID, privacy: .public) pausing=\(pausing, privacy: .public) failed=\(self.outputFailures.primary != nil || self.cleanupPriorFailureMessage != nil, privacy: .public) secondaryCount=\(self.outputFailures.secondary.count, privacy: .public)"
    )
    state =
      (outputFailures.primary?.localizedDescription ?? cleanupPriorFailureMessage)
      .map(State.failed) ?? (pausing ? .paused : .idle)
    cleanupPriorFailureMessage = nil
    return outputFailures.primary.map { .failure($0) } ?? .success(())
  }

  public func reconfigureProgramOutput() throws {
    guard state == .recording, let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    guard
      activeSession.reconfigureAudio(
        landscapePreferences: preferences(
          windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
          mix: .landscape),
        portraitPreferences: portraitPreferences(for: programID),
        vodPreferences: vodPreferences(for: programID),
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey())
    else {
      let error = NSError(
        domain: "WorkspaceProgramSelection", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "The selected Program audio could not be applied."])
      _ = beginFinishingOutput(pausing: false, priorFailure: error)
      throw error
    }
  }

  public func reconfigureProgramOutputAndWait() async throws {
    // Native media faults can already be draining the session. A Program
    // switch must join that cleanup even when there is no live mixer to update.
    _ = await stoppingTask?.value
    guard state == .recording, let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    do {
      let landscapePreferences = preferences(
        windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
        mix: .landscape)
      let portraitPreferences = portraitPreferences(for: programID)
      let vodPreferences = vodPreferences(for: programID)
      let audioDeviceIDsByInputKey = audioDeviceIDsByInputKey()
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let accepted = activeSession.reconfigureAudio(
          landscapePreferences: landscapePreferences, portraitPreferences: portraitPreferences,
          vodPreferences: vodPreferences, audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
          completionHandler: { continuation.resume() })
        if !accepted {
          continuation.resume(
            throwing: ActiveProgramOutputSessionError.missingProgramConfiguration)
        }
      }
      _ = await stoppingTask?.value
      if case .failed(let message) = state {
        throw NSError(
          domain: "WorkspaceProgramSelection", code: 4,
          userInfo: [NSLocalizedDescriptionKey: message])
      }
    } catch {
      await fail(error)
      throw error
    }
  }

  public func updateMixPreferences() {
    guard let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    activeSession.updateProgramPreferences(
      preferences(
        windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
        mix: .landscape))
    activeSession.updatePortraitProgramPreferences(portraitPreferences(for: programID))
    activeSession.updateVODPreferences(vodPreferences(for: programID))
  }
}
