// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
@testable import LDTXCapture
@testable import LDTXProgramRuntime
import Testing

@Suite(.tags(.hard)) struct WorkspaceCameraLifecycleIntegrationTestSuite {
  @Test("LUB-1008: Stop during start waits for physical stop and repeated close joins barrier")
  func stopDuringStartWaitsForPhysicalStopAndRepeatedCloseJoinsBarrier() async throws {
    let manager = ControlledCameraManager(delayStart: true, delayStop: true)
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    try await eventually { manager.startCount == 1 }
    let closed = Counter()
    workspace.stopAndReset { closed.increment() }
    workspace.stopAndReset { closed.increment() }
    expectEqual(closed.value, 0)
    manager.completeStart(.success(()))
    try await eventually { manager.stopCount == 1 }
    expectEqual(closed.value, 0)
    manager.completeStop()
    // Coordinator fences the in-flight start with an additional idempotent stop.
    try await eventually { manager.stopCount == 2 }
    manager.completeStop()
    try await eventually { closed.value == 2 }
    expectTrue(workspace.isFullyStopped())
    expectTrue(!manager.active)
    expectEqual(manager.startCount, 1)
  }

  @Test("LUB-1008: Two camera stops cannot apply stale plan after other stop completes")
  func twoCameraStopsCannotApplyStalePlanAfterOtherStopCompletes() async throws {
    let a = ControlledCameraManager(delayStop: true)
    let b = ControlledCameraManager()
    let factory = CameraFactory([a, b])
    let workspace = factory.workspace()
    synchronize(workspace, ["A"])
    try await eventually { a.active }
    synchronize(workspace, ["A", "B"])
    try await eventually { b.active }
    let closed = Counter()
    workspace.stopAndReset { closed.increment() }
    try await eventually { a.stopCount == 1 && !b.active }
    expectEqual(closed.value, 0)
    a.completeStop()
    try await eventually { closed.value == 1 }
    expectTrue(workspace.isFullyStopped())
    expectTrue(!a.active && !b.active)
    expectTrue(a.startCount == 1 && b.startCount == 1)
  }

  @Test("LUB-1008: Old failed start cannot rollback new camera or another workspace")
  func oldFailedStartCannotRollbackNewCameraOrAnotherWorkspace() async throws {
    let a = ControlledCameraManager(delayStart: true)
    let b = ControlledCameraManager()
    let other = ControlledCameraManager()
    let workspace = CameraFactory([a, b]).workspace()
    let anotherWorkspace = self.workspace(other)
    let failedStart = Counter()
    synchronize(workspace, ["A"], completion: { _ in failedStart.increment() })
    try await eventually { a.startCount == 1 }
    synchronize(workspace, ["A", "B"])
    synchronize(anotherWorkspace, ["A"])
    try await eventually { b.active && other.active }
    a.completeStart(.failure(CaptureSessionManagerError.cannotAddInput("A")))
    try await eventually { failedStart.value == 1 }
    synchronize(workspace, ["B"])
    expectTrue(b.active && other.active)
    expectTrue(b.startCount == 1 && other.startCount == 1)
    await close(workspace)
    expectTrue(other.active)
    await close(anotherWorkspace)
  }

  @Test("LUB-1008: Same camera is shared within workspace but not across workspaces")
  func sameCameraIsSharedWithinWorkspaceButNotAcrossWorkspaces() async throws {
    let a = ControlledCameraManager()
    let b = ControlledCameraManager()
    let first = workspace(a)
    let second = workspace(b)
    synchronize(first, ["same"])
    try await eventually { a.active }
    // A different canvas/fps must neither restart nor reconfigure this camera.
    synchronize(first, ["same"], width: 1920, frameRate: 60)
    synchronize(second, ["same"])
    try await eventually { b.active }
    expectTrue(a.startCount == 1 && b.startCount == 1)
    await close(first)
    expectTrue(!a.active && b.active)
    await close(second)
  }

  @Test("LUB-1008: Late samples and failures after close cannot restart or publish")
  func lateSamplesAndFailuresAfterCloseCannotRestartOrPublish() async throws {
    let manager = ControlledCameraManager()
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    try await eventually { manager.active }
    let sample = try sampleBuffer()
    manager.emitCopied(sample)
    expectTrue(workspace.latestFrame(forCameraID: "A") != nil)
    await close(workspace)
    manager.emitCopied(sample)
    manager.emitCopiedFailure()
    // A FIFO fence on the reconnect executor is not exposed; absence of an
    // owned capture plus the synchronous failure callback proves rejection.
    expectTrue(workspace.latestFrame(forCameraID: "A") == nil)
    expectTrue(workspace.reconnectAttemptForTesting(cameraID: "A") == nil)
    expectEqual(manager.startCount, 1)
    expectTrue(workspace.isFullyStopped())
  }

  @Test("LUB-1008: Callbacks from earlier session cannot contaminate replacement session")
  func callbacksFromEarlierSessionCannotContaminateReplacementSession() async throws {
    let manager = ControlledCameraManager()
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    try await eventually { manager.active }
    let oldSample = manager.sampleCallback
    let oldFailure = manager.failureCallback
    await withCheckedContinuation { continuation in
      workspace.restartAllCaptureSessions { _ in continuation.resume() }
    }
    expectEqual(manager.startCount, 2)
    let sample = try sampleBuffer()
    oldSample?(CapturedSample(sourceKey: "A", deviceID: "A", kind: .video, sampleBuffer: sample))
    oldFailure?(.deviceDisconnected(deviceID: "A"))
    expectTrue(workspace.latestFrame(forCameraID: "A") == nil)
    expectEqual(workspace.reconnectAttemptForTesting(cameraID: "A"), 0)
    manager.emitCopied(sample)
    expectTrue(workspace.latestFrame(forCameraID: "A") != nil)
    await close(workspace)
  }

  @Test("LUB-1008: Rejected restart does not queue cleanup beyond close barrier")
  func rejectedRestartDoesNotQueueCleanupBeyondCloseBarrier() async throws {
    let manager = ControlledCameraManager(delayStop: true)
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    try await eventually { manager.active }
    let restarted = Counter()
    let closed = Counter()
    workspace.restartAllCaptureSessions { _ in restarted.increment() }
    try await eventually { manager.stopCount == 1 }
    workspace.stopAndReset { closed.increment() }
    manager.completeStop()
    try await eventually { manager.stopCount == 2 && restarted.value == 1 }
    expectEqual(closed.value, 0)
    manager.completeStop()
    try await eventually { closed.value == 1 }
    expectTrue(workspace.isFullyStopped())
    expectTrue(manager.stopCount == 2 && manager.startCount == 1)
    expectTrue(!manager.active)
  }

  @Test("LUB-1008: Close during multi camera restart does not stop retired remainder again")
  func closeDuringMultiCameraRestartDoesNotStopRetiredRemainderAgain() async throws {
    let a = ControlledCameraManager(delayStop: true)
    let b = ControlledCameraManager(delayStop: true)
    let workspace = CameraFactory([a, b]).workspace()
    synchronize(workspace, ["A"])
    try await eventually { a.active }
    synchronize(workspace, ["A", "B"])
    try await eventually { b.active }
    let restarted = Counter()
    let closed = Counter()
    workspace.restartAllCaptureSessions { _ in restarted.increment() }
    try await eventually { a.stopCount + b.stopCount == 1 }
    let first = a.stopCount == 1 ? a : b
    let other = a.stopCount == 1 ? b : a
    workspace.stopAndReset { closed.increment() }
    try await eventually { other.stopCount == 1 }
    other.completeStop()
    expectEqual(closed.value, 0)
    first.completeStop()
    try await eventually { first.stopCount == 2 && restarted.value == 1 }
    expectEqual(closed.value, 0)
    first.completeStop()
    try await eventually { closed.value == 1 }
    expectTrue(workspace.isFullyStopped())
    expectTrue(first.stopCount == 2 && other.stopCount == 1)
    expectTrue(a.startCount == 1 && b.startCount == 1)
  }

  @Test("LUB-1008: Close during normal reconnect drains stop without restart")
  func closeDuringNormalReconnectDrainsStopWithoutRestart() async throws {
    let manager = ControlledCameraManager(delayStop: true)
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    try await eventually { manager.active }
    // Exercise the production failure -> reconnect queue, not restartAll.
    manager.emitCopiedFailure()
    try await eventually { manager.stopCount == 1 }
    let closed = Counter()
    workspace.stopAndReset { closed.increment() }
    manager.completeStop()
    try await eventually { manager.stopCount == 2 }
    expectEqual(closed.value, 0)
    manager.completeStop()
    try await eventually { closed.value == 1 }
    manager.emitCopiedFailure()
    expectTrue(workspace.isFullyStopped())
    expectTrue(manager.startCount == 1 && manager.stopCount == 2)
    expectTrue(workspace.reconnectAttemptForTesting(cameraID: "A") == nil)
  }

  @Test("A starting camera is preparing and a failed camera is unavailable")
  func startingCameraIsPreparingAndFailedCameraIsUnavailable() async throws {
    let manager = ControlledCameraManager(delayStart: true)
    let workspace = workspace(manager)
    synchronize(workspace, ["A"])
    expectTrue(isPreparing(workspace.frameAvailability(forCameraID: "A")))
    try await eventually { manager.startCount == 1 }
    expectTrue(isPreparing(workspace.frameAvailability(forCameraID: "A")))
    manager.completeStart(.success(()))
    expectTrue(isPreparing(workspace.frameAvailability(forCameraID: "A")))
    let sample = try sampleBuffer()
    manager.emitCopied(sample)
    expectTrue(hasFrame(workspace.frameAvailability(forCameraID: "A")))
    manager.emitCopiedFailure()
    expectTrue(isUnavailable(workspace.frameAvailability(forCameraID: "A")))
    try await eventually { manager.startCount == 2 }
    manager.completeStart(.success(()))
    // Still reconnecting until a frame arrives again.
    expectTrue(isUnavailable(workspace.frameAvailability(forCameraID: "A")))
    manager.emitCopied(sample)
    expectTrue(hasFrame(workspace.frameAvailability(forCameraID: "A")))
    await close(workspace)
    expectTrue(isUnavailable(workspace.frameAvailability(forCameraID: "A")))
  }

  @Test("A camera failing while running is reported as reconnecting until a frame arrives")
  func cameraFailingWhileRunningIsReportedAsReconnecting() async throws {
    let manager = ControlledCameraManager()
    let workspace = workspace(manager)
    let changes = Counter()
    workspace.setReconnectingCamerasDidChange { changes.increment() }
    synchronize(workspace, ["A"])
    try await eventually { manager.active }
    let sample = try sampleBuffer()
    manager.emitCopied(sample)
    expectTrue(workspace.reconnectingCameraIDs().isEmpty)
    expectEqual(changes.value, 0)
    manager.emitCopiedFailure()
    expectEqual(workspace.reconnectingCameraIDs(), ["A"])
    expectEqual(changes.value, 1)
    try await eventually { manager.startCount == 2 }
    manager.emitCopied(sample)
    expectTrue(workspace.reconnectingCameraIDs().isEmpty)
    expectEqual(changes.value, 2)
    manager.emitCopied(sample)
    expectEqual(changes.value, 2)
    await close(workspace)
  }

  @Test("A disconnected or unstartable camera is unavailable")
  func disconnectedOrUnstartableCameraIsUnavailable() async throws {
    let manager = ControlledCameraManager(delayStart: true)
    let workspace = workspace(manager)
    workspace.synchronizePhysicalInputCaptures(
      videoCameraIDs: ["A", "missing"], audioDeviceIDs: [], availableCameraIDs: ["A"],
      canvasWidth: 320, canvasHeight: 180, frameRate: 30, completionHandler: { _ in })
    expectTrue(isUnavailable(workspace.frameAvailability(forCameraID: "missing")))
    try await eventually { manager.startCount == 1 }
    manager.completeStart(.failure(CancellationError()))
    try await eventually { isUnavailable(workspace.frameAvailability(forCameraID: "A")) }
    await close(workspace)
  }

  private func isPreparing(
    _ availability: WorkspaceCaptureSessionCoordinator.CameraFrameAvailability
  ) -> Bool {
    if case .preparing = availability { return true }
    return false
  }
  private func isUnavailable(
    _ availability: WorkspaceCaptureSessionCoordinator.CameraFrameAvailability
  ) -> Bool {
    if case .unavailable = availability { return true }
    return false
  }
  private func hasFrame(
    _ availability: WorkspaceCaptureSessionCoordinator.CameraFrameAvailability
  ) -> Bool {
    if case .frame = availability { return true }
    return false
  }

  private func workspace(_ manager: ControlledCameraManager) -> WorkspaceCaptureSessionCoordinator {
    CameraFactory([manager]).workspace()
  }
  private func synchronize(
    _ workspace: WorkspaceCaptureSessionCoordinator, _ ids: Set<String>, width: Int = 320,
    frameRate: Int = 30, completion: @escaping @Sendable (Set<String>) -> Void = { _ in }
  ) {
    workspace.synchronizePhysicalInputCaptures(
      videoCameraIDs: ids, audioDeviceIDs: [], availableCameraIDs: ids,
      canvasWidth: width, canvasHeight: 180, frameRate: frameRate, completionHandler: completion)
  }
  private func close(_ workspace: WorkspaceCaptureSessionCoordinator) async {
    await withCheckedContinuation { continuation in workspace.stopAndReset { continuation.resume() }
    }
  }
  private func eventually(_ predicate: () -> Bool) async throws {
    for _ in 0..<1000 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(1))
    }
    expectTrue(predicate())
  }
  private func sampleBuffer() throws -> CMSampleBuffer {
    var buffer: CVPixelBuffer?
    try require(
      CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
    let pixel = try require(buffer)
    var description: CMVideoFormatDescription?
    try require(
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: nil, imageBuffer: pixel, formatDescriptionOut: &description) == noErr)
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 30),
      presentationTimeStamp: CMTime(value: 7, timescale: 30), decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    try require(
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: nil, imageBuffer: pixel, formatDescription: #require(description),
        sampleTiming: &timing, sampleBufferOut: &sample) == noErr)
    return try require(sample)
  }
}

private final class Counter: @unchecked Sendable {
  let lock = NSLock()
  var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}

private final class CameraFactory: @unchecked Sendable {
  let lock = NSLock()
  var managers: [ControlledCameraManager]
  init(_ managers: [ControlledCameraManager]) { self.managers = managers }
  func workspace() -> WorkspaceCaptureSessionCoordinator {
    WorkspaceCaptureSessionCoordinator(
      captureServiceFactory: { [self] in
        let manager = lock.withLock { managers.removeFirst() }
        return CameraCaptureService(manager: manager)
      }, audioCaptureServiceFactory: { SilentAudioCapture() })
  }
}

private final class SilentAudioCapture: ProgramAudioCaptureStreaming, @unchecked Sendable {
  func startAudioCapture(
    audioDeviceID: String?,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    handler: @escaping @Sendable (CMSampleBuffer) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) { completionHandler(.success(())) }
  func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
}

private final class ControlledCameraManager: CameraCaptureSessionManaging, @unchecked Sendable {
  private let lock = NSLock()
  private let delayStart: Bool
  private let delayStop: Bool
  private var starts = 0
  private var stops = 0
  private var running = false
  private var startCompletion: (@Sendable (Result<Void, any Error>) -> Void)?
  private var stopCompletion: (@Sendable () -> Void)?
  private var copiedSample: CaptureSessionManager.SampleHandler?
  private var copiedFailure: CaptureSessionManager.FailureHandler?
  var active: Bool { lock.withLock { running } }
  var startCount: Int { lock.withLock { starts } }
  var stopCount: Int { lock.withLock { stops } }
  var sampleCallback: CaptureSessionManager.SampleHandler? { lock.withLock { copiedSample } }
  var failureCallback: CaptureSessionManager.FailureHandler? { lock.withLock { copiedFailure } }
  init(delayStart: Bool = false, delayStop: Bool = false) {
    self.delayStart = delayStart
    self.delayStop = delayStop
  }
  func availableCameras() -> [CameraCaptureSource] { [] }
  func start(
    request: CaptureSessionRequest, handler: @escaping CaptureSessionManager.SampleHandler,
    failureHandler: @escaping CaptureSessionManager.FailureHandler,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    lock.withLock {
      starts += 1
      startCompletion = completionHandler
      copiedSample = handler
      copiedFailure = failureHandler
    }
    if !delayStart { completeStart(.success(())) }
  }
  func stop(completionHandler: @escaping @Sendable () -> Void) {
    lock.withLock {
      stops += 1
      stopCompletion = completionHandler
    }
    if !delayStop { completeStop() }
  }
  func completeStart(_ result: Result<Void, any Error>) {
    let completion = lock.withLock {
      if case .success = result { running = true }
      let callback = startCompletion
      startCompletion = nil
      return callback
    }
    completion?(result)
  }
  func completeStop() {
    let completion = lock.withLock {
      running = false
      let callback = stopCompletion
      stopCompletion = nil
      return callback
    }
    completion?()
  }
  func emitCopied(_ sample: CMSampleBuffer) {
    sampleCallback?(
      CapturedSample(sourceKey: "A", deviceID: "A", kind: .video, sampleBuffer: sample))
  }
  func emitCopiedFailure() { failureCallback?(.deviceDisconnected(deviceID: "A")) }
}
