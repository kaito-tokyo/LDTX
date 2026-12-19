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
  public var canCutRecording: Bool {
    // The first-video callback publishes this observable value when readiness changes.
    _ = latestRecordingBundleURL
    return state == .recording && !isCutPending && !isCutRecoveryPending
      && recordService?.hasAcceptedFirstVideo == true && recordingAudioReady
  }

  func completeCutBoundary(_ id: UUID?) {
    guard id == nil || !isCutRecoveryPending else { return }
    let waiter = cutBoundaryWaiter
    cutBoundaryWaiter = nil
    waiter?.resume(returning: id)
  }

  /// Replace only the local package at a synchronized video boundary. Output
  /// capture, streaming, and input subscriptions remain active throughout.
  public func cutWithResult() async -> Result<Void, NSError> {
    guard canCutRecording, let previous = recordService, let makeReplacementRecording else {
      return .failure(
        NSError(
          domain: "WorkspaceRecordingCut", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Recording is not ready to cut."]))
    }
    isCutPending = true
    cutWasCancelled = false
    windowRuntime.visionArchivePackageURL = nil
    defer {
      if state == .recording, windowRuntime.visionArchivePackageURL == nil {
        windowRuntime.visionArchivePackageURL = recordService?.packageDirectory
      }
      cutBarrier?.cancel()
      cutBarrier = nil
      isCutPending = false
      let waiters = cutDrainWaiters
      cutDrainWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
    }
    let core = recordMediaCore
    let timeout = Task { @MainActor [weak self, cutBoundaryTimeout] in
      do { try await Task.sleep(for: cutBoundaryTimeout) } catch { return }
      guard !Task.isCancelled else { return }
      self?.cutBarrier?.cancel()
      self?.enqueueCutRollback(core)
      self?.completeCutBoundary(nil)
    }
    defer { timeout.cancel() }
    let boundaryID: UUID? = await withCheckedContinuation { continuation in
      cutBoundaryWaiter = continuation
      let hubs: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = [
        recordingLandscapeHub.flatMap { hub in landscapeSubscription.map { (hub, $0) } },
        recordingPortraitHub.flatMap { hub in portraitSubscription.map { (hub, $0) } },
      ].compactMap { $0 }
      guard !hubs.isEmpty else {
        completeCutBoundary(nil)
        return
      }
      let barrier = WorkspaceRecordCutBarrier(arrivalCount: hubs.count) {
        core.enqueueCutRequest(for: previous)
      }
      cutBarrier = barrier
      for (hub, subscription) in hubs {
        if !hub.enqueueControl(subscription, operation: barrier.arriveAndWait) {
          barrier.cancel()
          completeCutBoundary(nil)
          break
        }
      }
    }
    timeout.cancel()
    guard let boundaryID, state == .recording else {
      enqueueCutRollback(core)
      if cutWasCancelled { return .success(()) }
      return .failure(
        NSError(
          domain: "WorkspaceRecordingCut", code: 2,
          userInfo: [NSLocalizedDescriptionKey: "The recording cut could not establish a boundary."]
        ))
    }
    var replacement: SessionRecordService?
    do {
      let next = try makeReplacementRecording()
      replacement = next
      try next.start()
      let commit = try await withCheckedThrowingContinuation { continuation in
        core.enqueueCommit(
          boundaryID: boundaryID, operationID: outputAttemptID, replacement: next
        ) { continuation.resume(with: $0) }
      }
      guard commit != nil else {
        throw NSError(
          domain: "WorkspaceRecordingCut", code: 3,
          userInfo: [NSLocalizedDescriptionKey: "The recording cut was interrupted."])
      }
      adoptStartedRecordingService(next)
      let audioDeviceIDsByTrackID = Dictionary(
        uniqueKeysWithValues: inputAudioTracks.map { ($0.trackID, $0.deviceID) })
      let audioEngine = windowRuntime.captureSessionCoordinator.audioEngine
      let result = await finishPreviousRecordingAfterCut(previous) { [self] in
        // All accepted old-package work is fenced before asking its writer to finalize.
        await drainPackageScreenshots(for: previous)
        await withCheckedContinuation { continuation in
          visionArchiveQueue.async { continuation.resume() }
        }
        await core.waitForPendingOperations()
        guard
          await core.waitForAudioFences(
            for: previous,
            isInputTrackActive: { trackID in
              guard let deviceID = audioDeviceIDsByTrackID[trackID] else { return false }
              return audioEngine.hasActivePhysicalInput(uid: deviceID)
            })
        else { return }
        await withCheckedContinuation { continuation in
          let deferred = core.deferFinalizationUntilInputAudioCallbacksDrain(for: previous) {
            continuation.resume()
          }
          if !deferred { continuation.resume() }
        }
      }
      if case .failed(let error) = result {
        recordFailure(error, phase: .recordingFinalization)
        return cutWasCancelled ? .success(()) : .failure(error as NSError)
      }
      return .success(())
    } catch {
      enqueueCutRollback(core)
      if let replacement {
        if !(error is WorkspaceRecordingPreparationAbandoned) {
          _ = await finishPreviousRecordingAfterCut(replacement, cancelling: true)
        }
        preparingRecordingPackages.remove(replacement.packageDirectory)
        preparingRecordingFailures.removeValue(forKey: replacement.packageDirectory)
      }
      return cutWasCancelled ? .success(()) : .failure(error as NSError)
    }
  }

  /// Keep Cut admission closed until rollback has returned the boundary media.
  private func enqueueCutRollback(_ core: WorkspaceRecordMediaCore) {
    isCutRecoveryPending = true
    let id = UUID()
    cutRecoveryID = id
    core.enqueueRollbackPendingCut { [weak self, weak core] in
      guard let self, let core, self.recordMediaCore === core, self.cutRecoveryID == id else {
        return
      }
      self.isCutRecoveryPending = false
    }
  }

  func finishPreviousRecordingAfterCut(
    _ service: any SessionRecordServicing,
    cancelling: Bool = false,
    beforeFinalization: (@MainActor () async -> Void)? = nil
  ) async -> SessionRecordFinalizationResult {
    await withCheckedContinuation { continuation in
      let race = RecordFinalizationRace(continuation: continuation)
      var finalizationTask: Task<Void, Never>?
      let timeout = Task { @MainActor [cutFinalizationTimeout] in
        do { try await Task.sleep(for: cutFinalizationTimeout) } catch { return }
        guard !Task.isCancelled else { return }
        race.finish(.failed(ProgramOutputMediaChannelError.drainTimedOut))
        finalizationTask?.cancel()
        service.abandonAfterMediaDrainTimeout()
      }
      race.installTimeoutTask(timeout)
      finalizationTask = Task { @MainActor in
        await beforeFinalization?()
        guard !race.isFinished else { return }
        if cancelling {
          service.cancelBeforeFirstVideo { race.finish($0) }
          return
        }
        // Writer sealing can block synchronously, so keep it off MainActor and
        // within the same deadline as the finalization callback.
        DispatchQueue(label: "tokyo.kaito.ldtx.cut-finalization").async {
          service.sealInputAudio()
          Task { @MainActor in
            guard !race.isFinished else { return }
            service.finishAfterCut { race.finish($0) }
          }
        }
      }
    }
  }

  public func cancelPendingCut() {
    guard isCutPending else { return }
    cutWasCancelled = true
    cutBarrier?.cancel()
    enqueueCutRollback(recordMediaCore)
    completeCutBoundary(nil)
  }
}
