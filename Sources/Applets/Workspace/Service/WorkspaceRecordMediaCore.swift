// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import Foundation
import LDTXProgramRuntime
import Synchronization

// @unchecked Sendable: Media state (`boundary`, `activeService`, `replacementPreparation`, the
// pending cut audio and the callbacks) is read and written only on the serial `queue`; state that
// other threads also touch is guarded by its own lock (`submissionLock`, `preparationLock`,
// `inputCallbackLock`, `mainAudioFormatLock`, `portraitAudioFormatLock`).
final class WorkspaceRecordMediaCore: @unchecked Sendable {
  struct InputAudioCallback: Sendable {
    let service: any SessionRecordServicing
  }

  struct SubmissionState {
    var isOpen = false
    var generation: UInt64 = 0
    var pendingCount = 0
    var pendingInstants: [ContinuousClock.Instant] = []
    var pendingHeadIndex = 0
    var didReportOverflow = false

    var oldestInstant: ContinuousClock.Instant? {
      guard pendingInstants.indices.contains(pendingHeadIndex) else { return nil }
      return pendingInstants[pendingHeadIndex]
    }

    mutating func append(at instant: ContinuousClock.Instant) {
      pendingCount += 1
      pendingInstants.append(instant)
    }

    mutating func complete() {
      precondition(pendingCount > 0)
      pendingCount -= 1
      pendingHeadIndex += 1
      if pendingCount == 0 {
        pendingInstants.removeAll(keepingCapacity: true)
        pendingHeadIndex = 0
      } else if pendingHeadIndex >= 1_024, pendingHeadIndex * 2 >= pendingInstants.count {
        pendingInstants.removeFirst(pendingHeadIndex)
        pendingHeadIndex = 0
      }
    }
  }
  // @unchecked Sendable: The `CMSampleBuffer` payloads are immutable after capture; a `Sample` is
  // created once, then owned by `queue` (in `boundary` or `pendingCutAudio`) until it is delivered
  // to the writer, and nobody mutates the buffer.
  enum Sample: @unchecked Sendable {
    case video(CMSampleBuffer)
    case portraitVideo(CMSampleBuffer)
    case mainAudio(CMSampleBuffer)
    case portraitAudio(CMSampleBuffer)
    case inputAudio(CMSampleBuffer, trackID: String)
  }

  // @unchecked Sendable: A `Boundary` is a value owned by `queue`; the copy handed to the
  // replacement-preparation queue is only read, and its `CMSampleBuffer` and format description
  // members are never mutated.
  struct Boundary: @unchecked Sendable {
    let id: UUID
    let operationID: UUID
    let previous: any SessionRecordServicing
    var firstPresentationTime: CMTime
    var latestPresentationTime: CMTime
    var samples: [Sample]
    var bufferedByteCount: Int
    var mainAudioFormatDescription: CMAudioFormatDescription?
    var portraitAudioFormatDescription: CMAudioFormatDescription?
    var landscapeFirstVideo: CMSampleBuffer?
    var portraitFirstVideo: CMSampleBuffer?
    var didRequestCommit = false
  }

  struct CommittedAudioBoundary: Sendable {
    let previous: any SessionRecordServicing
    let replacement: any SessionRecordServicing
    let landscapeStart: CMTime?
    let portraitStart: CMTime?
    let inputStart: CMTime
    let inputTrackIDs: Set<String>
    var didReachLandscapeFence: Bool
    var didReachPortraitFence: Bool
    var didReachInputFences: Set<String> = []
    var waiters: [AudioFenceWaiter] = []

    var hasReachedAllFences: Bool {
      didReachLandscapeFence && didReachPortraitFence
        && inputTrackIDs.isSubset(of: didReachInputFences)
    }
  }

  struct CommitResult {
    let previous: any SessionRecordServicing
    let current: any SessionRecordServicing
  }

  let queue = DispatchQueue(label: "tokyo.kaito.ldtx.record-media", qos: .userInitiated)
  private let drainTimeout: Duration
  let boundaryByteLimit: Int
  let submissionLock = NSLock()
  let clock = ContinuousClock()
  var submissionState = SubmissionState()
  var commitRequest: @MainActor @Sendable (UUID) -> Void = { _ in }
  var eventHandler: @MainActor @Sendable (String) -> Void = { _ in }
  var failureHandler: @MainActor @Sendable (Error) -> Void = { _ in }
  var cutStateChanged: @MainActor @Sendable (Bool) -> Void = { _ in }
  var audioFormatReadinessChanged: @MainActor @Sendable () -> Void = {}
  var activeService: (any SessionRecordServicing)?
  var boundary: Boundary?
  var committedAudioBoundary: CommittedAudioBoundary?
  var inputAudioTrackIDs: Set<String> = []
  var replacementPreparation: ReplacementPreparation?
  let preparationLock = NSLock()
  var admittedPreparation: ReplacementPreparation?

  // @unchecked Sendable: `finished` is read and written only while holding `lock`, while `timeout`
  // is not guarded by `lock` and is read and written only on the record media `queue` (set in
  // `enqueueCommit`, cancelled in `rollbackBoundary`); `replacement` and `completion` are
  // immutable.
  final class ReplacementPreparation: @unchecked Sendable {
    let lock = NSLock()
    private var finished = false
    var timeout: Task<Void, Never>?
    let replacement: any SessionRecordServicing
    let completion: @MainActor @Sendable (Result<CommitResult?, Error>) -> Void

    init(
      replacement: any SessionRecordServicing,
      completion: @escaping @MainActor @Sendable (Result<CommitResult?, Error>) -> Void
    ) {
      self.replacement = replacement
      self.completion = completion
    }
    var isCancelled: Bool { lock.withLock { finished } }
    func claimCompletion() -> Bool {
      lock.withLock {
        guard !finished else { return false }
        finished = true
        return true
      }
    }
    func abandon() {
      guard claimCompletion() else { return }
      Task { @MainActor in
        replacement.abandonAfterMediaDrainTimeout()
        completion(.failure(WorkspaceRecordingPreparationAbandoned()))
      }
    }
  }
  var isCutPending = false
  var pendingCutAudio: [Sample] = []
  var pendingCutAudioByteCount = 0
  var deliveredAudioEnd = CMTime.invalid
  var earliestCutTime = CMTime.invalid
  var latestMainAudioFormatDescription: CMAudioFormatDescription?
  var latestPortraitAudioFormatDescription: CMAudioFormatDescription?
  let mainAudioFormatLock = NSLock()
  var hasMainAudioFormat = false
  let portraitAudioFormatLock = NSLock()
  var hasPortraitAudioFormat = false
  var pendingCommitRequestID: UUID?
  let inputCallbackLock = NSLock()
  var inputCallbackService: (any SessionRecordServicing)?
  var inputCallbackCounts: [ObjectIdentifier: Int] = [:]
  var inputCutFences: [ObjectIdentifier: CMTime] = [:]
  var inputDrainHandlers: [ObjectIdentifier: @MainActor @Sendable () -> Void] = [:]

  init(
    drainTimeout: Duration = .seconds(30),
    boundaryByteLimit: Int = 256 * 1_024 * 1_024
  ) {
    self.drainTimeout = drainTimeout
    self.boundaryByteLimit = boundaryByteLimit
  }

  func hasRequiredAudioFormatDescriptions(for service: any SessionRecordServicing) -> Bool {
    (!service.recordsLandscapeOutput || mainAudioFormatLock.withLock { hasMainAudioFormat })
      && (!service.recordsPortraitOutput
        || portraitAudioFormatLock.withLock { hasPortraitAudioFormat })
  }

  func setCallbacks(
    commitRequest: @escaping @MainActor @Sendable (UUID) -> Void,
    eventHandler: @escaping @MainActor @Sendable (String) -> Void,
    failureHandler: @escaping @MainActor @Sendable (Error) -> Void,
    cutStateChanged: @escaping @MainActor @Sendable (Bool) -> Void,
    audioFormatReadinessChanged: @escaping @MainActor @Sendable () -> Void = {}
  ) {
    queue.sync {
      self.commitRequest = commitRequest
      self.eventHandler = eventHandler
      self.failureHandler = failureHandler
      self.cutStateChanged = cutStateChanged
      self.audioFormatReadinessChanged = audioFormatReadinessChanged
    }
  }

  func install(_ service: any SessionRecordServicing, inputAudioTrackIDs: Set<String> = []) {
    submissionLock.withLock {
      submissionState = SubmissionState(
        isOpen: true, generation: submissionState.generation &+ 1)
    }
    inputCallbackLock.withLock {
      inputCallbackService = service
      inputCallbackCounts = [:]
      inputCutFences = [:]
      inputDrainHandlers = [:]
    }
    queue.sync {
      activeService = service
      deliveredAudioEnd = .invalid
      earliestCutTime = .invalid
      boundary = nil
      releaseAudioFenceWaiters(returning: false)
      committedAudioBoundary = nil
      self.inputAudioTrackIDs = inputAudioTrackIDs
      isCutPending = false
      pendingCutAudio = []
      pendingCutAudioByteCount = 0
      latestMainAudioFormatDescription = nil
      latestPortraitAudioFormatDescription = nil
      mainAudioFormatLock.withLock { hasMainAudioFormat = false }
      portraitAudioFormatLock.withLock { hasPortraitAudioFormat = false }
      pendingCommitRequestID = nil
    }
  }

  func synchronizeActiveIfNeeded(_ service: (any SessionRecordServicing)?) {
    queue.sync {
      guard let service else { return }
      guard activeService !== service else { return }
      activeService = service
      inputCallbackLock.withLock { inputCallbackService = service }
      boundary = nil
      releaseAudioFenceWaiters(returning: false)
      committedAudioBoundary = nil
      isCutPending = false
      latestMainAudioFormatDescription = nil
      latestPortraitAudioFormatDescription = nil
      mainAudioFormatLock.withLock { hasMainAudioFormat = false }
      portraitAudioFormatLock.withLock { hasPortraitAudioFormat = false }
      pendingCommitRequestID = nil
      submissionLock.withLock {
        submissionState = SubmissionState(
          isOpen: true, generation: submissionState.generation &+ 1)
      }
    }
  }

  func reset(waitForMediaQueue: Bool = true) {
    submissionLock.withLock {
      submissionState.isOpen = false
      submissionState.generation &+= 1
    }
    inputCallbackLock.withLock {
      inputCallbackService = nil
      inputCallbackCounts = [:]
      inputCutFences = [:]
      inputDrainHandlers = [:]
    }
    let resetState: @Sendable () -> Void = { [self] in
      activeService = nil
      boundary = nil
      releaseAudioFenceWaiters(returning: false)
      committedAudioBoundary = nil
      inputAudioTrackIDs = []
      isCutPending = false
      pendingCutAudio = []
      pendingCutAudioByteCount = 0
      latestMainAudioFormatDescription = nil
      latestPortraitAudioFormatDescription = nil
      mainAudioFormatLock.withLock { hasMainAudioFormat = false }
      portraitAudioFormatLock.withLock { hasPortraitAudioFormat = false }
      pendingCommitRequestID = nil
    }
    if waitForMediaQueue {
      queue.sync(execute: resetState)
    } else {
      queue.async(execute: resetState)
    }
  }

  func enqueueCutRequest(for service: any SessionRecordServicing) {
    queue.async { [self] in
      if activeService !== service {
        activeService = service
        inputCallbackLock.withLock { inputCallbackService = service }
        boundary = nil
        isCutPending = false
        pendingCutAudio = []
        pendingCutAudioByteCount = 0
        latestMainAudioFormatDescription = nil
        latestPortraitAudioFormatDescription = nil
        mainAudioFormatLock.withLock { hasMainAudioFormat = false }
        portraitAudioFormatLock.withLock { hasPortraitAudioFormat = false }
        pendingCommitRequestID = nil
        submissionLock.withLock {
          submissionState = SubmissionState(
            isOpen: true, generation: submissionState.generation &+ 1)
        }
      }
      guard submissionLock.withLock({ submissionState.isOpen }),
        service.hasAcceptedFirstVideo, !isCutPending
      else { return }
      isCutPending = true
      earliestCutTime = deliveredAudioEnd
      pendingCutAudio = []
      pendingCutAudioByteCount = 0
    }
  }

  func enqueueVideo(_ sampleBuffer: CMSampleBuffer, operationID: UUID) {
    let sample = WorkspaceSendableSampleBuffer(value: sampleBuffer)
    submit { [self, sample] in
      receiveVideo(sample.value, operationID: operationID)
      notifyPendingCommitRequestIfNeeded()
    }
  }

  func enqueueMainAudio(_ sampleBuffer: CMSampleBuffer) {
    let sample = WorkspaceSendableSampleBuffer(value: sampleBuffer)
    submit { [self, sample] in
      receiveMainAudio(sample.value)
      notifyPendingCommitRequestIfNeeded()
    }
  }

  func enqueuePortraitVideo(_ sampleBuffer: CMSampleBuffer, operationID: UUID) {
    let sample = WorkspaceSendableSampleBuffer(value: sampleBuffer)
    submit { [self, sample] in
      receivePortraitVideo(sample.value, operationID: operationID)
      notifyPendingCommitRequestIfNeeded()
    }
  }

  func enqueuePortraitAudio(_ sampleBuffer: CMSampleBuffer) {
    let sample = WorkspaceSendableSampleBuffer(value: sampleBuffer)
    submit { [self, sample] in
      receivePortraitAudio(sample.value)
      notifyPendingCommitRequestIfNeeded()
    }
  }

  func beginInputAudioCallback() -> InputAudioCallback? {
    inputCallbackLock.withLock {
      guard let inputCallbackService else { return nil }
      let id = ObjectIdentifier(inputCallbackService)
      inputCallbackCounts[id, default: 0] += 1
      return InputAudioCallback(service: inputCallbackService)
    }
  }

  func cancelInputAudioCallback(_ callback: InputAudioCallback) {
    completeInputAudioCallback(callback)
  }

  func enqueueInputAudio(
    _ sampleBuffer: CMSampleBuffer,
    trackID: String,
    callback: InputAudioCallback
  ) {
    let sample = WorkspaceSendableSampleBuffer(value: sampleBuffer)
    let accepted = submit { [self, sample] in
      receiveInputAudio(sample.value, trackID: trackID, callback: callback)
      completeInputAudioCallback(callback)
      notifyPendingCommitRequestIfNeeded()
    }
    if !accepted { cancelInputAudioCallback(callback) }
  }

  func deferFinalizationUntilInputAudioCallbacksDrain(
    for service: any SessionRecordServicing,
    _ handler: @escaping @MainActor @Sendable () -> Void
  ) -> Bool {
    inputCallbackLock.withLock { [self] in
      let id = ObjectIdentifier(service)
      guard inputCallbackCounts[id, default: 0] > 0 else {
        inputCutFences[id] = nil
        return false
      }
      inputDrainHandlers[id] = handler
      return true
    }
  }

  func waitForAudioFences(
    for service: any SessionRecordServicing,
    isInputTrackActive: @escaping @Sendable (String) -> Bool = { _ in true }
  ) async -> Bool {
    let waiter = AudioFenceWaiter()
    let inputTrackIDs = queue.sync {
      guard let audioBoundary = committedAudioBoundary, audioBoundary.previous === service else {
        return Set<String>()
      }
      return audioBoundary.inputTrackIDs
    }
    let availabilityMonitor = Task { [weak self] in
      while !waiter.isFinished && !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        guard !Task.isCancelled else { return }
        let inactiveTrackIDs = Set(inputTrackIDs.filter { !isInputTrackActive($0) })
        guard !inactiveTrackIDs.isEmpty else { continue }
        self?.queue.async { [weak self] in
          guard let self, var audioBoundary = self.committedAudioBoundary,
            audioBoundary.previous === service
          else { return }
          audioBoundary.didReachInputFences.formUnion(inactiveTrackIDs)
          self.committedAudioBoundary = audioBoundary
          self.completeAudioFenceWaitersIfReady()
        }
      }
    }
    let result = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        waiter.install(continuation)
        queue.async { [self] in
          guard !waiter.isFinished else { return }
          guard var audioBoundary = committedAudioBoundary,
            audioBoundary.previous === service
          else {
            waiter.finish(returning: true)
            return
          }
          if audioBoundary.hasReachedAllFences {
            committedAudioBoundary = nil
            waiter.finish(returning: true)
            return
          }
          audioBoundary.waiters.append(waiter)
          committedAudioBoundary = audioBoundary
        }
      }
    } onCancel: { [weak self] in
      waiter.finish(returning: false)
      self?.queue.async { [weak self] in
        self?.removeAudioFenceWaiter(waiter, for: service)
      }
    }
    availabilityMonitor.cancel()
    return result
  }

  private func removeAudioFenceWaiter(
    _ waiter: AudioFenceWaiter, for service: any SessionRecordServicing
  ) {
    guard var audioBoundary = committedAudioBoundary,
      audioBoundary.previous === service
    else { return }
    audioBoundary.waiters.removeAll { $0 === waiter }
    // A cancelled finalization wait abandons the old package. Future media must
    // not continue routing into that writer.
    committedAudioBoundary = audioBoundary.waiters.isEmpty ? nil : audioBoundary
  }

  func receiveVideoSynchronously(_ sampleBuffer: CMSampleBuffer, operationID: UUID) -> UUID? {
    queue.sync {
      receiveVideo(sampleBuffer, operationID: operationID)
      return takePendingCommitRequest()
    }
  }

  func receiveMainAudioSynchronously(_ sampleBuffer: CMSampleBuffer) -> UUID? {
    queue.sync {
      receiveMainAudio(sampleBuffer)
      return takePendingCommitRequest()
    }
  }

  func receiveInputAudioSynchronously(_ sampleBuffer: CMSampleBuffer, trackID: String) -> UUID? {
    queue.sync {
      receiveInputAudio(sampleBuffer, trackID: trackID)
      return takePendingCommitRequest()
    }
  }

  func rollbackPendingCut() {
    queue.sync { rollbackBoundary() }
  }

  func closeAndDrain() async -> Result<Void, ProgramOutputMediaChannelError> {
    submissionLock.withLock { submissionState.isOpen = false }
    return await withCheckedContinuation { continuation in
      let race = RecordMediaDrainRace(continuation: continuation)
      queue.async { race.finish(.success(())) }
      Task { [drainTimeout] in
        try? await Task.sleep(for: drainTimeout)
        race.finish(.failure(.drainTimedOut))
      }
    }
  }

  func enqueueRollbackPendingCut(
    completion: @escaping @MainActor @Sendable () -> Void = {}
  ) {
    // Cancellation cannot depend on admission to a potentially stalled executor.
    preparationLock.withLock { admittedPreparation }?.abandon()
    queue.async { [self] in
      rollbackBoundary()
      Task { @MainActor in completion() }
    }
  }

  func waitForPendingOperations() async {
    await withCheckedContinuation { continuation in
      queue.async {
        Task { @MainActor in continuation.resume() }
      }
    }
  }

}
