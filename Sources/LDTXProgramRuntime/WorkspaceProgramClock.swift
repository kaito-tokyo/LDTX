// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import OSLog

private let programClockLogger = Logger(
  subsystem: "tokyo.kaito.ldtx", category: "ProgramClock")

/// The Workspace-level timing a `WorkspaceProgramClock` runs on.
public struct WorkspaceProgramClockConfiguration: Sendable, Equatable {
  /// The Workspace frame rate every Canvas renders at.
  public var frameRate: Int
  /// Physical camera ID of the Workspace PTS master; `nil` uses the host clock.
  public var videoPTSMasterCameraID: String?
  /// The interval of key frame ticks, in seconds.
  public var keyFrameIntervalSeconds: Int

  public init(
    frameRate: Int,
    videoPTSMasterCameraID: String?,
    keyFrameIntervalSeconds: Int = 2
  ) {
    self.frameRate = frameRate
    self.videoPTSMasterCameraID = videoPTSMasterCameraID
    self.keyFrameIntervalSeconds = keyFrameIntervalSeconds
  }
}

/// One frame time of a Workspace. Every Canvas that renders a tick renders it with the same
/// presentation time, so frames of different Canvases are identified by their tick.
public struct WorkspaceProgramClockTick: Sendable, Equatable {
  /// The timeline the tick belongs to. A new timeline starts when the frame rate, the PTS
  /// master or the clock's epoch changes, and its ticks are counted from zero.
  public let timelineID: UInt64
  /// The tick's position on its timeline, counted in frame durations from zero.
  public let index: Int64
  /// The tick's presentation time on the PTS master's (or the host's) clock. `nil` while the
  /// PTS master has not delivered a usable frame time for this tick.
  public let presentationTime: CMTime?
  /// System uptime when the tick was produced; Canvases animate with this value.
  public let uptimeSeconds: TimeInterval
  public let frameRate: Int
  /// Whether the tick starts a key frame interval of its timeline. Renderers never skip such a
  /// tick, so every Canvas has a frame for it.
  public let isKeyFrameTick: Bool
  /// The key frame interval of the tick's timeline, in ticks. Key frame ticks are the multiples
  /// of it.
  public let keyFrameIntervalTicks: Int64

  public init(
    timelineID: UInt64,
    index: Int64,
    presentationTime: CMTime?,
    uptimeSeconds: TimeInterval,
    frameRate: Int,
    isKeyFrameTick: Bool,
    keyFrameIntervalTicks: Int64? = nil
  ) {
    self.timelineID = timelineID
    self.index = index
    self.presentationTime = presentationTime
    self.uptimeSeconds = uptimeSeconds
    self.frameRate = frameRate
    self.isKeyFrameTick = isKeyFrameTick
    self.keyFrameIntervalTicks = max(keyFrameIntervalTicks ?? Int64(frameRate) * 2, 1)
  }

  /// The key frame interval the tick belongs to; it changes exactly at key frame ticks.
  public var keyFrameIntervalIndex: Int64 { index / keyFrameIntervalTicks }
}

/// Receives the ticks of a `WorkspaceProgramClock`. Called on the clock's queue; a receiver
/// must return quickly and do its rendering elsewhere.
protocol WorkspaceProgramClockReceiver: AnyObject, Sendable {
  func programClockDidTick(_ tick: WorkspaceProgramClockTick)
}

/// The frame clock of a Workspace, independent of any `ProgramRuntime`.
///
/// The clock owns the Workspace frame rate, the frame pacing and the presentation times taken
/// from the PTS master. It runs while at least one receiver is attached and hands every
/// attached receiver the same ticks, so the Landscape and Portrait Canvases render the same
/// frame times.
// @unchecked Sendable: `configuration`, `receivers`, `timer` and `pendingEpochReset` are read and
// written only inside `lock`; `pacer`, `selector`, `timeline`, `nextIndex`,
// `activeConfiguration` and `missingMasterPTSTickCount` only on `queue`. The other members are
// immutable.
public final class WorkspaceProgramClock: @unchecked Sendable {
  private struct WeakReceiver {
    weak var value: (any WorkspaceProgramClockReceiver)?
  }

  private let lock = NSLock()
  private let queue = DispatchQueue(
    label: "tokyo.kaito.ldtx.WorkspaceProgramClock", qos: .userInteractive)
  private let captureSessionCoordinator: WorkspaceCaptureSessionCoordinator
  private let scheduler: any ProgramRuntimeScheduling
  private let runsTimer: Bool

  private var configuration: WorkspaceProgramClockConfiguration?
  private var receivers: [ObjectIdentifier: WeakReceiver] = [:]
  private var timer: DispatchSourceTimer?
  private var pendingEpochReset = false

  private var pacer = ProgramFramePacer()
  private var selector = ProgramVideoPTSSelector()
  private var timeline: UInt64 = 0
  private var nextIndex: Int64 = 0
  private var activeConfiguration: WorkspaceProgramClockConfiguration?
  private var missingMasterPTSTickCount: UInt64 = 0

  /// - Parameter runsTimer: `false` produces ticks only through `tickNow()`; for tests.
  public init(
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    configuration: WorkspaceProgramClockConfiguration? = nil,
    scheduler: any ProgramRuntimeScheduling = SystemProgramRuntimeScheduler(),
    runsTimer: Bool = true
  ) {
    self.captureSessionCoordinator = captureSessionCoordinator
    self.configuration = configuration
    self.scheduler = scheduler
    self.runsTimer = runsTimer
  }

  deinit {
    timer?.setEventHandler {}
    timer?.cancel()
  }

  public var currentConfiguration: WorkspaceProgramClockConfiguration? {
    lock.withLock { configuration }
  }

  /// Replaces the Workspace timing. A changed frame rate, PTS master or key frame interval
  /// starts a new timeline at the next tick.
  public func update(_ newConfiguration: WorkspaceProgramClockConfiguration) {
    lock.withLock {
      configuration = newConfiguration
      ensureTimerLocked()
    }
  }

  /// Commit prepared Canvas configurations between complete tick deliveries.
  /// Keep projection, media preparation and cleanup off the clock queue.
  /// The configuration lock cannot span publication, which can attach a receiver.
  @MainActor
  public func update(
    _ newConfiguration: WorkspaceProgramClockConfiguration,
    publishingPrograms publish: @Sendable () -> Void
  ) {
    betweenTicks {
      self.update(newConfiguration)
      publish()
    }
  }

  /// Serialize a short state change with delivery to every receiver. Keep
  /// media setup and client callbacks on the caller's side of the handoff.
  @MainActor
  func betweenTicks<T: Sendable>(_ change: @Sendable () -> T) -> T {
    queue.sync(execute: change)
  }

  /// Starts a new timeline at the next tick, anchored at the PTS master's next frame time.
  public func resetEpoch() {
    lock.withLock { pendingEpochReset = true }
  }

  func attach(_ receiver: any WorkspaceProgramClockReceiver) {
    lock.withLock {
      receivers[ObjectIdentifier(receiver)] = WeakReceiver(value: receiver)
      ensureTimerLocked()
    }
  }

  func detach(_ receiver: any WorkspaceProgramClockReceiver) {
    lock.withLock {
      receivers.removeValue(forKey: ObjectIdentifier(receiver))
      if receivers.isEmpty { stopTimerLocked() }
    }
  }

  /// Produces one tick immediately, without pacing, and delivers it to every receiver.
  @discardableResult
  func tickNow() -> WorkspaceProgramClockTick? {
    queue.sync { produceAndDeliverTick() }
  }

  private func ensureTimerLocked() {
    guard runsTimer, timer == nil, configuration != nil, !receivers.isEmpty else { return }
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.setEventHandler { [weak self] in self?.timerFired() }
    self.timer = timer
    queue.async { [weak self] in
      self?.pacer = ProgramFramePacer()
      timer.schedule(deadline: .now())
      timer.resume()
    }
  }

  private func stopTimerLocked() {
    timer?.setEventHandler {}
    timer?.cancel()
    timer = nil
  }

  private func timerFired() {
    dispatchPrecondition(condition: .onQueue(queue))
    guard let timer = lock.withLock({ self.timer }) else { return }
    guard let configuration = lock.withLock({ self.configuration }) else {
      timer.schedule(deadline: .now() + .milliseconds(100))
      return
    }
    let delayNanoseconds = pacer.delayBeforeNextFrame(
      nowNanoseconds: scheduler.nowNanoseconds,
      frameRate: configuration.frameRate
    )
    if delayNanoseconds > 0 {
      timer.schedule(deadline: .now() + .nanoseconds(Int(clamping: delayNanoseconds)))
      return
    }
    produceAndDeliverTick()
    timer.schedule(deadline: .now())
  }

  private func produceAndDeliverTick() -> WorkspaceProgramClockTick? {
    dispatchPrecondition(condition: .onQueue(queue))
    let (configuration, receivers, resetsEpoch) = lock.withLock {
      () -> (WorkspaceProgramClockConfiguration?, [any WorkspaceProgramClockReceiver], Bool) in
      receivers = receivers.filter { $0.value.value != nil }
      let resetsEpoch = pendingEpochReset
      pendingEpochReset = false
      return (configuration, receivers.values.compactMap(\.value), resetsEpoch)
    }
    guard let configuration else { return nil }
    if resetsEpoch || activeConfiguration != configuration {
      startTimeline(configuration)
    }
    let tick = makeTick(configuration)
    for receiver in receivers { receiver.programClockDidTick(tick) }
    return tick
  }

  private func startTimeline(_ configuration: WorkspaceProgramClockConfiguration) {
    activeConfiguration = configuration
    timeline &+= 1
    nextIndex = 0
    selector.reset()
    missingMasterPTSTickCount = 0
  }

  private func makeTick(
    _ configuration: WorkspaceProgramClockConfiguration
  ) -> WorkspaceProgramClockTick {
    let frameRate = max(configuration.frameRate, 1)
    let masterFrame = configuration.videoPTSMasterCameraID.flatMap {
      captureSessionCoordinator.latestFrame(forCameraID: $0)
    }
    let decision = selector.select(
      masterCameraID: configuration.videoPTSMasterCameraID,
      masterCaptureSessionID: masterFrame?.captureSessionID,
      masterPresentationTime: masterFrame?.sourcePresentationTime,
      frameDuration: CMTime(value: 1, timescale: CMTimeScale(clamping: frameRate))
    )
    let presentationTime: CMTime? =
      switch decision {
      case .advanced(let value): value
      case .waitingForMasterPTS, .stalled, .rejectedNonMonotonic, .rejectedMasterSourceChange:
        nil
      }
    switch decision {
    case .waitingForMasterPTS, .rejectedNonMonotonic, .rejectedMasterSourceChange:
      missingMasterPTSTickCount &+= 1
      if missingMasterPTSTickCount == 1 || missingMasterPTSTickCount.isMultiple(of: 120) {
        programClockLogger.notice(
          "Program clock tick has no master PTS masterConfigured=\(configuration.videoPTSMasterCameraID != nil, privacy: .public) masterFrameAvailable=\(masterFrame != nil, privacy: .public) count=\(self.missingMasterPTSTickCount, privacy: .public)"
        )
      }
    case .advanced, .stalled:
      break
    }
    let index = nextIndex
    nextIndex &+= 1
    let keyFrameInterval = Int64(frameRate) * Int64(max(configuration.keyFrameIntervalSeconds, 1))
    return WorkspaceProgramClockTick(
      timelineID: timeline,
      index: index,
      presentationTime: presentationTime,
      uptimeSeconds: scheduler.uptimeSeconds,
      frameRate: frameRate,
      isKeyFrameTick: index.isMultiple(of: keyFrameInterval),
      keyFrameIntervalTicks: keyFrameInterval
    )
  }
}

/// The ticks a renderer has not rendered yet: the latest tick, and the earliest key frame tick
/// that a slow render would otherwise skip. While an output needs every tick, the backlog also
/// keeps the ticks before the latest one, in order, up to a limit.
struct WorkspaceProgramClockTickBacklog: Sendable {
  /// Keep the projection with the tick, never in the published frame's timestamp.
  struct Entry: Sendable {
    let tick: WorkspaceProgramClockTick
    let inputs: ProgramTickInputs?
  }

  /// Ticks older than `latestTick`, oldest first, kept because an output needs every tick.
  private var queuedTicks: [Entry] = []
  private var pendingKeyFrameTick: Entry?
  private var latestTick: Entry?
  /// A key frame owed to the preview before any output subscribed.
  private var previewKeyFrame: Entry?

  var isEmpty: Bool { retainedCount == 0 && previewKeyFrame == nil }

  /// An output must not inherit preview lag. Keep the preview's earliest
  /// key frame outside the new output's bounded queue.
  mutating func beginOutput() {
    guard let latestTick else { return }
    let timeline = latestTick.tick.timelineID
    func currentKeyFrame(_ entry: Entry) -> Bool {
      entry.tick.isKeyFrameTick && entry.tick.timelineID == timeline
    }
    let queuedKey = queuedTicks.first(where: currentKeyFrame)
    let key = [previewKeyFrame, queuedKey, pendingKeyFrameTick, latestTick]
      .compactMap { $0 }.first(where: currentKeyFrame)
    removeAll()
    previewKeyFrame = key
  }

  /// Adds `tick` and returns whether that coalesced away a tick not rendered yet.
  ///
  /// - Parameter limit: When set, the backlog keeps every tick while it holds fewer than `limit`
  ///   ticks, and coalesces only beyond that.
  @discardableResult
  mutating func append(
    _ tick: WorkspaceProgramClockTick, inputs: ProgramTickInputs? = nil,
    keepingEveryTickUpTo limit: Int? = nil
  ) -> Bool {
    let entry = Entry(tick: tick, inputs: inputs)
    if let limit, let latestTick, pendingKeyFrameTick == nil, retainedCount < limit {
      queuedTicks.append(latestTick)
      self.latestTick = entry
      return false
    }
    let retainedBefore = retainedCount
    // A renderer more than a key frame interval behind keeps only the earliest key frame tick
    // of the current timeline; a key frame tick of an ended timeline is never rendered.
    if let latestTick, latestTick.tick.isKeyFrameTick,
      pendingKeyFrameTick?.tick.timelineID != latestTick.tick.timelineID
    {
      pendingKeyFrameTick = latestTick
    }
    latestTick = entry
    return retainedCount <= retainedBefore
  }

  private var retainedCount: Int {
    queuedTicks.count + (pendingKeyFrameTick == nil ? 0 : 1) + (latestTick == nil ? 0 : 1)
  }

  /// Removes and returns the tick to render next: the oldest kept tick, then a skipped key frame
  /// tick.
  mutating func next() -> Entry? {
    if let previewKeyFrame {
      self.previewKeyFrame = nil
      if latestTick == nil || previewKeyFrame.tick.timelineID == latestTick?.tick.timelineID {
        return previewKeyFrame
      }
    }
    if !queuedTicks.isEmpty {
      return queuedTicks.removeFirst()
    }
    if let pendingKeyFrameTick {
      self.pendingKeyFrameTick = nil
      if pendingKeyFrameTick.tick.timelineID == latestTick?.tick.timelineID {
        return pendingKeyFrameTick
      }
    }
    let tick = latestTick
    latestTick = nil
    return tick
  }

  mutating func removeAll() {
    previewKeyFrame = nil
    queuedTicks.removeAll()
    pendingKeyFrameTick = nil
    latestTick = nil
  }
}
