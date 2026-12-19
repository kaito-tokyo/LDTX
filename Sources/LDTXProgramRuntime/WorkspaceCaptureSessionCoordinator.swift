// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCapture
import LDTXCorelibs
import OSLog

// @unchecked Sendable: All mutable state, including the capture and audio-capture registries, the
// counters and the stop handlers, is read and written only while holding the recursive `stateLock`,
// and the capture objects it owns are never exposed outside it.
public final class WorkspaceCaptureSessionCoordinator: @unchecked Sendable {
  public let audioEngine: WorkspaceAudioEngine

  public struct SynchronizationResult: Sendable {
    public let unavailableCameraIDs: Set<String>
    public let failures: [String: NSError]
    public let operationError: NSError?

    public var unavailableOrFailedCameraIDs: Set<String> {
      unavailableCameraIDs.union(failures.keys)
    }
  }

  public struct AudioSubscription: Hashable, Sendable {
    let id: UUID
    let deviceID: String
  }

  private static let logger = Logger(
    subsystem: "tokyo.kaito.ldtx",
    category: "WorkspaceCaptureSessionCoordinator"
  )
  private static let reconnectQueue = DispatchQueue(
    label: "tokyo.kaito.ldtx.WorkspaceCaptureSessionCoordinator.reconnect")
  private static let reconnectDelays: [DispatchTimeInterval] = [
    .milliseconds(0), .milliseconds(250), .seconds(1), .seconds(2), .seconds(5), .seconds(10),
  ]
  private var capturesByCameraID: [String: WorkspaceCaptureSessionCapture] = [:]
  var audioCapturesByDeviceID: [String: WorkspaceAudioCapture] = [:]
  // A retired capture remains addressable only while callbacks copied before
  // retirement can still be running.  This preserves unsubscribe's callback
  // fence even after a runtime failure removes the physical capture.
  var retiredAudioCapturesByDeviceID: [String: [WorkspaceAudioCapture]] = [:]
  private var inputDeviceCaptureRequests: Set<WorkspaceCaptureSessionRequest> = []
  // Requested cameras whose last start attempt failed; cleared by the next attempt.
  private var failedStartCameraIDs: Set<String> = []
  private var reconnectingCamerasDidChange: (@Sendable () -> Void)?
  var isStopping = false
  var pendingStartCount = 0
  var pendingStopCount = 0
  private var stopCompletionHandlers: [@Sendable () -> Void] = []
  let stateLock = NSRecursiveLock()
  private let captureServiceFactory: @Sendable () -> any CameraCaptureStreaming
  let audioCaptureServiceFactory: @Sendable () -> any ProgramAudioCaptureStreaming

  public init(
    captureServiceFactory: @escaping @Sendable () -> any CameraCaptureStreaming = {
      CameraCaptureService()
    }
  ) {
    self.captureServiceFactory = captureServiceFactory
    let engine = WorkspaceAudioEngine()
    self.audioEngine = engine
    self.audioCaptureServiceFactory = { NativeAudioCapture(engine: engine) }
  }

  init(
    captureServiceFactory: @escaping @Sendable () -> any CameraCaptureStreaming,
    audioCaptureServiceFactory: @escaping @Sendable () -> any ProgramAudioCaptureStreaming
  ) {
    self.captureServiceFactory = captureServiceFactory
    self.audioEngine = WorkspaceAudioEngine(hardwareEnabled: false)
    self.audioCaptureServiceFactory = audioCaptureServiceFactory
  }

  /// Synchronizes capture hardware from concrete physical-device assignments.
  public func synchronizePhysicalInputCaptures(
    videoCameraIDs: Set<String>, audioDeviceIDs: Set<String>, availableCameraIDs: Set<String>,
    canvasWidth: Int, canvasHeight: Int, frameRate: Int,
    completionHandler: @escaping @Sendable (SynchronizationResult) -> Void
  ) {
    guard stateLock.withLock({ !isStopping }) else {
      let error = CancellationError() as NSError
      completionHandler(
        .init(
          unavailableCameraIDs: [],
          failures: Dictionary(uniqueKeysWithValues: videoCameraIDs.map { ($0, error) }),
          operationError: error))
      return
    }
    audioEngine.synchronizePhysicalInputs(audioDeviceIDs)
    let nextRequests = Set(
      videoCameraIDs.compactMap { cameraID -> WorkspaceCaptureSessionRequest? in
        guard !cameraID.isEmpty, availableCameraIDs.contains(cameraID) else { return nil }
        return WorkspaceCaptureSessionRequest(
          cameraID: cameraID,
          width: canvasWidth,
          height: canvasHeight,
          frameRate: frameRate
        )
      }
    )
    let unavailableCameraIDs = videoCameraIDs.subtracting(availableCameraIDs)
    let cameraIDs = stateLock.withLock { () -> Set<String> in
      let previousRequests = inputDeviceCaptureRequests
      inputDeviceCaptureRequests = nextRequests
      return affectedCameraIDs(
        previousRequests: previousRequests,
        nextRequests: nextRequests
      )
    }
    synchronizeCaptureResults(for: Array(cameraIDs), failures: [:]) { failures in
      completionHandler(
        .init(unavailableCameraIDs: unavailableCameraIDs, failures: failures, operationError: nil))
    }
  }

  private func synchronizeCaptureResults(
    for cameraIDs: [String], failures: [String: NSError],
    completionHandler: @escaping @Sendable ([String: NSError]) -> Void
  ) {
    guard let cameraID = cameraIDs.first else {
      completionHandler(failures)
      return
    }
    synchronizeCapture(cameraID: cameraID) { [self] result in
      var failures = failures
      if case .failure(let error) = result { failures[cameraID] = error as NSError }
      synchronizeCaptureResults(
        for: Array(cameraIDs.dropFirst()), failures: failures,
        completionHandler: completionHandler)
    }
  }

  public func releaseInputDeviceCaptures(
    completionHandler: @escaping @Sendable () -> Void = {}
  ) {
    let cameraIDs = stateLock.withLock { () -> [String] in
      let previousRequests = inputDeviceCaptureRequests
      inputDeviceCaptureRequests = []
      return Array(Set(previousRequests.map(\.cameraID)))
    }
    synchronizeCaptures(
      for: cameraIDs,
      failedCameraIDs: []
    ) { _ in
      completionHandler()
    }
  }

  public func latestVisionFrame(forCameraID cameraID: String) -> WorkspaceVisionFrame? {
    guard let frame = latestFrame(forCameraID: cameraID) else { return nil }
    return WorkspaceVisionFrame(
      pixelBuffer: frame.pixelBuffer,
      presentationTime: frame.sourcePresentationTime
    )
  }

  public func latestFrame(forCameraID cameraID: String) -> CapturedVideoFrame? {
    stateLock.withLock {
      guard let capture = capturesByCameraID[cameraID] else { return nil }
      return capture.latestFrame
    }
  }

  /// Cameras whose capture failed while running and has not delivered a frame
  /// since; they are reconnecting in the background.
  public func reconnectingCameraIDs() -> Set<String> {
    stateLock.withLock {
      Set(capturesByCameraID.compactMap { $0.value.reconnectAttempt > 0 ? $0.key : nil })
    }
  }

  /// Called, on an arbitrary thread, whenever a camera starts or stops reconnecting.
  public func setReconnectingCamerasDidChange(_ handler: (@Sendable () -> Void)?) {
    stateLock.withLock { reconnectingCamerasDidChange = handler }
  }

  public enum CameraFrameAvailability: Sendable {
    case frame(CapturedVideoFrame)
    /// The camera is requested and its capture is starting; a frame is expected.
    case preparing
    /// The camera is not requested, could not start, or failed and is reconnecting.
    case unavailable
  }

  /// Distinguishes a camera that is still starting from one that cannot deliver
  /// frames, so a Program can omit an unavailable input instead of waiting for it.
  public func frameAvailability(forCameraID cameraID: String) -> CameraFrameAvailability {
    stateLock.withLock {
      guard !isStopping else { return .unavailable }
      if let capture = capturesByCameraID[cameraID] {
        if let frame = capture.latestFrame { return .frame(frame) }
        return capture.reconnectAttempt > 0 ? .unavailable : .preparing
      }
      guard effectiveRequest(for: cameraID) != nil,
        !failedStartCameraIDs.contains(cameraID)
      else { return .unavailable }
      return .preparing
    }
  }

  @discardableResult
  public func stopAndReset(completionHandler: @escaping @Sendable () -> Void = {}) {
    // Register the entire close barrier atomically: a previously retired camera
    // may finish stopping while this snapshot is being assembled.
    let (captureServices, audioServices) = stateLock.withLock {
      () -> ([any CameraCaptureStreaming], [any ProgramAudioCaptureStreaming]) in
      isStopping = true
      stopCompletionHandlers.append(completionHandler)
      inputDeviceCaptureRequests = []
      failedStartCameraIDs = []
      let services = capturesByCameraID.values.map(\.captureService)
      for capture in capturesByCameraID.values { capture.reconnectWorkItem?.cancel() }
      capturesByCameraID = [:]
      let audioCaptures = Array(audioCapturesByDeviceID.values)
      for capture in audioCaptures where capture.isStarting { capture.mustStopAfterStart = true }
      let audioServices = audioCaptures.map(\.service)
      audioCapturesByDeviceID = [:]
      pendingStopCount += services.count + audioServices.count + 1
      return (services, audioServices)
    }
    audioEngine.stop { [weak self] in self?.completePendingStop() }
    for captureService in captureServices {
      captureService.stop { [weak self] in
        self?.completePendingStop()
      }
    }
    for captureService in audioServices {
      captureService.stop { [weak self] in self?.completePendingStop() }
    }
    finishStopIfPossible()
  }

  public func isFullyStopped() -> Bool {
    stateLock.withLock {
      !isStopping && pendingStartCount == 0 && pendingStopCount == 0
        && capturesByCameraID.isEmpty
        && audioCapturesByDeviceID.isEmpty
    }
  }

  func completePendingStop() {
    stateLock.withLock {
      pendingStopCount -= 1
    }
    finishStopIfPossible()
  }

  func finishStopIfPossible() {
    let handlers = stateLock.withLock { () -> [@Sendable () -> Void] in
      guard isStopping, pendingStartCount == 0, pendingStopCount == 0 else { return [] }
      isStopping = false
      let handlers = stopCompletionHandlers
      stopCompletionHandlers = []
      return handlers
    }
    for handler in handlers {
      handler()
    }
  }

  private func stopCapture(
    cameraID: String,
    completionHandler: @escaping @Sendable () -> Void
  ) {
    guard
      let capture = stateLock.withLock({
        let capture = capturesByCameraID.removeValue(forKey: cameraID)
        capture?.reconnectWorkItem?.cancel()
        if capture != nil { pendingStopCount += 1 }
        return capture
      })
    else {
      completionHandler()
      return
    }
    capture.captureService.stop { [self] in
      completePendingStop()
      completionHandler()
    }
  }

  private func synchronizeCaptures(
    for cameraIDs: [String],
    failedCameraIDs: Set<String>,
    completionHandler: @escaping @Sendable (Set<String>) -> Void
  ) {
    guard let cameraID = cameraIDs.first else {
      completionHandler(failedCameraIDs)
      return
    }
    synchronizeCapture(cameraID: cameraID) { [weak self] result in
      guard let self else {
        completionHandler(failedCameraIDs.union([cameraID]))
        return
      }
      var nextFailures = failedCameraIDs
      if case .failure = result {
        nextFailures.insert(cameraID)
      }
      self.synchronizeCaptures(
        for: Array(cameraIDs.dropFirst()),
        failedCameraIDs: nextFailures,
        completionHandler: completionHandler
      )
    }
  }

  private func synchronizeCapture(
    cameraID: String,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    guard
      let request = stateLock.withLock({ () -> WorkspaceCaptureSessionRequest? in
        failedStartCameraIDs.remove(cameraID)
        return effectiveRequest(for: cameraID)
      })
    else {
      stopCapture(cameraID: cameraID) {
        completionHandler(.success(()))
      }
      return
    }

    // Capture negotiation is independent of canvas dimensions and output cadence.
    if stateLock.withLock({ capturesByCameraID[cameraID] != nil }) {
      completionHandler(.success(()))
      return
    }

    let capture = WorkspaceCaptureSessionCapture(
      request: request,
      captureService: captureServiceFactory()
    )
    stateLock.withLock {
      capturesByCameraID[cameraID] = capture
    }
    startCapture(request: request, capture: capture) { [weak self] result in
      if case .failure = result {
        self?.stateLock.withLock {
          if self?.capturesByCameraID[cameraID] === capture {
            self?.capturesByCameraID.removeValue(forKey: cameraID)
            self?.failedStartCameraIDs.insert(cameraID)
          }
        }
      }
      completionHandler(result)
    }
  }

  private func effectiveRequest(for cameraID: String) -> WorkspaceCaptureSessionRequest? {
    let retainedRequests = inputDeviceCaptureRequests.filter { $0.cameraID == cameraID }
    guard !retainedRequests.isEmpty else {
      return nil
    }
    return Self.mergedRequest(
      for: cameraID,
      requests: retainedRequests
    )
  }

  private func affectedCameraIDs(
    previousRequests: Set<WorkspaceCaptureSessionRequest>,
    nextRequests: Set<WorkspaceCaptureSessionRequest>
  ) -> Set<String> {
    Set(previousRequests.symmetricDifference(nextRequests).map(\.cameraID))
  }

  private static func mergedRequest(
    for cameraID: String,
    requests: Set<WorkspaceCaptureSessionRequest>
  ) -> WorkspaceCaptureSessionRequest {
    let baseRequest =
      requests.max { lhs, rhs in
        if lhs.pixelCount == rhs.pixelCount {
          return lhs.frameRate < rhs.frameRate
        }
        return lhs.pixelCount < rhs.pixelCount
      } ?? WorkspaceCaptureSessionRequest(cameraID: cameraID, width: 1, height: 1, frameRate: 1)
    return WorkspaceCaptureSessionRequest(
      cameraID: cameraID,
      width: baseRequest.width,
      height: baseRequest.height,
      frameRate: requests.map(\.frameRate).max() ?? baseRequest.frameRate
    )
  }

  private func startCapture(
    request: WorkspaceCaptureSessionRequest,
    capture: WorkspaceCaptureSessionCapture,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    guard
      let sessionID = stateLock.withLock({ () -> UUID? in
        guard !isStopping, capturesByCameraID[request.cameraID] === capture else { return nil }
        pendingStartCount += 1
        return capture.captureSessionID
      })
    else {
      // No start was submitted. Retirement/close already owns this capture's
      // stop (or restart/reconnect has just stopped it). Queuing another stop
      // here would add work after the close barrier without owning a capture.
      completionHandler(.failure(CancellationError()))
      return
    }
    capture.captureService.startCameraCapture(
      cameraID: request.cameraID,
      targetWidth: request.width,
      targetHeight: request.height,
      frameRate: request.frameRate,
      failureHandler: { [weak self, weak capture] failure in
        guard let self, let capture else { return }
        self.stateLock.withLock {
          guard capture.captureSessionID == sessionID else { return }
          self.handleRuntimeFailure(for: capture, failure: failure)
        }
      },
      configurationHandler: nil,
      handler: { [weak self, weak capture] sampleBuffer, kind in
        guard kind == .video else {
          return
        }
        guard let coordinator = self else {
          return
        }

        coordinator.stateLock.withLock {
          guard let capture, coordinator.capturesByCameraID[request.cameraID] === capture,
            capture.captureSessionID == sessionID
          else { return }
          coordinator.append(sampleBuffer, for: capture.request)
        }
      },
      completionHandler: { [weak self] result in
        guard let self else {
          completionHandler(.failure(CancellationError()))
          return
        }
        let mustStop = self.stateLock.withLock { () -> Bool in
          self.pendingStartCount -= 1
          if self.isStopping || self.capturesByCameraID[request.cameraID] !== capture {
            self.pendingStopCount += 1
            return true
          }
          return false
        }
        guard mustStop else {
          completionHandler(result)
          return
        }
        capture.captureService.stop {
          self.completePendingStop()
          completionHandler(.failure(CancellationError()))
        }
      }
    )
  }

  private func resetState(for capture: WorkspaceCaptureSessionCapture) {
    capture.latestFrame = nil
    capture.latestFrameSequence = 0
    capture.acceptedSampleCount = 0
    capture.firstPresentationTime = nil
    capture.captureSessionID = UUID()
  }

  private func invalidateLatestFrame(
    for capture: WorkspaceCaptureSessionCapture,
    failure: CaptureSessionRuntimeFailure
  ) {
    let didInvalidate = stateLock.withLock { () -> Bool in
      guard capturesByCameraID[capture.request.cameraID] === capture else { return false }
      capture.latestFrame = nil
      return true
    }
    guard didInvalidate else { return }
    let phase: String
    let code: Int
    switch failure {
    case .audioFormatChanged:
      phase = "audio-format-changed"
      code = 0
    case .deviceDisconnected:
      phase = "device-disconnected"
      code = 0
    case .sessionRuntimeError(let value):
      phase = "session-runtime-error"
      code = value
    case .sessionInterrupted(let value):
      phase = "session-interrupted"
      code = value
    case .audioEngineFailed(_, let status):
      phase = "audio-engine-failed"
      code = Int(status)
    }
    Self.logger.error(
      "Invalidated captured video after runtime failure cameraID=\(capture.request.cameraID, privacy: .private(mask: .hash)) phase=\(phase, privacy: .public) code=\(code, privacy: .public)"
    )
  }

  private func handleRuntimeFailure(
    for capture: WorkspaceCaptureSessionCapture,
    failure: CaptureSessionRuntimeFailure
  ) {
    invalidateLatestFrame(for: capture, failure: failure)
    scheduleReconnect(for: capture)
    stateLock.withLock { reconnectingCamerasDidChange }?()
  }

  private func scheduleReconnect(for capture: WorkspaceCaptureSessionCapture) {
    let scheduled = stateLock.withLock { () -> (DispatchWorkItem, DispatchTimeInterval)? in
      guard !isStopping,
        capturesByCameraID[capture.request.cameraID] === capture,
        capture.reconnectWorkItem == nil
      else { return nil }
      let delay = Self.reconnectDelays[
        min(
          capture.reconnectAttempt, Self.reconnectDelays.count - 1)]
      capture.reconnectAttempt += 1
      let workItem = DispatchWorkItem { [weak self, weak capture] in
        guard let self, let capture else { return }
        self.reconnect(capture)
      }
      capture.reconnectWorkItem = workItem
      return (workItem, delay)
    }
    guard let (workItem, delay) = scheduled else { return }
    Self.reconnectQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
  }

  private func reconnect(_ capture: WorkspaceCaptureSessionCapture) {
    let request = stateLock.withLock { () -> WorkspaceCaptureSessionRequest? in
      guard !isStopping, capturesByCameraID[capture.request.cameraID] === capture else {
        return nil
      }
      guard let workItem = capture.reconnectWorkItem, !workItem.isCancelled else {
        capture.reconnectWorkItem = nil
        return nil
      }
      capture.reconnectWorkItem = nil
      // Keep close pending across both the stop submission and restart decision.
      pendingStopCount += 1
      return capture.request
    }
    guard let request else { return }
    capture.captureService.stop { [weak self, capture] in
      guard let self else { return }
      defer { self.completePendingStop() }
      let shouldRestart = self.stateLock.withLock { () -> Bool in
        guard !self.isStopping,
          self.capturesByCameraID[request.cameraID] === capture,
          capture.request == request
        else { return false }
        self.resetState(for: capture)
        return true
      }
      guard shouldRestart else { return }
      self.startCapture(request: request, capture: capture) { [weak self, weak capture] result in
        guard let self, let capture else { return }
        switch result {
        case .success:
          Self.logger.notice(
            "Restarted capture after runtime failure cameraID=\(request.cameraID, privacy: .private(mask: .hash))"
          )
        case .failure(let error):
          Self.logger.error(
            "Capture restart failed cameraID=\(request.cameraID, privacy: .private(mask: .hash)) error=\((error as NSError).domain, privacy: .private) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
          )
          self.scheduleReconnect(for: capture)
        }
      }
    }
  }

  private func append(_ sampleBuffer: CMSampleBuffer, for request: WorkspaceCaptureSessionRequest) {
    guard let capture = capturesByCameraID[request.cameraID], capture.request == request else {
      return
    }
    capture.receivedSampleCount += 1
    guard let frame = makeFrame(sampleBuffer, capture: capture) else {
      capture.rejectedSampleCount += 1
      if capture.rejectedSampleCount == 1 || capture.rejectedSampleCount.isMultiple(of: 120) {
        let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        let width = imageBuffer.map(CVPixelBufferGetWidth) ?? 0
        let height = imageBuffer.map(CVPixelBufferGetHeight) ?? 0
        let pixelFormat = imageBuffer.map(CVPixelBufferGetPixelFormatType) ?? 0
        let hasIOSurface = imageBuffer.flatMap(CVPixelBufferGetIOSurface) != nil
        let presentationTime = sampleBuffer.presentationTimeStamp
        Self.logger.error(
          "Rejected captured video sample cameraID=\(request.cameraID, privacy: .private(mask: .hash)) receivedSampleCount=\(capture.receivedSampleCount, privacy: .public) rejectedSampleCount=\(capture.rejectedSampleCount, privacy: .public) actualWidth=\(width, privacy: .public) actualHeight=\(height, privacy: .public) requestedWidth=\(request.width, privacy: .public) requestedHeight=\(request.height, privacy: .public) pixelFormat=\(pixelFormat, privacy: .public) hasIOSurface=\(hasIOSurface, privacy: .public) ptsValue=\(presentationTime.value, privacy: .public) ptsTimescale=\(presentationTime.timescale, privacy: .public) ptsFlags=\(presentationTime.flags.rawValue, privacy: .public)"
        )
      }
      return
    }
    capture.reconnectWorkItem?.cancel()
    capture.reconnectWorkItem = nil
    if capture.reconnectAttempt > 0, let handler = reconnectingCamerasDidChange {
      // Runs under stateLock; the handler only schedules work elsewhere.
      handler()
    }
    capture.reconnectAttempt = 0
    if capture.acceptedSampleCount == 0 {
      let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
      let width = imageBuffer.map(CVPixelBufferGetWidth) ?? 0
      let height = imageBuffer.map(CVPixelBufferGetHeight) ?? 0
      let pixelFormat = imageBuffer.map(CVPixelBufferGetPixelFormatType) ?? 0
      Self.logger.notice(
        "Accepted first captured video sample cameraID=\(request.cameraID, privacy: .private(mask: .hash)) width=\(width, privacy: .public) height=\(height, privacy: .public) pixelFormat=\(pixelFormat, privacy: .public)"
      )
    }
    if capture.acceptedSampleCount == 1, let previousTime = capture.firstPresentationTime {
      let interval = CMTimeSubtract(frame.sourcePresentationTime, previousTime).seconds
      if interval.isFinite, interval > 0 {
        Self.logger.notice("Initial camera cadence interval=\(interval, privacy: .public)s")
      }
    }
    if capture.acceptedSampleCount == 0 {
      capture.firstPresentationTime = frame.sourcePresentationTime
    }
    capture.acceptedSampleCount += 1
    setLatestFrame(frame, for: capture)
  }

  func reconnectAttemptForTesting(cameraID: String) -> Int? {
    stateLock.withLock { capturesByCameraID[cameraID]?.reconnectAttempt }
  }

  /// Whether a reconnect is scheduled and not yet cancelled for `cameraID`.
  func hasPendingReconnectForTesting(cameraID: String) -> Bool {
    stateLock.withLock {
      capturesByCameraID[cameraID]?.reconnectWorkItem.map { !$0.isCancelled } ?? false
    }
  }

  private func makeFrame(
    _ sampleBuffer: CMSampleBuffer,
    capture: WorkspaceCaptureSessionCapture
  ) -> CapturedVideoFrame? {
    guard let sourcePixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      return nil
    }
    return CapturedVideoFrame(
      pixelBuffer: sourcePixelBuffer,
      sourcePresentationTime: sampleBuffer.presentationTimeStamp,
      captureSessionID: capture.captureSessionID,
      sequenceNumber: capture.latestFrameSequence &+ 1
    )
  }

  private func setLatestFrame(
    _ frame: CapturedVideoFrame,
    for capture: WorkspaceCaptureSessionCapture
  ) {
    capture.latestFrame = frame
    capture.latestFrameSequence = frame.sequenceNumber
  }

}

// @unchecked Sendable: The struct is immutable, and the `CVPixelBuffer` is a captured frame that
// consumers only read (locking it read-only and copying) and never mutate.
public struct WorkspaceVisionFrame: @unchecked Sendable {
  public let pixelBuffer: CVPixelBuffer
  public let presentationTime: CMTime

  public init(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
    self.pixelBuffer = pixelBuffer
    self.presentationTime = presentationTime
  }
}

/// Mutable capture state. Access is serialized by its owning coordinator's
/// `stateLock`; the instance is never exposed outside that owner.
// @unchecked Sendable: Every mutable property is accessed only while holding the owning
// coordinator's `stateLock`; `request` is assigned only in `init`, and `captureService` is an
// immutable `let`.
private final class WorkspaceCaptureSessionCapture: @unchecked Sendable {
  var request: WorkspaceCaptureSessionRequest
  let captureService: any CameraCaptureStreaming
  var latestFrame: CapturedVideoFrame?
  var captureSessionID = UUID()
  var latestFrameSequence: UInt64 = 0
  var receivedSampleCount = 0
  var acceptedSampleCount = 0
  var firstPresentationTime: CMTime?
  var rejectedSampleCount = 0
  var reconnectAttempt = 0
  var reconnectWorkItem: DispatchWorkItem?

  init(
    request: WorkspaceCaptureSessionRequest,
    captureService: any CameraCaptureStreaming
  ) {
    self.request = request
    self.captureService = captureService
  }

}

struct WorkspaceCaptureSessionRequest: Hashable, Sendable {
  var cameraID: String
  var width: Int
  var height: Int
  var frameRate: Int

  init(cameraID: String, width: Int, height: Int, frameRate: Int) {
    self.cameraID = cameraID
    self.width = max(width, 1)
    self.height = max(height, 1)
    self.frameRate = max(frameRate, 1)
  }

  var pixelCount: Int {
    width * height
  }
}

// @unchecked Sendable: The struct is immutable, and the `CVPixelBuffer` is a captured frame that
// consumers only read (locking it read-only and copying) and never mutate.
public struct CapturedVideoFrame: @unchecked Sendable {
  public let pixelBuffer: CVPixelBuffer
  public let sourcePresentationTime: CMTime
  let captureSessionID: UUID
  let sequenceNumber: UInt64
}
