// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import Foundation
import LDTXProgramRuntime
import Synchronization

enum WorkspaceRecordMediaCoreError: Error {
  case firstVideoMissing
  case mainAudioFormatMissing
}

final class RecordMediaDrainRace: Sendable {
  private let continuation:
    Mutex<CheckedContinuation<Result<Void, ProgramOutputMediaChannelError>, Never>?>

  init(
    continuation: CheckedContinuation<Result<Void, ProgramOutputMediaChannelError>, Never>
  ) {
    self.continuation = Mutex(continuation)
  }

  /// Resumes the continuation at most once, outside the lock.
  func finish(_ result: Result<Void, ProgramOutputMediaChannelError>) {
    let continuation = self.continuation.withLock { $0.take() }
    continuation?.resume(returning: result)
  }
}

final class AudioFenceWaiter: Sendable {
  private struct State {
    var continuation: CheckedContinuation<Bool, Never>?
    var result: Bool?
  }

  private let state = Mutex(State())

  var isFinished: Bool { state.withLock { $0.result != nil } }

  func install(_ continuation: CheckedContinuation<Bool, Never>) {
    let result = state.withLock { state -> Bool? in
      if let result = state.result { return result }
      state.continuation = continuation
      return nil
    }
    if let result { continuation.resume(returning: result) }
  }

  /// Records the first result and resumes the waiter outside the lock.
  func finish(returning result: Bool) {
    let continuation = state.withLock { state -> CheckedContinuation<Bool, Never>? in
      guard state.result == nil else { return nil }
      state.result = result
      return state.continuation.take()
    }
    continuation?.resume(returning: result)
  }
}

final class WorkspaceRecordCutBarrier: Sendable {
  private struct State {
    var remainingArrivalCount: Int
    var waiters: [DispatchSemaphore] = []
    var isCancelled = false
  }

  private let state: Mutex<State>
  private let action: @Sendable () -> Void

  init(arrivalCount: Int, action: @escaping @Sendable () -> Void) {
    precondition(arrivalCount > 0)
    state = Mutex(State(remainingArrivalCount: arrivalCount))
    self.action = action
  }

  /// The last arrival runs `action` while holding the lock, so no arrival or
  /// cancellation can interleave with it; waiters are signalled outside the lock.
  func arriveAndWait() {
    let result = state.withLock { state -> (DispatchSemaphore?, [DispatchSemaphore]) in
      guard !state.isCancelled else { return (nil, []) }
      state.remainingArrivalCount -= 1
      if state.remainingArrivalCount == 0 {
        action()
        defer { state.waiters = [] }
        return (nil, state.waiters)
      }
      let waiter = DispatchSemaphore(value: 0)
      state.waiters.append(waiter)
      return (waiter, [])
    }
    for waiter in result.1 { waiter.signal() }
    result.0?.wait()
  }

  func cancel() {
    let waiters = state.withLock {
      $0.isCancelled = true
      defer { $0.waiters = [] }
      return $0.waiters
    }
    for waiter in waiters { waiter.signal() }
  }
}

// @unchecked Sendable: It carries one `CMSampleBuffer` from a capture callback to the record media
// `queue` exactly once; the sender does not mutate the buffer after the hand-off and only the
// closure on `queue` reads it.
struct WorkspaceSendableSampleBuffer: @unchecked Sendable {
  var value: CMSampleBuffer
}

final class RecordFinalizationRace: Sendable {
  private struct State {
    var continuation: CheckedContinuation<SessionRecordFinalizationResult, Never>?
    var timeoutTask: Task<Void, Never>?
  }

  private let state: Mutex<State>

  init(continuation: CheckedContinuation<SessionRecordFinalizationResult, Never>) {
    state = Mutex(State(continuation: continuation))
  }

  var isFinished: Bool { state.withLock { $0.continuation == nil } }

  func installTimeoutTask(_ task: Task<Void, Never>) {
    let shouldCancel = state.withLock {
      guard $0.continuation != nil else { return true }
      $0.timeoutTask = task
      return false
    }
    if shouldCancel { task.cancel() }
  }

  /// Cancels the timeout and resumes the continuation at most once, outside the lock.
  func finish(_ result: SessionRecordFinalizationResult) {
    let (continuation, timeoutTask) = state.withLock {
      ($0.continuation.take(), $0.timeoutTask.take())
    }
    timeoutTask?.cancel()
    continuation?.resume(returning: result)
  }
}

/// Preparation may still be executing. Cleanup must not wait on or delete its writer.
struct WorkspaceRecordingPreparationAbandoned: LocalizedError {
  var errorDescription: String? {
    "Recording cut preparation was interrupted or exceeded its deadline."
  }
}
