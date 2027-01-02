// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCorelibs
import LDTXInternalProtocols
import LDTXProgramRendering
import LDTXVideoComposition
import LDTXVideoRendering
import OSLog
import Synchronization
import os

#if canImport(Metal)
  import Metal
#endif

// @unchecked Sendable: A frame is a value that is copied between threads and never mutated in
// place, and its `CVPixelBuffer` is not modified after the frame is published; consumers only
// read it.
public struct ProgramFrame: @unchecked Sendable {
  public let frameID: UInt64
  public let pixelBuffer: CVPixelBuffer
  public var presentationTime: CMTime?
  public let isPreparingRenderResources: Bool
  let videoPipelineID: UUID
  /// The Workspace clock tick the frame was rendered for; `nil` for frames rendered outside a
  /// `WorkspaceProgramClock`. Frames of different Canvases with the same tick share their
  /// presentation time.
  public let clockTick: WorkspaceProgramClockTick?

  public init(
    frameID: UInt64,
    pixelBuffer: CVPixelBuffer,
    presentationTime: CMTime?,
    isPreparingRenderResources: Bool = false,
    videoPipelineID: UUID = UUID(),
    clockTick: WorkspaceProgramClockTick? = nil
  ) {
    self.frameID = frameID
    self.pixelBuffer = pixelBuffer
    self.presentationTime = presentationTime
    self.isPreparingRenderResources = isPreparingRenderResources
    self.videoPipelineID = videoPipelineID
    self.clockTick = clockTick
  }
}

public enum ProgramFrameDeliveryPolicy: Sendable {
  /// Delivers the latest frame, replacing one the subscriber has not taken yet. For previews,
  /// which only show the newest frame.
  case latestFrame
  /// Delivers every frame the runtime renders, for outputs. Frames and ticks wait in order while
  /// the subscriber or the renderer is briefly behind. The subscription ends with a
  /// ``ProgramFrameDeliveryFailure``, reported once to the handler, when either falls more than
  /// ``maximumOutputLagSeconds`` behind, or when a render fails.
  case everyFrame(failureHandler: @Sendable (ProgramFrameDeliveryFailure) -> Void)

  /// How far an output may fall behind the Program before it stops: long enough to ride out a
  /// momentary stall, short enough that sustained overload stops the output promptly.
  public static let maximumOutputLagSeconds = 0.5

  /// The frames or ticks that cover ``maximumOutputLagSeconds`` at `frameRate`; at least two.
  static func maximumOutputLagFrames(frameRate: Int) -> Int {
    max(2, Int((Double(frameRate) * maximumOutputLagSeconds).rounded(.up)))
  }
}

/// Why a subscription that must receive every frame ended.
public enum ProgramFrameDeliveryFailure: Error, Equatable, LocalizedError {
  /// The subscriber fell more than the allowed lag behind the frames it was given.
  case subscriberFellBehind
  /// The runtime rendered slower than the frame rate until it fell more than the allowed lag
  /// behind the clock.
  case renderFellBehind
  /// The runtime failed to render a frame.
  case renderFailed(message: String)

  public var errorDescription: String? {
    switch self {
    case .subscriberFellBehind:
      "The output could not keep up with the Program frames, so it was stopped."
    case .renderFellBehind:
      "The Program rendered slower than its frame rate, so the output was stopped."
    case .renderFailed(let message):
      "The Program failed to render a frame, so the output was stopped: \(message)"
    }
  }
}

public final class ProgramFrameSubscription: Sendable {
  private struct WeakRuntime {
    weak var value: ProgramRuntime?
  }

  fileprivate let id: UUID
  fileprivate let mailbox: ProgramFrameMailbox
  private let runtime: Mutex<WeakRuntime>

  init(id: UUID, mailbox: ProgramFrameMailbox, runtime: ProgramRuntime) {
    self.id = id
    self.mailbox = mailbox
    self.runtime = Mutex(WeakRuntime(value: runtime))
  }

  /// Detaches from the runtime at most once; removal runs outside the lock.
  public func cancel() {
    mailbox.close()
    let runtime = self.runtime.withLock { $0.value.take() }
    runtime?.removeFrameSubscription(self)
  }

  /// Cancels, then calls `drained` once a frame already being delivered has finished.
  public func cancel(drained: @escaping @Sendable () -> Void) {
    cancel()
    mailbox.drain(completionHandler: drained)
  }

  deinit {
    cancel()
  }
}

final class ProgramFrameDeliveryExecutor: Sendable {
  let queue: DispatchQueue

  init(label: String = "tokyo.kaito.ldtx.ProgramRuntime.frame-consumer") {
    queue = DispatchQueue(label: label, qos: .userInitiated)
  }
}

// @unchecked Sendable: `state` is read and written only inside `lock`, and the non-Sendable
// `handler` closure is invoked only on the serial `executor.queue`.
final class ProgramFrameMailbox: @unchecked Sendable {
  private struct State {
    var isOpen = true
    var isScheduled = false
    /// Frames not taken yet, oldest first: at most one with the latest-frame policy.
    var pendingFrames: [ProgramFrame] = []
    var hasFailed = false
    var drainWaiters: [@Sendable () -> Void] = []
  }

  private let lock = NSLock()
  private var state = State()
  private let executor: ProgramFrameDeliveryExecutor
  private let policy: ProgramFrameDeliveryPolicy
  private let startsAfter: WorkspaceProgramClockTick?
  private let handler: (ProgramFrame) -> Void

  init(
    executor: ProgramFrameDeliveryExecutor,
    policy: ProgramFrameDeliveryPolicy = .latestFrame,
    startsAfter: WorkspaceProgramClockTick? = nil,
    handler: @escaping (ProgramFrame) -> Void
  ) {
    self.executor = executor
    self.policy = policy
    self.startsAfter = startsAfter
    self.handler = handler
  }

  func accepts(_ tick: WorkspaceProgramClockTick) -> Bool {
    guard let startsAfter else { return true }
    return (tick.timelineID, tick.index) > (startsAfter.timelineID, startsAfter.index)
  }

  /// Whether a missed frame ends this subscription instead of being skipped.
  var requiresEveryFrame: Bool {
    if case .everyFrame = policy { true } else { false }
  }

  func submit(_ frame: ProgramFrame) {
    enum Outcome { case none, schedule, fellBehind }
    let requiresEveryFrame = requiresEveryFrame
    let outcome = lock.withLock { () -> Outcome in
      guard state.isOpen else { return .none }
      if requiresEveryFrame {
        let limit = ProgramFrameDeliveryPolicy.maximumOutputLagFrames(
          frameRate: frame.clockTick?.frameRate ?? 60)
        if state.pendingFrames.count >= limit { return .fellBehind }
        state.pendingFrames.append(frame)
      } else {
        state.pendingFrames = [frame]
      }
      guard !state.isScheduled else { return .none }
      state.isScheduled = true
      return .schedule
    }
    switch outcome {
    case .none: return
    case .schedule: executor.queue.async { [self] in deliverOneFrame() }
    case .fellBehind: fail(.subscriberFellBehind)
    }
  }

  /// Ends a subscription that requires every frame, reporting `failure` once. A subscription
  /// that delivers only the latest frame ignores failures.
  func fail(_ failure: ProgramFrameDeliveryFailure) {
    guard case .everyFrame(let failureHandler) = policy else { return }
    let shouldReport = lock.withLock { () -> Bool in
      guard state.isOpen, !state.hasFailed else { return false }
      state.hasFailed = true
      return true
    }
    guard shouldReport else { return }
    close()
    failureHandler(failure)
  }

  func close() {
    let waiters = lock.withLock { () -> [@Sendable () -> Void] in
      state.isOpen = false
      state.pendingFrames.removeAll()
      guard !state.isScheduled else { return [] }
      let waiters = state.drainWaiters
      state.drainWaiters.removeAll()
      return waiters
    }
    for waiter in waiters { waiter() }
  }

  /// Calls `completionHandler` once no frame delivery is scheduled.
  func drain(completionHandler: @escaping @Sendable () -> Void) {
    let isIdle = lock.withLock { () -> Bool in
      guard state.isScheduled else { return true }
      state.drainWaiters.append(completionHandler)
      return false
    }
    if isIdle { completionHandler() }
  }

  private func deliverOneFrame() {
    let frame = lock.withLock { () -> ProgramFrame? in
      guard state.isOpen, !state.pendingFrames.isEmpty else { return nil }
      return state.pendingFrames.removeFirst()
    }
    if let frame { handler(frame) }

    let completion = lock.withLock {
      () -> (reschedule: Bool, waiters: [@Sendable () -> Void]) in
      if state.isOpen, !state.pendingFrames.isEmpty {
        return (true, [])
      }
      state.isScheduled = false
      let waiters = state.drainWaiters
      state.drainWaiters.removeAll()
      return (false, waiters)
    }
    if completion.reschedule {
      executor.queue.async { [self] in deliverOneFrame() }
    }
    for waiter in completion.waiters { waiter() }
  }
}

/// One Canvas projection and the pictures selected for it. Only pending work
/// owns these references. Screen samples still expire on blank or retirement.
struct ProgramTickInputs: Sendable {
  let configuration: ProgramRuntimeConfiguration
  let preferences: ProgramPreferences
  let destinations: ProgramDestinationState.Snapshot
  let overlays: ProgramOverlayTextureStore.Snapshot?
  let images: ProgramImageStore.Snapshot?
  let screens: ScreenVideoFrameStore.Snapshot

  init(
    configuration: ProgramRuntimeConfiguration, preferences: ProgramPreferences,
    destinations: ProgramDestinationState.Snapshot, tick: WorkspaceProgramClockTick
  ) {
    self.configuration = configuration
    self.preferences = preferences
    self.destinations = destinations
    overlays = configuration.overlayTextures?.retainedSnapshot()
    images = configuration.images?.snapshot()
    if let store = configuration.screenFrames, !configuration.screenCaptureIDsByInputKey.isEmpty {
      let visible = configuration.screenCaptureIDsByInputKey.lazy.compactMap { name, id in
        preferences.isVideoLayerHidden(
          componentName: name, programName: configuration.videoLayerProgramName) ? nil : id
      }
      screens = store.snapshot(for: visible, at: tick)
    } else {
      screens = .init()
    }
  }
}

// @unchecked Sendable: `lock` guards all mutable state, and `renderer` is used only on
// `renderQueue`; the other members are immutable `let`s.
public final class ProgramRuntime: WorkspaceProgramClockReceiver, @unchecked Sendable {
  public typealias FrameHandler = (ProgramFrame) -> Void
  private let lock = NSLock()
  public let programState: ProgramRuntimeState
  public let programDestinationState: ProgramDestinationState
  public let programPreferencesState: ProgramPreferencesState
  /// The frame clock this runtime renders on. Runtimes that share a clock render the same ticks.
  public let clock: WorkspaceProgramClock
  /// Whether this runtime created its clock and therefore configures it from its Program.
  private let ownsClock: Bool
  private let renderer: ActiveProgramRenderer
  private let renderQueue = DispatchQueue(
    label: "tokyo.kaito.ldtx.ProgramRuntime.render", qos: .userInitiated)
  private var isAttachedToClock = false
  private var isRenderScheduled = false
  private var tickBacklog = WorkspaceProgramClockTickBacklog()
  private var lastAdmittedTick: WorkspaceProgramClockTick?
  private var latestPublishedFrame: ProgramFrame?
  private var frameMailboxesByID: [UUID: ProgramFrameMailbox] = [:]
  private var previewConsumerCount = 0
  private var outputConsumerCount = 0
  private var sessionID = 0
  private var nextProducedFrameID: UInt64 = 0

  public init(
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil,
    programPreferencesState: ProgramPreferencesState = ProgramPreferencesState(),
    clock: WorkspaceProgramClock? = nil,
    scheduler: any ProgramRuntimeScheduling = SystemProgramRuntimeScheduler()
  ) {
    programState = ProgramRuntimeState()
    programDestinationState = ProgramDestinationState()
    self.programPreferencesState = programPreferencesState
    renderer = ActiveProgramRenderer(
      captureSessionCoordinator: captureSessionCoordinator,
      backgroundRemovalPreprocessorFactory: backgroundRemovalPreprocessorFactory,
      programPreferencesState: programPreferencesState
    )
    ownsClock = clock == nil
    self.clock =
      clock
      ?? WorkspaceProgramClock(
        captureSessionCoordinator: captureSessionCoordinator, scheduler: scheduler)
  }

  #if canImport(Metal)
    /// Shares `cameraInputStage` with every other renderer built on it, so each camera frame is
    /// validated and segmented once for all of them.
    public init(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
      cameraInputStage: CameraInputStage,
      programPreferencesState: ProgramPreferencesState = ProgramPreferencesState(),
      clock: WorkspaceProgramClock? = nil,
      scheduler: any ProgramRuntimeScheduling = SystemProgramRuntimeScheduler()
    ) {
      programState = ProgramRuntimeState()
      programDestinationState = ProgramDestinationState()
      self.programPreferencesState = programPreferencesState
      renderer = ActiveProgramRenderer(
        captureSessionCoordinator: captureSessionCoordinator,
        cameraInputStage: cameraInputStage,
        programPreferencesState: programPreferencesState
      )
      ownsClock = clock == nil
      self.clock =
        clock
        ?? WorkspaceProgramClock(
          captureSessionCoordinator: captureSessionCoordinator, scheduler: scheduler)
    }

    /// The per-camera input stage this runtime renders from.
    public var cameraInputStage: CameraInputStage? {
      renderer.cameraInputStage
    }
  #endif

  public func updateProgram(
    _ configuration: ProgramRuntimeConfiguration, preferences: ProgramPreferences? = nil
  ) {
    if ownsClock {
      clock.update(
        WorkspaceProgramClockConfiguration(
          frameRate: configuration.frameRate,
          videoPTSMasterCameraID: configuration.videoPTSMasterCameraID))
    }
    // Publish a Workspace projection as a unit. A tick must not see the new
    // Program with the old Program's destinations or visibility.
    lock.withLock {
      let previous = programState.read { $0 }
      programState.replace(with: configuration)
      programDestinationState.replace(with: configuration.composite)
      if let preferences { programPreferencesState.replace(with: preferences) }
      if previous?.outputWidth != configuration.outputWidth
        || previous?.outputHeight != configuration.outputHeight
      {
        if mailboxesRequiringEveryFrameLocked().isEmpty { tickBacklog.removeAll() }
        latestPublishedFrame = nil
      }
      ensureRenderLoopLocked()
    }
  }

  public func clearProgram() {
    lock.withLock {
      programState.clear()
      tickBacklog.removeAll()
      latestPublishedFrame = nil
    }
  }

  public func updateProgramPreferences(_ preferences: ProgramPreferences) {
    programPreferencesState.replace(with: preferences)
  }

  /// Updates only the canvas placement values used by the compositor.
  ///
  /// This intentionally leaves `programState` unchanged, so a live
  /// Destination adjustment never causes the Metal input pipeline to be
  /// rebuilt or resynchronized.
  public func updateDestinations(from composite: CompositeProgramDefinition) {
    programDestinationState.replace(with: composite)
  }

  public func startPreview() {
    lock.withLock {
      previewConsumerCount += 1
      ensureRenderLoopLocked()
    }
  }

  public func stopPreview() {
    let sessionToEnd = lock.withLock { () -> Int? in
      previewConsumerCount = max(previewConsumerCount - 1, 0)
      return stopRenderLoopIfIdleLocked()
    }
    if let sessionToEnd {
      renderQueue.async { [renderer] in
        renderer.endSession(sessionToEnd)
      }
    }
  }

  /// Call after all preview/output consumers have stopped admitting frames.
  public func drainRendering(completionHandler: @escaping @Sendable () -> Void) {
    renderQueue.async(execute: completionHandler)
  }

  public func beginOutput() {
    lock.withLock {
      outputConsumerCount += 1
      ensureRenderLoopLocked()
    }
  }

  public func endOutput() {
    let sessionToEnd = lock.withLock { () -> Int? in
      outputConsumerCount = max(outputConsumerCount - 1, 0)
      return stopRenderLoopIfIdleLocked()
    }
    if let sessionToEnd {
      renderQueue.async { [renderer] in
        renderer.endSession(sessionToEnd)
      }
    }
  }

  public func latestFrame() -> ProgramFrame? {
    lock.withLock {
      latestPublishedFrame
    }
  }

  /// Only ticks admitted after subscription can deliver a new frame or error.
  /// Replay also supplies the last frame already published at subscription.
  @discardableResult
  public func subscribeFrames(
    replayLatestFrame: Bool = true,
    policy: ProgramFrameDeliveryPolicy = .latestFrame,
    _ handler: @escaping FrameHandler
  ) -> ProgramFrameSubscription {
    subscribeFrames(
      replayLatestFrame: replayLatestFrame,
      policy: policy,
      executor: ProgramFrameDeliveryExecutor(),
      handler
    )
  }

  func subscribeFrames(
    replayLatestFrame: Bool,
    policy: ProgramFrameDeliveryPolicy,
    executor: ProgramFrameDeliveryExecutor,
    _ handler: @escaping FrameHandler
  ) -> ProgramFrameSubscription {
    let subscriptionID = UUID()
    let (mailbox, latestFrame) = lock.withLock {
      let mailbox = ProgramFrameMailbox(
        executor: executor, policy: policy, startsAfter: lastAdmittedTick, handler: handler)
      if mailbox.requiresEveryFrame,
        !frameMailboxesByID.values.contains(where: \.requiresEveryFrame)
      {
        tickBacklog.beginOutput()
      }
      frameMailboxesByID[subscriptionID] = mailbox
      ensureRenderLoopLocked()
      return (mailbox, latestPublishedFrame)
    }
    if replayLatestFrame, let latestFrame { mailbox.submit(latestFrame) }
    return ProgramFrameSubscription(id: subscriptionID, mailbox: mailbox, runtime: self)
  }

  fileprivate func removeFrameSubscription(_ subscription: ProgramFrameSubscription) {
    let sessionToEnd = lock.withLock { () -> Int? in
      frameMailboxesByID.removeValue(forKey: subscription.id)?.close()
      return stopRenderLoopIfIdleLocked()
    }
    if let sessionToEnd {
      renderQueue.async { [renderer] in
        renderer.endSession(sessionToEnd)
      }
    }
  }

  private func shouldRenderLocked() -> Bool {
    previewConsumerCount > 0 || outputConsumerCount > 0 || !frameMailboxesByID.isEmpty
  }

  private func ensureRenderLoopLocked() {
    guard !isAttachedToClock, shouldRenderLocked() else {
      return
    }
    sessionID += 1
    isAttachedToClock = true
    let currentSessionID = sessionID
    renderQueue.async { [renderer] in
      renderer.beginSession(currentSessionID)
    }
    clock.attach(self)
  }

  private func stopRenderLoopIfIdleLocked() -> Int? {
    guard !shouldRenderLocked(), isAttachedToClock else {
      return nil
    }
    isAttachedToClock = false
    tickBacklog.removeAll()
    clock.detach(self)
    return sessionID == 0 ? nil : sessionID
  }

  private func nextFrameIDValue() -> UInt64 {
    lock.withLock {
      nextProducedFrameID &+= 1
      return nextProducedFrameID
    }
  }

  func programClockDidTick(_ tick: WorkspaceProgramClockTick) {
    let (sessionToRender, fellBehind) = lock.withLock {
      () -> (Int?, [ProgramFrameMailbox]) in
      guard isAttachedToClock, let configuration = programState.read({ $0 }) else {
        return (nil, [])
      }
      // Both receivers run serially on the Workspace clock. Pin the inputs
      // here without waiting for the render queue or copying any pixels.
      let inputs = ProgramTickInputs(
        configuration: configuration, preferences: programPreferencesState.read { $0 },
        destinations: programDestinationState.snapshot(), tick: tick)
      let outputs = mailboxesRequiringEveryFrameLocked()
      let limit =
        outputs.isEmpty
        ? nil : ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: tick.frameRate)
      let missedTick = tickBacklog.append(tick, inputs: inputs, keepingEveryTickUpTo: limit)
      // Coalescing replaces the previous latest tick. A subscriber that
      // joined since then never needed it.
      let fellBehind: [ProgramFrameMailbox]
      if missedTick, let lastAdmittedTick {
        fellBehind = outputs.filter { $0.accepts(lastAdmittedTick) }
      } else {
        fellBehind = []
      }
      lastAdmittedTick = tick
      guard !isRenderScheduled else { return (nil, fellBehind) }
      isRenderScheduled = true
      return (sessionID, fellBehind)
    }
    for mailbox in fellBehind { mailbox.fail(.renderFellBehind) }
    guard let sessionToRender else { return }
    renderQueue.async { [weak self] in
      self?.renderBacklog(sessionID: sessionToRender)
    }
  }

  /// Renders the backlog until it is empty. While an output subscribes, ticks are rendered in
  /// order up to the allowed lag; otherwise, and beyond it, a render slower than the frame
  /// interval coalesces the ticks it missed, except a key frame tick, which is rendered before
  /// the latest tick.
  private func renderBacklog(sessionID: Int) {
    dispatchPrecondition(condition: .onQueue(renderQueue))
    while true {
      let next = lock.withLock { () -> WorkspaceProgramClockTickBacklog.Entry?? in
        guard self.sessionID == sessionID, isAttachedToClock else {
          tickBacklog.removeAll()
          isRenderScheduled = false
          return .none
        }
        guard let tick = tickBacklog.next() else {
          isRenderScheduled = false
          return .some(nil)
        }
        return .some(tick)
      }
      switch next {
      case .none:
        renderer.endSession(sessionID)
        return
      case .some(nil):
        return
      case .some(.some(let entry)):
        render(entry, sessionID: sessionID)
      }
    }
  }

  private func render(_ entry: WorkspaceProgramClockTickBacklog.Entry, sessionID: Int) {
    let tick = entry.tick
    guard let inputs = entry.inputs else { return }
    var configuration = inputs.configuration
    configuration.timeSeconds = Float(tick.uptimeSeconds)
    configuration.composite = inputs.destinations.applying(to: configuration.composite)
    do {
      let frame = try renderer.render(
        configuration: configuration, sessionID: sessionID, frameID: nextFrameIDValue(),
        clockTick: tick, inputs: inputs
      )
      publish(frame, for: tick)
      configuration.screenFrames?.didRender(tick, snapshot: inputs.screens)
    } catch {
      if error is CancellationError {
        return
      }
      logProgramRuntimeRenderFailed(error, configuration: configuration)
      let mailboxes = lock.withLock { mailboxesRequiringEveryFrameLocked() }
      for mailbox in mailboxes where mailbox.accepts(tick) {
        mailbox.fail(.renderFailed(message: error.localizedDescription))
      }
    }
  }

  private func mailboxesRequiringEveryFrameLocked() -> [ProgramFrameMailbox] {
    frameMailboxesByID.values.filter(\.requiresEveryFrame)
  }

  private func publish(_ frame: ProgramFrame, for tick: WorkspaceProgramClockTick) {
    let mailboxes = lock.withLock { () -> [ProgramFrameMailbox] in
      latestPublishedFrame = frame
      return frameMailboxesByID.values.filter { $0.accepts(tick) }
    }
    if frame.frameID == 1 || frame.frameID.isMultiple(of: 120) {
      programRuntimeLogger.notice(
        "Published program frame frameID=\(frame.frameID, privacy: .public) hasPTS=\(frame.presentationTime != nil, privacy: .public) handlerCount=\(mailboxes.count, privacy: .public)"
      )
    }
    for mailbox in mailboxes { mailbox.submit(frame) }
  }
}

func compositeApplyingVideoLayerVisibility(
  _ composite: CompositeProgramDefinition,
  preferences: ProgramPreferences,
  programName: String
) -> CompositeProgramDefinition {
  var result = composite
  result.steps.removeAll { step in
    guard
      preferences.isVideoLayerHidden(
        componentName: step.name,
        programName: programName
      )
    else { return false }
    return true
  }
  return result
}

/// Mutable rendering state confined to the owning runtime's render queue.
// @unchecked Sendable: All mutable state is confined to one serial render queue: the owner
// (`ProgramRuntime` or `VideoComponentFrameRenderer`) calls
// `beginSession`, `render` and `endSession` only on its own queue; `programPreferencesState` is a
// synchronized state object.
final class ActiveProgramRenderer: @unchecked Sendable {
  private let programPreferencesState: ProgramPreferencesState
  private var activeSessionID: Int?
  private var compositor: CanvasVideoCompositor?
  private var emptyCanvas: CVPixelBuffer?
  private let captureSessionCoordinator: WorkspaceCaptureSessionCoordinator
  #if canImport(Metal)
    private let metalDevice: MTLDevice?
    private let inputPreprocessingPipeline: VideoInputPreprocessingPipeline?
  #endif
  private var activeWidth: Int?
  private var activeHeight: Int?
  private var reusableCameraIDsByInputKey: [String: String] = [:]
  private var reusableSourcesByInputKey: [String: MetalVideoSource] = [:]
  private var reusableComponentCommands: [MetalVideoComponentCommand] = []
  private var videoPTSSelector = ProgramVideoPTSSelector()
  private var activeVideoPTSMasterCameraID: String?
  private var missingMasterPTSFrameCount: UInt64 = 0

  #if canImport(Metal)
    /// Renders with `cameraInputStage` when given; otherwise with a stage of its own built from
    /// `backgroundRemovalPreprocessorFactory`.
    init(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
      cameraInputStage: CameraInputStage? = nil,
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil,
      programPreferencesState: ProgramPreferencesState = ProgramPreferencesState()
    ) {
      self.captureSessionCoordinator = captureSessionCoordinator
      self.programPreferencesState = programPreferencesState
      let stage =
        cameraInputStage
        ?? CameraInputStage(
          backgroundRemovalPreprocessorFactory: backgroundRemovalPreprocessorFactory)
      metalDevice = stage?.device
      inputPreprocessingPipeline = stage.map { VideoInputPreprocessingPipeline(stage: $0) }
    }
  #else
    init(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil,
      programPreferencesState: ProgramPreferencesState = ProgramPreferencesState()
    ) {
      self.captureSessionCoordinator = captureSessionCoordinator
      self.programPreferencesState = programPreferencesState
    }
  #endif

  #if canImport(Metal)
    var cameraInputStage: CameraInputStage? {
      inputPreprocessingPipeline?.stage
    }
  #endif

  func updateProgramPreferences(_ preferences: ProgramPreferences) {
    programPreferencesState.replace(with: preferences)
  }

  var videoPipelineIDForTesting: UUID? {
    #if canImport(Metal)
      inputPreprocessingPipeline?.id
    #else
      nil
    #endif
  }

  func beginSession(_ sessionID: Int) {
    activeSessionID = sessionID
    emptyCanvas = nil
    videoPTSSelector.reset()
    activeVideoPTSMasterCameraID = nil
    missingMasterPTSFrameCount = 0
    #if canImport(Metal)
      inputPreprocessingPipeline?.reset()
    #endif
  }

  func endSession(_ sessionID: Int) {
    if activeSessionID == sessionID {
      activeSessionID = nil
      emptyCanvas = nil
    }
  }

  func render(
    configuration: ProgramRuntimeConfiguration,
    sessionID: Int,
    frameID: UInt64,
    clockTick: WorkspaceProgramClockTick? = nil,
    inputs: ProgramTickInputs? = nil
  ) throws -> ProgramFrame {
    guard activeSessionID == sessionID else {
      throw CancellationError()
    }

    let outputWidth = max(configuration.outputWidth, 1)
    let outputHeight = max(configuration.outputHeight, 1)
    let canvasWidth = max(configuration.canvasWidth, 1)
    let canvasHeight = max(configuration.canvasHeight, 1)
    let preferences = inputs?.preferences ?? programPreferencesState.read { $0 }
    let renderComposite = compositeApplyingVideoLayerVisibility(
      configuration.composite,
      preferences: preferences,
      programName: configuration.videoLayerProgramName
    )
    let overlayTextures = inputs?.overlays ?? configuration.overlayTextures?.retainedSnapshot()
    let images = inputs?.images ?? configuration.images?.snapshot()
    do {
      try prepareSize(width: outputWidth, height: outputHeight)
      let (selectedPresentationTime, isPreparingRenderResources, videoPipelineID) =
        refreshSources(configuration: configuration, selectsPresentationTime: clockTick == nil)
      let presentationTime = clockTick.map(\.presentationTime) ?? selectedPresentationTime
      #if canImport(Metal)
        // A queued render must use its original selection, including a missing frame.
        if let store = configuration.screenFrames, let metalDevice {
          for step in renderComposite.steps {
            let key = step.name
            guard let id = configuration.screenCaptureIDsByInputKey[key],
              reusableSourcesByInputKey[key] == nil,
              let frame = store.frame(for: id, tick: clockTick, snapshot: inputs?.screens),
              let textures = try? VideoInputMetalTextures(
                pixelBuffer: frame.pixelBuffer, device: metalDevice)
            else { continue }
            reusableSourcesByInputKey[key] = textures.makeSource(
              from: PreparedVideoInput(frame: frame),
              contentKind: .screenCapture)
          }
        }
      #endif
      reusableComponentCommands.removeAll(keepingCapacity: true)
      renderComposite.appendComponentCommands(
        to: &reusableComponentCommands,
        worldWidth: canvasWidth,
        worldHeight: canvasHeight,
        outputWidth: outputWidth,
        outputHeight: outputHeight,
        sourceForInputKey: { key in
          self.reusableSourcesByInputKey[key]
        },
        colorRangeForInputKey: { key in
          configuration.cameraInputColorOverrides[key] ?? .unspecified
        },
        destinationForStep: { inputs?.destinations.destination(forStepNamed: $0.name) },
        retainedTextureForStep: { step in
          overlayTextures?.component(
            for: step, outputWidth: outputWidth, outputHeight: outputHeight)
        },
        sourceForImage: { url in images?.source(for: url) },
        timeSeconds: configuration.timeSeconds
      )
      let outputPixelBuffer = try renderOutput(width: outputWidth, height: outputHeight)
      return ProgramFrame(
        frameID: frameID,
        pixelBuffer: outputPixelBuffer,
        presentationTime: presentationTime,
        isPreparingRenderResources: isPreparingRenderResources
          || renderComposite.steps.contains {
            guard case .textOverlay = $0.component else { return false }
            return overlayTextures?[$0.name] == nil
          },
        videoPipelineID: videoPipelineID,
        clockTick: clockTick
      )
    } catch {
      if !(error is CancellationError) {
        logProgramRuntimeRendererFailed(error, configuration: configuration)
      }
      throw error
    }
  }

  private func renderOutput(width: Int, height: Int) throws -> CVPixelBuffer {
    // Both previews advance even when one Canvas has no visible layers.
    // Share only the immutable black pixels. Each tick still gets a new
    // ProgramFrame with its own time, ID and resource preparation state.
    if reusableComponentCommands.isEmpty {
      if let emptyCanvas { return emptyCanvas }
      let blank = try makeCompositor(width: width, height: height).renderCommands([])
      emptyCanvas = blank
      return blank
    }
    emptyCanvas = nil
    #if canImport(Metal)
      // The screen store owns a completed, immutable BT.709 420v copy. Only an
      // exact match can share it with Program output. A larger input can cover
      // the entire Canvas after clipping and still require composition.
      if reusableComponentCommands.count == 1,
        case .directScreen(let screen) = reusableComponentCommands[0],
        screen.sourceOrigin == .zero,
        case .nv12Textures(let buffer, _, _, _, _, _) = screen.source,
        CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
        screen.destinationRect == SIMD4(0, 0, UInt32(width), UInt32(height))
      {
        return buffer
      }
    #endif
    return try makeCompositor(width: width, height: height).renderCommands(
      reusableComponentCommands)
  }

  private func prepareSize(width: Int, height: Int) throws {
    if activeWidth == width && activeHeight == height {
      return
    }

    compositor = nil
    emptyCanvas = nil
    activeWidth = width
    activeHeight = height
  }

  private func makeCompositor(width: Int, height: Int) throws -> CanvasVideoCompositor {
    if let compositor {
      return compositor
    }
    // Program frames are video range so the encoder can take them unchanged.
    let compositor = try CanvasVideoCompositor(
      configuration: VideoCompositorConfiguration(
        width: width,
        height: height
      ),
      outputPixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      device: metalDevice)
    self.compositor = compositor
    return compositor
  }

  /// Refreshes the input sources. When `selectsPresentationTime` is `false`, the caller's clock
  /// supplies the frame's presentation time, and this renderer neither reads the PTS master nor
  /// returns a presentation time.
  private func refreshSources(
    configuration: ProgramRuntimeConfiguration,
    selectsPresentationTime: Bool = true
  ) -> (
    presentationTime: CMTime?,
    isPreparingRenderResources: Bool,
    videoPipelineID: UUID
  ) {
    if activeVideoPTSMasterCameraID != configuration.videoPTSMasterCameraID {
      // The Workspace PTS master is a pipeline-level setting. A new
      // master starts a new timing epoch rather than carrying a PTS
      // from the previous source into the next rendered frame.
      activeVideoPTSMasterCameraID = configuration.videoPTSMasterCameraID
      videoPTSSelector.reset()
      missingMasterPTSFrameCount = 0
    }
    reusableCameraIDsByInputKey.removeAll(keepingCapacity: true)
    reusableCameraIDsByInputKey.reserveCapacity(configuration.cameraIDsByInputKey.count)
    for (key, cameraID) in configuration.cameraIDsByInputKey {
      reusableCameraIDsByInputKey[key] = cameraID
    }

    reusableSourcesByInputKey.removeAll(keepingCapacity: true)
    reusableSourcesByInputKey.reserveCapacity(reusableCameraIDsByInputKey.count)
    var framesByInputKey: [String: CapturedVideoFrame] = [:]
    var isPreparingRenderResources = false
    for (key, cameraID) in reusableCameraIDsByInputKey {
      switch captureSessionCoordinator.frameAvailability(forCameraID: cameraID) {
      case .frame(let frame):
        framesByInputKey[key] = frame
      case .preparing:
        isPreparingRenderResources = true
      case .unavailable:
        // An unavailable or failed camera is omitted; waiting for it would
        // hide every other layer of the Program until it is reassigned.
        break
      }
    }
    #if canImport(Metal)
      var specifications: [String: VideoInputPipelineSpecification] = [:]
      specifications.reserveCapacity(reusableCameraIDsByInputKey.count)
      for (inputKey, cameraID) in reusableCameraIDsByInputKey {
        specifications[inputKey] = VideoInputPipelineSpecification(
          cameraID: cameraID,
          captureSessionID: framesByInputKey[inputKey]?.captureSessionID,
          mode: configuration.backgroundRemovalInputKeys.contains(inputKey)
            ? .backgroundRemoval : .passthrough,
          colorRangeOverride: configuration.cameraInputColorOverrides[inputKey] ?? .unspecified
        )
      }
      if inputPreprocessingPipeline?.synchronize(specifications: specifications) == true {
        videoPTSSelector.reset()
      }
      if let inputPreprocessingPipeline, let metalDevice {
        for (key, frame) in framesByInputKey {
          switch inputPreprocessingPipeline.process(frame, forInputKey: key) {
          case .ready(let input):
            if let textures = try? VideoInputMetalTextures(
              pixelBuffer: input.frame.pixelBuffer,
              device: metalDevice
            ) {
              reusableSourcesByInputKey[key] = textures.makeSource(
                from: input,
                contentKind: .captured
              )
            } else {
              isPreparingRenderResources = true
            }
          case .preparing:
            isPreparingRenderResources = true
          case .unavailable:
            // A failed input is omitted; it must not hide the other layers.
            // Only transient preparation keeps the existing preparing display.
            break
          }
        }
      }
    #endif
    #if canImport(Metal)
      let videoPipelineID = inputPreprocessingPipeline?.id ?? UUID()
    #else
      let videoPipelineID = UUID()
    #endif
    guard selectsPresentationTime else {
      return (nil, isPreparingRenderResources, videoPipelineID)
    }
    let masterFrame = configuration.videoPTSMasterCameraID.flatMap {
      captureSessionCoordinator.latestFrame(forCameraID: $0)
    }
    let ptsDecision = videoPTSSelector.select(
      masterCameraID: configuration.videoPTSMasterCameraID,
      masterCaptureSessionID: masterFrame?.captureSessionID,
      masterPresentationTime: masterFrame?.sourcePresentationTime,
      frameDuration: configuration.frameRate > 0
        ? CMTime(value: 1, timescale: CMTimeScale(clamping: configuration.frameRate))
        : nil
    )
    let presentationTime: CMTime? =
      switch ptsDecision {
      case .advanced(let value):
        value
      case .waitingForMasterPTS, .stalled, .rejectedNonMonotonic, .rejectedMasterSourceChange:
        nil
      }
    switch ptsDecision {
    case .waitingForMasterPTS, .rejectedNonMonotonic, .rejectedMasterSourceChange:
      missingMasterPTSFrameCount &+= 1
      if missingMasterPTSFrameCount == 1 || missingMasterPTSFrameCount.isMultiple(of: 120) {
        let masterKey = configuration.videoPTSMasterCameraID ?? "hostClock"
        let mappedKeys = configuration.cameraIDsByInputKey.keys.sorted().joined(separator: ",")
        let cameraIDs = configuration.cameraIDsByInputKey.values.sorted().joined(separator: ",")
        programRuntimeLogger.notice(
          "Program frame has no master PTS masterCameraID=\(masterKey, privacy: .private(mask: .hash)) masterFrameAvailable=\(masterFrame != nil, privacy: .public) mappedKeys=\(mappedKeys, privacy: .private(mask: .hash)) cameraIDs=\(cameraIDs, privacy: .private(mask: .hash))"
        )
      }
    case .advanced, .stalled:
      break
    }
    return (presentationTime, isPreparingRenderResources, videoPipelineID)
  }

}

private func logProgramRuntimeRenderFailed(
  _ error: Error, configuration: ProgramRuntimeConfiguration
) {
  let nsError = error as NSError
  programRuntimeLogger.error(
    "Active program render failed errorDomain=\(nsError.domain, privacy: .private) errorCode=\(nsError.code, privacy: .public) canvasWidth=\(configuration.canvasWidth, privacy: .public) canvasHeight=\(configuration.canvasHeight, privacy: .public) outputWidth=\(configuration.outputWidth, privacy: .public) outputHeight=\(configuration.outputHeight, privacy: .public) frameRate=\(configuration.frameRate, privacy: .public) timeSeconds=\(configuration.timeSeconds, privacy: .public) cameraInputCount=\(configuration.cameraIDsByInputKey.count, privacy: .public) backgroundRemovalInputCount=\(configuration.backgroundRemovalInputKeys.count, privacy: .public) stepCount=\(configuration.composite.steps.count, privacy: .public)"
  )
}

private func logProgramRuntimeRendererFailed(
  _ error: Error, configuration: ProgramRuntimeConfiguration
) {
  let nsError = error as NSError
  programRuntimeLogger.error(
    "Active program renderer failed errorDomain=\(nsError.domain, privacy: .private) errorCode=\(nsError.code, privacy: .public) canvasWidth=\(configuration.canvasWidth, privacy: .public) canvasHeight=\(configuration.canvasHeight, privacy: .public) outputWidth=\(configuration.outputWidth, privacy: .public) outputHeight=\(configuration.outputHeight, privacy: .public) frameRate=\(configuration.frameRate, privacy: .public) timeSeconds=\(configuration.timeSeconds, privacy: .public) cameraInputCount=\(configuration.cameraIDsByInputKey.count, privacy: .public) backgroundRemovalInputCount=\(configuration.backgroundRemovalInputKeys.count, privacy: .public) stepCount=\(configuration.composite.steps.count, privacy: .public)"
  )
}

private let programRuntimeLogger = Logger(
  subsystem: "tokyo.kaito.ldtx",
  category: "ProgramRuntime"
)
