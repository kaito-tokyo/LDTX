// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCapture
import LDTXCorelibs
import LDTXProgramRendering
@testable import LDTXProgramRuntime
import Testing

@Suite(.tags(.hard), .serialized)
struct ManualCapturePipelineIntegrationTestSuite {
  @Test("LUB-1008: Structured assignment result separates unavailable from failed capture start")
  func structuredAssignmentResultSeparatesUnavailableFromFailedCaptureStart() async {
    let coordinator = WorkspaceCaptureSessionCoordinator()
    let cameraID = "nonexistent-camera-\(UUID())"
    let unavailable = await withCheckedContinuation { continuation in
      coordinator.synchronizePhysicalInputCaptures(
        videoCameraIDs: [cameraID], audioDeviceIDs: [], availableCameraIDs: [],
        canvasWidth: 320, canvasHeight: 180, frameRate: 30,
        completionHandler: { continuation.resume(returning: $0) })
    }
    expectEqual(unavailable.unavailableCameraIDs, [cameraID])
    expectTrue(unavailable.failures.isEmpty)
    expectTrue(unavailable.operationError == nil)
    // Exercise AVFoundation discovery, but never open an actual camera.
    let failed = await withCheckedContinuation { continuation in
      coordinator.synchronizePhysicalInputCaptures(
        videoCameraIDs: [cameraID], audioDeviceIDs: [], availableCameraIDs: [cameraID],
        canvasWidth: 320, canvasHeight: 180, frameRate: 30,
        completionHandler: { continuation.resume(returning: $0) })
    }
    expectTrue(failed.unavailableCameraIDs.isEmpty)
    expectEqual(Set(failed.failures.keys), [cameraID])
    expectTrue(failed.operationError == nil)
    await withCheckedContinuation { continuation in
      coordinator.stopAndReset { continuation.resume() }
    }
  }

  @Test("LUB-1008: Runtime failure invalidates frame and restarts capture")
  func runtimeFailureInvalidatesFrameAndRestartsCapture() async throws {
    let service = ManualCameraCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let failures: Set<String> = await withCheckedContinuation { continuation in
      coordinator.synchronizeReportingFailedCameraIDs(
        videoCameraIDs: ["virtual-camera"],
        audioDeviceIDs: [],
        availableCameraIDs: ["virtual-camera"],
        canvasWidth: 320,
        canvasHeight: 180,
        frameRate: 60,
        completionHandler: { continuation.resume(returning: $0) }
      )
    }
    assertEqual(failures, [])
    _ = try unwrap(service.emitVideo(frameIndex: 1))
    assertNotNil(coordinator.latestFrame(forCameraID: "virtual-camera"))

    service.emitRuntimeFailure(.deviceDisconnected(deviceID: "virtual-camera"))

    assertNil(coordinator.latestFrame(forCameraID: "virtual-camera"))
    for _ in 0..<100 where service.startCount < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    assertEqual(service.startCount, 2)
    assertNotNil(service.request)
    assertEqual(coordinator.reconnectAttemptForTesting(cameraID: "virtual-camera"), 1)
    _ = try unwrap(service.emitVideo(frameIndex: 2))
    assertNotNil(coordinator.latestFrame(forCameraID: "virtual-camera"))
    assertEqual(coordinator.reconnectAttemptForTesting(cameraID: "virtual-camera"), 0)
    await withCheckedContinuation { continuation in
      coordinator.stopAndReset { continuation.resume() }
    }
  }

  @Test("LUB-1008: Accepted frame cancels pending delayed reconnect")
  func acceptedFrameCancelsPendingDelayedReconnect() async throws {
    let service = ManualCameraCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let failures: Set<String> = await withCheckedContinuation { continuation in
      coordinator.synchronizeReportingFailedCameraIDs(
        videoCameraIDs: ["virtual-camera"],
        audioDeviceIDs: [],
        availableCameraIDs: ["virtual-camera"],
        canvasWidth: 320,
        canvasHeight: 180,
        frameRate: 60,
        completionHandler: { continuation.resume(returning: $0) }
      )
    }
    assertEqual(failures, [])

    service.emitRuntimeFailure(.deviceDisconnected(deviceID: "virtual-camera"))
    for _ in 0..<100 where service.startCount < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    assertEqual(service.startCount, 2)

    service.emitRuntimeFailure(.deviceDisconnected(deviceID: "virtual-camera"))
    // The second failure waits 250 ms before reconnecting, so the frame arrives first.
    assertTrue(coordinator.hasPendingReconnectForTesting(cameraID: "virtual-camera"))
    assertNotNil(try service.emitVideo(frameIndex: 1))
    assertFalse(coordinator.hasPendingReconnectForTesting(cameraID: "virtual-camera"))
    assertEqual(coordinator.reconnectAttemptForTesting(cameraID: "virtual-camera"), 0)
    assertEqual(service.startCount, 2)

    await withCheckedContinuation { continuation in
      coordinator.stopAndReset { continuation.resume() }
    }
  }

  @Test("LUB-1008: Renderer does not reuse output buffers retained by consumers")
  func rendererDoesNotReuseOutputBuffersRetainedByConsumers() throws {
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let configuration = ProgramRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(component: .fillSolidColor(FillSolidColorComponent()))
      ]),
      audioChannels: [],
      canvasWidth: 320,
      canvasHeight: 180,
      outputWidth: 320,
      outputHeight: 180,
      frameRate: 60,
      timeSeconds: 0,
      videoPTSMasterCameraID: nil,
      cameraIDsByInputKey: [:],
      inputDeviceNamesByInputKey: [:],
      cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: []
    )
    renderer.beginSession(1)
    defer { renderer.endSession(1) }

    let frames = try (1...4).map {
      try renderer.render(configuration: configuration, sessionID: 1, frameID: UInt64($0))
    }

    for (index, frame) in frames.enumerated() {
      for retainedFrame in frames[..<index] {
        assertFalse(frame.pixelBuffer === retainedFrame.pixelBuffer)
      }
    }
  }

  @Test("LUB-1008: Runtime visibility changes only composition and preserves PTS and pipeline")
  func runtimeVisibilityChangesOnlyCompositionAndPreservesPTSAndPipeline() async throws {
    let service = ManualCameraCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let failures: Set<String> = await withCheckedContinuation { continuation in
      coordinator.synchronizeReportingFailedCameraIDs(
        videoCameraIDs: ["virtual-camera"],
        audioDeviceIDs: [],
        availableCameraIDs: ["virtual-camera"],
        canvasWidth: 320,
        canvasHeight: 180,
        frameRate: 60,
        completionHandler: { continuation.resume(returning: $0) }
      )
    }
    assertEqual(failures, [])
    let firstSample = try unwrap(service.emitVideo(frameIndex: 7))
    let cameraStep = CompositeProgramStep(
      component: .inputCameraDevice(InputDeviceComponent())
    )
    let composite = CompositeProgramDefinition(steps: [cameraStep])
    let inputKey = composite.inputCameraDeviceMappingKey(for: cameraStep)
    let configuration = ProgramRuntimeConfiguration(
      composite: composite,
      audioChannels: [],
      canvasWidth: 320,
      canvasHeight: 180,
      outputWidth: 320,
      outputHeight: 180,
      frameRate: 60,
      timeSeconds: 0,
      videoPTSMasterCameraID: "virtual-camera",
      cameraIDsByInputKey: [inputKey: "virtual-camera"],
      inputDeviceNamesByInputKey: [inputKey: "Virtual camera"],
      cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: []
    )
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: coordinator
    )
    renderer.beginSession(1)

    let visible = try renderer.render(configuration: configuration, sessionID: 1, frameID: 1)
    renderer.updateProgramPreferences(
      ProgramPreferences(videoLayersByProgramName: [
        configuration.videoLayerProgramName: [
          VideoLayerPreference(componentName: cameraStep.name, isHidden: true)
        ]
      ])
    )
    let hiddenSample = try unwrap(service.emitVideo(frameIndex: 8))
    let hiddenCapturedPixelBuffer = try unwrap(CMSampleBufferGetImageBuffer(hiddenSample))
    let hidden = try renderer.render(configuration: configuration, sessionID: 1, frameID: 2)
    let capturedWhileHidden = try unwrap(
      coordinator.latestFrame(forCameraID: "virtual-camera")
    )
    renderer.updateProgramPreferences(ProgramPreferences())
    let finalSample = try unwrap(service.emitVideo(frameIndex: 9))
    let visibleAgain = try renderer.render(configuration: configuration, sessionID: 1, frameID: 3)

    assertEqual(visible.presentationTime, firstSample.presentationTimeStamp)
    assertEqual(hidden.presentationTime, hiddenSample.presentationTimeStamp)
    assertEqual(visibleAgain.presentationTime, finalSample.presentationTimeStamp)
    assertEqual(visible.videoPipelineID, hidden.videoPipelineID)
    assertEqual(hidden.videoPipelineID, visibleAgain.videoPipelineID)
    assertTrue(capturedWhileHidden.pixelBuffer === hiddenCapturedPixelBuffer)
    assertEqual(capturedWhileHidden.sourcePresentationTime, hiddenSample.presentationTimeStamp)
    assertEqual(capturedWhileHidden.sequenceNumber, 2)
    assertNotEqual(lumaHash(visible.pixelBuffer), lumaHash(hidden.pixelBuffer))
    assertNotEqual(lumaHash(hidden.pixelBuffer), lumaHash(visibleAgain.pixelBuffer))

    renderer.endSession(1)
    await withCheckedContinuation { continuation in
      coordinator.stopAndReset { continuation.resume() }
    }
  }

  @Test("LUB-1008: Close waits for previously removed camera physical stop")
  func closeWaitsForPreviouslyRemovedCameraPhysicalStop() async {
    let service = DelayedStopCameraService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    coordinator.synchronizeReportingFailedCameraIDs(
      videoCameraIDs: ["camera"], audioDeviceIDs: [], availableCameraIDs: ["camera"],
      canvasWidth: 320, canvasHeight: 180, frameRate: 30, completionHandler: { _ in })
    coordinator.synchronizeReportingFailedCameraIDs(
      videoCameraIDs: [], audioDeviceIDs: [], availableCameraIDs: [],
      canvasWidth: 320, canvasHeight: 180, frameRate: 30, completionHandler: { _ in })
    let stopped = expectation(description: "physical camera drained")
    coordinator.stopAndReset { stopped.fulfill() }
    expectTrue(!coordinator.isFullyStopped())
    service.completeStops()
    await fulfillment(of: [stopped], timeout: 1)
    expectTrue(coordinator.isFullyStopped())
  }

  @Test("LUB-1008: Stop waits for in flight start and stops it after completion")
  func stopWaitsForInFlightStartAndStopsItAfterCompletion() async {
    let service = DelayedStartCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let startRequested = expectation(description: "start requested")
    service.startRequested = { startRequested.fulfill() }

    coordinator.synchronizeReportingFailedCameraIDs(
      videoCameraIDs: ["virtual-camera"],
      audioDeviceIDs: [],
      availableCameraIDs: ["virtual-camera"],
      canvasWidth: 320,
      canvasHeight: 180,
      frameRate: 60,
      completionHandler: { _ in }
    )
    await fulfillment(of: [startRequested], timeout: 1)

    let stopped = expectation(description: "fully stopped")
    coordinator.stopAndReset { stopped.fulfill() }
    assertFalse(coordinator.isFullyStopped())

    service.completeStart()
    await fulfillment(of: [stopped], timeout: 1)
    assertTrue(coordinator.isFullyStopped())
    assertGreaterThanOrEqual(service.stopCount, 2)
  }

  @Test("LUB-1008: Manual device does not produce frames until explicitly driven")
  func manualDeviceDoesNotProduceFramesUntilExplicitlyDriven() async throws {
    let service = ManualCameraCaptureService()
    let recorder = SampleRecorder()

    try await withCheckedThrowingContinuation { continuation in
      service.startCameraCapture(
        cameraID: "virtual-camera",
        targetWidth: 320,
        targetHeight: 180,
        frameRate: 60,
        configurationHandler: nil,
        handler: { sampleBuffer, kind in
          recorder.append(sampleBuffer, kind: kind)
        },
        completionHandler: { result in
          continuation.resume(with: result)
        }
      )
    }

    assertEqual(recorder.count, 0)
    assertEqual(
      service.request,
      ManualCameraCaptureService.Request(
        cameraID: "virtual-camera",
        targetWidth: 320,
        targetHeight: 180,
        frameRate: 60,
      )
    )

    let sampleBuffer = try unwrap(service.emitVideo(frameIndex: 7))

    assertEqual(recorder.count, 1)
    assertEqual(recorder.kinds, [.video])
    assertEqual(
      sampleBuffer.presentationTimeStamp,
      CMTime(value: 7, timescale: 60)
    )

    assertNotNil(try service.scheduleVideo(frameIndex: 8, atNanoseconds: 25_000_000))
    assertNotNil(try service.scheduleVideo(frameIndex: 9, atNanoseconds: 25_000_000))
    assertEqual(service.advance(toNanoseconds: 24_999_999), 0)
    assertEqual(recorder.count, 1)
    assertEqual(service.advance(toNanoseconds: 25_000_000), 2)
    assertEqual(
      recorder.presentationTimes,
      [
        CMTime(value: 7, timescale: 60),
        CMTime(value: 8, timescale: 60),
        CMTime(value: 9, timescale: 60),
      ]
    )

    service.stop()
    assertNil(service.request)
    assertNil(try service.emitVideo(frameIndex: 8))
    assertEqual(recorder.count, 3)
  }

  @Test("LUB-1008: Coordinator uses PTS from manually delivered device frames")
  func coordinatorUsesPTSFromManuallyDeliveredDeviceFrames() async throws {
    let service = ManualCameraCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(
      captureServiceFactory: { service }
    )
    assertNil(coordinator.latestFrame(forCameraID: "virtual-camera"))

    let failedCameraIDs: Set<String> = await withCheckedContinuation { continuation in
      coordinator.synchronizeReportingFailedCameraIDs(
        videoCameraIDs: ["virtual-camera"],
        audioDeviceIDs: [],
        availableCameraIDs: ["virtual-camera"],
        canvasWidth: 320,
        canvasHeight: 180,
        frameRate: 60,
        completionHandler: { failedCameraIDs in
          continuation.resume(returning: failedCameraIDs)
        }
      )
    }
    assertEqual(failedCameraIDs, [])

    assertNotNil(try service.scheduleVideo(frameIndex: 3, atNanoseconds: 50_000_000))
    assertNotNil(try service.scheduleVideo(frameIndex: 9, atNanoseconds: 150_000_000))
    assertEqual(service.advance(toNanoseconds: 49_000_000), 0)
    assertEqual(service.advance(toNanoseconds: 50_000_000), 1)
    try await waitForFrame(coordinator, presentationTime: CMTime(value: 3, timescale: 60))
    let firstFrameValue = coordinator.latestFrame(forCameraID: "virtual-camera")
    let firstFrame = try unwrap(firstFrameValue)
    assertEqual(firstFrame.sourcePresentationTime, CMTime(value: 3, timescale: 60))

    // Advancing the virtual delivery clock models delayed or dropped device
    // frames without sleeping or coupling delivery time to sample PTS.
    assertEqual(service.advance(toNanoseconds: 149_000_000), 0)
    assertEqual(service.advance(toNanoseconds: 150_000_000), 1)
    try await waitForFrame(coordinator, presentationTime: CMTime(value: 9, timescale: 60))
    let secondFrameValue = coordinator.latestFrame(forCameraID: "virtual-camera")
    let secondFrame = try unwrap(secondFrameValue)
    assertEqual(secondFrame.sourcePresentationTime, CMTime(value: 9, timescale: 60))
    assertEqual(
      secondFrame.sourcePresentationTime - firstFrame.sourcePresentationTime,
      CMTime(value: 6, timescale: 60)
    )

    await withCheckedContinuation { continuation in
      coordinator.stopAndReset {
        continuation.resume()
      }
    }
  }

  @Test("LUB-1008: Coordinator does not continue video timeline across capture restart")
  func coordinatorDoesNotContinueVideoTimelineAcrossCaptureRestart() async throws {
    let service = ManualCameraCaptureService()
    let coordinator = WorkspaceCaptureSessionCoordinator(captureServiceFactory: { service })
    let initialFailures: Set<String> = await withCheckedContinuation { continuation in
      coordinator.synchronizeReportingFailedCameraIDs(
        videoCameraIDs: ["virtual-camera"],
        audioDeviceIDs: [],
        availableCameraIDs: ["virtual-camera"],
        canvasWidth: 320,
        canvasHeight: 180,
        frameRate: 60,
        completionHandler: { continuation.resume(returning: $0) }
      )
    }
    assertEqual(initialFailures, [])
    assertNotNil(try service.emitVideo(frameIndex: 120))
    let frameBeforeRestart = try unwrap(
      coordinator.latestFrame(forCameraID: "virtual-camera")
    )

    // A device failure restarts the capture through the reconnect path.
    service.emitRuntimeFailure(.deviceDisconnected(deviceID: "virtual-camera"))
    for _ in 0..<100 where service.startCount < 2 {
      try await Task.sleep(for: .milliseconds(10))
    }
    assertEqual(service.startCount, 2)
    assertNil(coordinator.latestFrame(forCameraID: "virtual-camera"))
    assertNotNil(try service.emitVideo(frameIndex: 1))
    let frameAfterRestart = try unwrap(
      coordinator.latestFrame(forCameraID: "virtual-camera")
    )

    assertNotEqual(frameBeforeRestart.captureSessionID, frameAfterRestart.captureSessionID)
    assertEqual(frameAfterRestart.sequenceNumber, 1)
    assertEqual(frameAfterRestart.sourcePresentationTime, CMTime(value: 1, timescale: 60))

    await withCheckedContinuation { continuation in
      coordinator.stopAndReset { continuation.resume() }
    }
  }

  private func expectation(description: String) -> TestExpectation {
    TestExpectation(description: description)
  }

  private func fulfillment(of expectations: [TestExpectation], timeout: TimeInterval) async {
    let deadline = DispatchTime.now() + timeout
    for expectation in expectations {
      let fulfilled = await Task.detached { expectation.wait(until: deadline) }.value
      if !fulfilled {
        Issue.record(TestFailure("Timed out waiting for \(expectation.description)"))
      }
    }
  }
}

private final class TestExpectation: @unchecked Sendable {
  let description: String
  private let semaphore = DispatchSemaphore(value: 0)

  init(description: String) { self.description = description }
  func fulfill() { semaphore.signal() }
  func wait(until deadline: DispatchTime) -> Bool { semaphore.wait(timeout: deadline) == .success }
}

private struct TestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func assertEqual<Value: Equatable>(_ actual: Value, _ expected: Value) {
  if actual != expected { Issue.record(TestFailure("Expected \(expected), got \(actual)")) }
}

private func assertNotEqual<Value: Equatable>(_ actual: Value, _ expected: Value) {
  if actual == expected { Issue.record(TestFailure("Values unexpectedly equal: \(actual)")) }
}

private func assertTrue(_ value: Bool) {
  if !value { Issue.record(TestFailure("Expected true")) }
}

private func assertFalse(_ value: Bool) {
  if value { Issue.record(TestFailure("Expected false")) }
}

private func assertGreaterThanOrEqual<Value: Comparable>(_ actual: Value, _ expected: Value) {
  if actual < expected {
    Issue.record(TestFailure("Expected \(actual) to be at least \(expected)"))
  }
}

private func assertNil<Value>(_ value: Value?) {
  if value != nil { Issue.record(TestFailure("Expected nil")) }
}

private func assertNotNil<Value>(_ value: Value?) {
  if value == nil { Issue.record(TestFailure("Expected non-nil value")) }
}

private func unwrap<Value>(_ value: Value?) throws -> Value { try require(value) }

private func lumaHash(_ pixelBuffer: CVPixelBuffer) -> UInt64 {
  CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
  defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
  guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0 }
  let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
  let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
  let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  for row in 0..<height {
    for column in 0..<CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) {
      hash ^= UInt64(bytes[row * bytesPerRow + column])
      hash &*= 0x0000_0100_0000_01b3
    }
  }
  return hash
}

private final class DelayedStartCaptureService: CameraCaptureStreaming, @unchecked Sendable {
  private let lock = NSLock()
  private var startCompletion: (@Sendable (Result<Void, any Error>) -> Void)?
  private var recordedStopCount = 0
  var startRequested: (@Sendable () -> Void)?

  var stopCount: Int { lock.withLock { recordedStopCount } }

  func startCameraCapture(
    cameraID _: String,
    targetWidth _: Int,
    targetHeight _: Int,
    frameRate _: Int,
    failureHandler _: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    configurationHandler _: (@Sendable (String) -> Void)?,
    handler _: @escaping @Sendable (CMSampleBuffer, CameraCaptureSampleKind) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    lock.withLock { startCompletion = completionHandler }
    startRequested?()
  }

  func stop(completionHandler: @escaping @Sendable () -> Void) {
    lock.withLock { recordedStopCount += 1 }
    completionHandler()
  }

  func completeStart() {
    let completion = lock.withLock { () -> (@Sendable (Result<Void, any Error>) -> Void)? in
      defer { startCompletion = nil }
      return startCompletion
    }
    completion?(.success(()))
  }
}

/// Waits until the coordinator's latest frame for the virtual camera has `presentationTime`.
private func waitForFrame(
  _ coordinator: WorkspaceCaptureSessionCoordinator, presentationTime: CMTime
) async throws {
  for _ in 0..<1000 {
    if coordinator.latestFrame(forCameraID: "virtual-camera")?.sourcePresentationTime
      == presentationTime
    {
      return
    }
    try await Task.sleep(for: .milliseconds(1))
  }
  Issue.record("No frame with presentation time \(presentationTime.seconds) arrived.")
}

private final class SampleRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [(CMSampleBuffer, CameraCaptureSampleKind)] = []

  var count: Int {
    lock.withLock { samples.count }
  }

  var kinds: [CameraCaptureSampleKind] {
    lock.withLock { samples.map(\.1) }
  }

  var presentationTimes: [CMTime] {
    lock.withLock { samples.map { $0.0.presentationTimeStamp } }
  }

  func append(_ sampleBuffer: CMSampleBuffer, kind: CameraCaptureSampleKind) {
    lock.withLock {
      samples.append((sampleBuffer, kind))
    }
  }
}

private final class DelayedStopCameraService: CameraCaptureStreaming, @unchecked Sendable {
  private let lock = NSLock()
  private var stops: [@Sendable () -> Void] = []

  func startCameraCapture(
    cameraID: String, targetWidth: Int, targetHeight: Int, frameRate: Int,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
    configurationHandler: (@Sendable (String) -> Void)?,
    handler: @escaping @Sendable (CMSampleBuffer, CameraCaptureSampleKind) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) { completionHandler(.success(())) }

  func stop(completionHandler: @escaping @Sendable () -> Void) {
    lock.withLock { stops.append(completionHandler) }
  }

  func completeStops() {
    let completions = lock.withLock {
      let result = stops
      stops = []
      return result
    }
    for completion in completions { completion() }
  }
}

extension WorkspaceCaptureSessionCoordinator {
  /// Synchronizes and reports every requested camera that is unavailable or failed, or all of
  /// them when the synchronization itself could not run.
  fileprivate func synchronizeReportingFailedCameraIDs(
    videoCameraIDs: Set<String>, audioDeviceIDs: Set<String>, availableCameraIDs: Set<String>,
    canvasWidth: Int, canvasHeight: Int, frameRate: Int,
    completionHandler: @escaping @Sendable (Set<String>) -> Void
  ) {
    synchronizePhysicalInputCaptures(
      videoCameraIDs: videoCameraIDs, audioDeviceIDs: audioDeviceIDs,
      availableCameraIDs: availableCameraIDs, canvasWidth: canvasWidth,
      canvasHeight: canvasHeight, frameRate: frameRate
    ) { result in
      completionHandler(
        result.operationError == nil ? result.unavailableOrFailedCameraIDs : videoCameraIDs)
    }
  }
}
