// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCapture
import LDTXCorelibs
import OSLog

extension WorkspaceCaptureSessionCoordinator {
  @discardableResult
  public func subscribeAudio(
    deviceID: String,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    sampleHandler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) -> AudioSubscription {
    let subscription = AudioSubscription(id: UUID(), deviceID: deviceID)
    enum SubscriptionAction {
      case rejected
      case completed
      case waiting(WorkspaceAudioCapture?)
    }
    let action: SubscriptionAction = stateLock.withLock {
      guard !isStopping else { return .rejected }
      let capture: WorkspaceAudioCapture
      if let existing = audioCapturesByDeviceID[deviceID] {
        capture = existing
      } else {
        capture = WorkspaceAudioCapture(
          deviceID: deviceID, service: audioCaptureServiceFactory())
        audioCapturesByDeviceID[deviceID] = capture
      }
      capture.subscribers[subscription.id] = WorkspaceAudioSubscriber(
        failureHandler: failureHandler, sampleHandler: sampleHandler)
      if capture.isStarted {
        return .completed
      }
      capture.startCompletions.append(completionHandler)
      guard !capture.isStarting else { return .waiting(nil) }
      capture.isStarting = true
      pendingStartCount += 1
      return .waiting(capture)
    }
    switch action {
    case .rejected:
      completionHandler(.failure(CancellationError()))
    case .completed:
      completionHandler(.success(()))
    case .waiting(let capture):
      if let capture { startAudioCapture(capture) }
    }
    return subscription
  }

  public func unsubscribeAudio(_ subscription: AudioSubscription) {
    stateLock.withLock {
      guard let capture = audioCapture(for: subscription) else { return }
      capture.subscribers[subscription.id] = nil
      capture.retiredSubscriptionIDs.remove(subscription.id)
    }
  }

  /// Removes a consumer and invokes `completionHandler` after any capture callback
  /// that had already copied its handler has finished invoking that handler.
  ///
  /// This is intentionally a consumer-level fence: it never stops the shared
  /// physical capture.
  public func unsubscribeAudio(
    _ subscription: AudioSubscription,
    completionHandler: @escaping @Sendable () -> Void
  ) {
    let completeImmediately = stateLock.withLock { () -> Bool in
      guard let capture = audioCapture(for: subscription) else {
        return true
      }
      capture.subscribers[subscription.id] = nil
      capture.retiredSubscriptionIDs.remove(subscription.id)
      guard capture.inFlightSampleDispatchCount > 0 else { return true }
      capture.sampleDispatchCompletions.append(completionHandler)
      return false
    }
    if completeImmediately { completionHandler() }
  }

  private func startAudioCapture(_ capture: WorkspaceAudioCapture) {
    capture.service.startAudioCapture(
      audioDeviceID: capture.deviceID,
      failureHandler: { [weak self, weak capture] failure in
        guard let self, let capture else { return }
        self.retireAudioCapture(capture, failure: failure)
      },
      handler: { [weak self, weak capture] sampleBuffer in
        guard let self, let capture else { return }
        let handlers = self.stateLock.withLock { () -> [@Sendable (CMSampleBuffer) -> Void]? in
          guard self.audioCapturesByDeviceID[capture.deviceID] === capture else { return nil }
          capture.inFlightSampleDispatchCount += 1
          return Array(capture.subscribers.values.map(\.sampleHandler))
        }
        // A callback copied by the capture service can arrive after this
        // capture has been retired. It was never accepted into the dispatch
        // fence, so it must not decrement the in-flight count.
        guard let handlers else { return }
        guard !handlers.isEmpty else {
          self.completeAudioSampleDispatch(for: capture)
          return
        }
        for handler in handlers {
          handler(sampleBuffer)
        }
        self.completeAudioSampleDispatch(for: capture)
      },
      completionHandler: { [weak self, capture] result in
        guard let self else { return }
        let outcome = self.stateLock.withLock {
          () -> (
            [WorkspaceAudioCapture.StartCompletion], wasCancelled: Bool, shouldStop: Bool
          ) in
          self.pendingStartCount -= 1
          capture.isStarting = false
          let startFailed: Bool
          if case .failure = result {
            startFailed = true
          } else {
            startFailed = false
          }
          let wasCancelled = self.isStopping || capture.mustStopAfterStart
          let shouldStop = wasCancelled || startFailed
          if case .success = result, !shouldStop { capture.isStarted = true }
          let completions = capture.startCompletions
          capture.startCompletions = []
          if startFailed, self.audioCapturesByDeviceID[capture.deviceID] === capture {
            self.audioCapturesByDeviceID[capture.deviceID] = nil
            capture.retiredSubscriptionIDs = Set(capture.subscribers.keys)
            capture.subscribers = [:]
            capture.isStarted = false
            if capture.inFlightSampleDispatchCount > 0 {
              self.retiredAudioCapturesByDeviceID[capture.deviceID, default: []].append(capture)
            } else {
              capture.retiredSubscriptionIDs = []
            }
          }
          if shouldStop { self.pendingStopCount += 1 }
          return (completions, wasCancelled, shouldStop)
        }
        // A runtime failure can arrive while AVCaptureSession is still
        // completing its start.  Do not subsequently tell the consumers that
        // this now-retired capture started successfully.
        let completionResult: Result<Void, any Error>
        if outcome.wasCancelled {
          completionResult = .failure(capture.startRuntimeFailure ?? CancellationError())
        } else {
          completionResult = result
        }
        for completion in outcome.0 {
          completion(completionResult)
        }
        if outcome.shouldStop {
          capture.service.stop { [weak self] in self?.completePendingStop() }
        }
        self.finishStopIfPossible()
      })
  }

  private func retireAudioCapture(
    _ capture: WorkspaceAudioCapture,
    failure: CaptureSessionRuntimeFailure
  ) {
    let outcome = stateLock.withLock {
      () -> ([WorkspaceAudioSubscriber], shouldStopNow: Bool) in
      guard audioCapturesByDeviceID[capture.deviceID] === capture else { return ([], false) }
      audioCapturesByDeviceID[capture.deviceID] = nil
      let subscribers = Array(capture.subscribers.values)
      capture.retiredSubscriptionIDs = Set(capture.subscribers.keys)
      capture.subscribers = [:]
      capture.isStarted = false
      if capture.inFlightSampleDispatchCount > 0 {
        retiredAudioCapturesByDeviceID[capture.deviceID, default: []].append(capture)
      }
      if capture.isStarting {
        capture.mustStopAfterStart = true
        capture.startRuntimeFailure = failure
        return (subscribers, false)
      }
      pendingStopCount += 1
      return (subscribers, true)
    }
    for subscriber in outcome.0 {
      subscriber.failureHandler(failure)
    }
    if outcome.shouldStopNow {
      capture.service.stop { [weak self] in self?.completePendingStop() }
    }
  }

  private func completeAudioSampleDispatch(for capture: WorkspaceAudioCapture) {
    let completions = stateLock.withLock { () -> [@Sendable () -> Void] in
      capture.inFlightSampleDispatchCount -= 1
      guard capture.inFlightSampleDispatchCount == 0 else { return [] }
      let completions = capture.sampleDispatchCompletions
      capture.sampleDispatchCompletions = []
      removeRetiredAudioCaptureIfNeeded(capture)
      return completions
    }
    for completion in completions {
      completion()
    }
  }

  private func audioCapture(for subscription: AudioSubscription) -> WorkspaceAudioCapture? {
    if let capture = audioCapturesByDeviceID[subscription.deviceID],
      capture.subscribers[subscription.id] != nil
    {
      return capture
    }
    return retiredAudioCapturesByDeviceID[subscription.deviceID]?.first {
      $0.retiredSubscriptionIDs.contains(subscription.id)
    }
  }

  private func removeRetiredAudioCaptureIfNeeded(_ capture: WorkspaceAudioCapture) {
    guard var retired = retiredAudioCapturesByDeviceID[capture.deviceID] else { return }
    retired.removeAll { $0 === capture }
    if retired.isEmpty {
      retiredAudioCapturesByDeviceID[capture.deviceID] = nil
    } else {
      retiredAudioCapturesByDeviceID[capture.deviceID] = retired
    }
  }
}

struct WorkspaceAudioSubscriber: Sendable {
  var failureHandler: @Sendable (CaptureSessionRuntimeFailure) -> Void
  var sampleHandler: @Sendable (CMSampleBuffer) -> Void
}

// @unchecked Sendable: `deviceID` and `service` are immutable, and every mutable property is
// accessed only while holding the owning `WorkspaceCaptureSessionCoordinator.stateLock`.
final class WorkspaceAudioCapture: @unchecked Sendable {
  typealias StartCompletion = @Sendable (Result<Void, any Error>) -> Void

  let deviceID: String
  let service: any ProgramAudioCaptureStreaming
  var subscribers: [UUID: WorkspaceAudioSubscriber] = [:]
  var startCompletions: [StartCompletion] = []
  var isStarting = false
  var isStarted = false
  var mustStopAfterStart = false
  var startRuntimeFailure: CaptureSessionRuntimeFailure?
  var retiredSubscriptionIDs: Set<UUID> = []
  var inFlightSampleDispatchCount = 0
  var sampleDispatchCompletions: [@Sendable () -> Void] = []

  init(deviceID: String, service: any ProgramAudioCaptureStreaming) {
    self.deviceID = deviceID
    self.service = service
  }
}
