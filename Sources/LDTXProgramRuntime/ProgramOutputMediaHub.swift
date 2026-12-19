// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCorelibs
import LDTXMP4
import Synchronization

public enum ProgramOutputEncodingConfiguration {
  public static func make(
    configuration: ProgramRuntimeConfiguration,
    startNumber: Int = 1
  ) -> SegmentedMP4WriterConfiguration {
    configuration.outputProfile.makeSegmentedMP4Configuration(startNumber: startNumber)
  }
}

public struct ProgramOutputMediaChannelLimits: Sendable, Equatable {
  public var maximumPendingDuration: Duration
  public var drainTimeout: Duration

  public init(
    maximumPendingDuration: Duration = ProgramOutputLatency.budget,
    drainTimeout: Duration = .seconds(30)
  ) {
    self.maximumPendingDuration = maximumPendingDuration
    self.drainTimeout = drainTimeout
  }

  public static let `default` = ProgramOutputMediaChannelLimits()
}

public enum ProgramOutputMediaChannelError: Error, Equatable, Sendable {
  case backlogLimitExceeded
  case drainTimedOut
}

// @unchecked Sendable: The `CMSampleBuffer` is never mutated after creation; the same buffer is
// handed to every channel queue, where it is only read.
private struct ProgramOutputSendableSampleBuffer: @unchecked Sendable {
  let value: CMSampleBuffer
}

private enum ProgramOutputMediaEvent: Sendable {
  case mainVideo(ProgramOutputSendableSampleBuffer)
  case mainAudioMix(ProgramOutputSendableSampleBuffer)
  /// The mix of the sources that join the Twitch VOD track, published only by a session that
  /// produces it.
  case vodAudioMix(ProgramOutputSendableSampleBuffer)
  case control(@Sendable () -> Void)
  case outputWillStop
}

/// The Workspace-owned connection point between an Output Session and output
/// services. Each subscription has an independent serial media channel, so a
/// slow service cannot block the publisher or another service.
// @unchecked Sendable: `channelsByID` and `drainingChannelsByID` are read and written only inside
// `lock`, and the other members are immutable `let`s; each `Channel` is itself synchronized.
public final class ProgramOutputMediaHub: @unchecked Sendable {
  public struct Subscription: Hashable, Sendable {
    fileprivate let id: UUID
  }

  // @unchecked Sendable: `state` and `drainTask` are read and written only inside `lock`, handlers
  // run only on the channel's serial `queue`, and the other members are immutable `let`s.
  private final class Channel: @unchecked Sendable {
    private struct State {
      var isOpen = true
      var pendingEventCount = 0
      var pendingEnqueueInstants: [ContinuousClock.Instant] = []
      var pendingEnqueueHeadIndex = 0
      var didReportOverflow = false
      var hasMainAudioFormatDescription = false

      var oldestPendingEnqueueInstant: ContinuousClock.Instant? {
        guard pendingEnqueueInstants.indices.contains(pendingEnqueueHeadIndex) else { return nil }
        return pendingEnqueueInstants[pendingEnqueueHeadIndex]
      }

      mutating func appendPending(at instant: ContinuousClock.Instant) {
        pendingEventCount += 1
        pendingEnqueueInstants.append(instant)
      }

      mutating func completePending() {
        precondition(pendingEventCount > 0)
        pendingEventCount -= 1
        pendingEnqueueHeadIndex += 1
        if pendingEventCount == 0 {
          pendingEnqueueInstants.removeAll(keepingCapacity: true)
          pendingEnqueueHeadIndex = 0
        } else if pendingEnqueueHeadIndex >= 1_024,
          pendingEnqueueHeadIndex * 2 >= pendingEnqueueInstants.count
        {
          pendingEnqueueInstants.removeFirst(pendingEnqueueHeadIndex)
          pendingEnqueueHeadIndex = 0
        }
      }
    }

    let id: UUID
    let receivesVODAudioMix: Bool
    private let limits: ProgramOutputMediaChannelLimits
    private let handlers: Handlers
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var state = State()
    /// The drain's result once known, and the callers waiting for it until then.
    private var drainResult: Result<Void, ProgramOutputMediaChannelError>?
    private var drainWaiters: [@Sendable (Result<Void, ProgramOutputMediaChannelError>) -> Void]?

    init(
      id: UUID,
      receivesVODAudioMix: Bool,
      limits: ProgramOutputMediaChannelLimits,
      now: @escaping @Sendable () -> ContinuousClock.Instant,
      handlers: Handlers
    ) {
      self.id = id
      self.receivesVODAudioMix = receivesVODAudioMix
      self.limits = limits
      self.now = now
      self.handlers = handlers
      queue = DispatchQueue(
        label: "tokyo.kaito.ldtx.ProgramOutputMediaHub.\(id.uuidString)",
        qos: .userInitiated)
    }

    @discardableResult
    func enqueue(_ event: ProgramOutputMediaEvent) -> Bool {
      let now = now()
      let outcome = lock.withLock { () -> EnqueueOutcome in
        guard state.isOpen else { return .closed }
        let exceededDuration =
          state.oldestPendingEnqueueInstant.map {
            now - $0 >= limits.maximumPendingDuration
          } ?? false
        if exceededDuration {
          state.isOpen = false
          guard !state.didReportOverflow else { return .closed }
          state.didReportOverflow = true
          return .overflow
        }
        state.appendPending(at: now)
        if case .mainAudioMix(let sample) = event,
          sample.value.formatDescription != nil
        {
          state.hasMainAudioFormatDescription = true
        }
        queue.async { [self] in
          deliver(event)
          lock.withLock { state.completePending() }
        }
        return .accepted
      }
      if outcome == .overflow {
        DispatchQueue.global(qos: .userInitiated).async { [handlers] in
          handlers.failure(ProgramOutputMediaChannelError.backlogLimitExceeded)
        }
      }
      return outcome == .accepted
    }

    func hasMainAudioFormatDescription() -> Bool {
      lock.withLock { state.hasMainAudioFormatDescription }
    }

    func close() {
      lock.withLock { state.isOpen = false }
    }

    /// Closes the channel and reports once the events already accepted are delivered, or
    /// `drainTimedOut` after the drain timeout, whichever comes first.
    func drain(
      completionHandler: @escaping @Sendable (Result<Void, ProgramOutputMediaChannelError>) -> Void
    ) {
      enum Step {
        case report(Result<Void, ProgramOutputMediaChannelError>)
        case wait, start
      }
      let step = lock.withLock { () -> Step in
        state.isOpen = false
        if let drainResult { return .report(drainResult) }
        if drainWaiters != nil {
          drainWaiters?.append(completionHandler)
          return .wait
        }
        drainWaiters = [completionHandler]
        return .start
      }
      switch step {
      case .report(let result): completionHandler(result)
      case .wait: break
      case .start:
        queue.async { [self] in finishDrain(.success(())) }
        let timeout = limits.drainTimeout.components
        let nanoseconds =
          Int(timeout.seconds) * 1_000_000_000
          + Int(timeout.attoseconds / 1_000_000_000)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
          deadline: .now() + .nanoseconds(nanoseconds)
        ) { [self] in finishDrain(.failure(.drainTimedOut)) }
      }
    }

    /// Records the first drain result and reports it to every waiter, outside the lock.
    private func finishDrain(_ result: Result<Void, ProgramOutputMediaChannelError>) {
      let waiters = lock.withLock {
        () -> [@Sendable (Result<Void, ProgramOutputMediaChannelError>) -> Void] in
        guard drainResult == nil else { return [] }
        drainResult = result
        defer { drainWaiters = [] }
        return drainWaiters ?? []
      }
      for waiter in waiters { waiter(result) }
    }

    private func deliver(_ event: ProgramOutputMediaEvent) {
      switch event {
      case .mainVideo(let sample): handlers.video(sample.value)
      case .mainAudioMix(let sample): handlers.audioMix(sample.value)
      case .vodAudioMix(let sample): handlers.vodAudioMix(sample.value)
      case .control(let operation): operation()
      case .outputWillStop: handlers.outputWillStop()
      }
    }

    private enum EnqueueOutcome: Equatable { case accepted, closed, overflow }
  }

  private struct Handlers: Sendable {
    var video: @Sendable (CMSampleBuffer) -> Void
    var audioMix: @Sendable (CMSampleBuffer) -> Void
    var vodAudioMix: @Sendable (CMSampleBuffer) -> Void
    var outputWillStop: @Sendable () -> Void
    var failure: @Sendable (Error) -> Void
  }

  private let lock = NSLock()
  private let now: @Sendable () -> ContinuousClock.Instant
  private var channelsByID: [UUID: Channel] = [:]
  private var drainingChannelsByID: [UUID: Channel] = [:]

  public convenience init() { self.init(now: { ContinuousClock().now }) }

  init(now: @escaping @Sendable () -> ContinuousClock.Instant) { self.now = now }

  public func subscribe(
    limits: ProgramOutputMediaChannelLimits = .default,
    mainVideo: @escaping @Sendable (CMSampleBuffer) -> Void,
    mainAudioMix: @escaping @Sendable (CMSampleBuffer) -> Void,
    vodAudioMix: (@Sendable (CMSampleBuffer) -> Void)? = nil,
    outputWillStop: @escaping @Sendable () -> Void = {},
    failureHandler: @escaping @Sendable (Error) -> Void = { _ in }
  ) -> Subscription {
    let id = UUID()
    let channel = Channel(
      id: id,
      receivesVODAudioMix: vodAudioMix != nil,
      limits: limits,
      now: now,
      handlers: Handlers(
        video: mainVideo,
        audioMix: mainAudioMix,
        vodAudioMix: vodAudioMix ?? { _ in },
        outputWillStop: outputWillStop,
        failure: failureHandler))
    lock.withLock { channelsByID[id] = channel }
    return Subscription(id: id)
  }

  public func unsubscribe(_ subscription: Subscription) {
    let channel = lock.withLock { channelsByID.removeValue(forKey: subscription.id) }
    channel?.close()
  }

  /// Unsubscribes, then reports once the subscriber has received every event already accepted
  /// for it, or `drainTimedOut`.
  public func unsubscribe(
    _ subscription: Subscription,
    drained: @escaping @Sendable (Result<Void, ProgramOutputMediaChannelError>) -> Void
  ) {
    let channel: Channel? = lock.withLock {
      if let channel = drainingChannelsByID[subscription.id] { return channel }
      guard let channel = channelsByID.removeValue(forKey: subscription.id) else { return nil }
      drainingChannelsByID[subscription.id] = channel
      return channel
    }
    guard let channel else {
      drained(.success(()))
      return
    }
    channel.drain { [self] result in
      lock.withLock {
        if drainingChannelsByID[subscription.id] === channel {
          drainingChannelsByID.removeValue(forKey: subscription.id)
        }
      }
      drained(result)
    }
  }

  func publishMainVideo(_ sampleBuffer: CMSampleBuffer) {
    publish(.mainVideo(ProgramOutputSendableSampleBuffer(value: sampleBuffer)))
  }

  func publishMainAudioMix(_ sampleBuffer: CMSampleBuffer) {
    publish(.mainAudioMix(ProgramOutputSendableSampleBuffer(value: sampleBuffer)))
  }

  /// Delivers the VOD mix only to subscribers that asked for it, so it never fills the
  /// backlog of the others.
  func publishVODAudioMix(_ sampleBuffer: CMSampleBuffer) {
    let channels = lock.withLock { channelsByID.values.filter(\.receivesVODAudioMix) }
    let event = ProgramOutputMediaEvent.vodAudioMix(
      ProgramOutputSendableSampleBuffer(value: sampleBuffer))
    for channel in channels { channel.enqueue(event) }
  }

  func publishOutputWillStop() {
    publish(.outputWillStop)
  }

  public func enqueueControl(
    _ subscription: Subscription, operation: @escaping @Sendable () -> Void
  ) -> Bool {
    let channel = lock.withLock { channelsByID[subscription.id] }
    return channel?.enqueue(.control(operation)) ?? false
  }

  public func hasMainAudioFormatDescription(_ subscription: Subscription) -> Bool {
    let channel = lock.withLock { channelsByID[subscription.id] }
    return channel?.hasMainAudioFormatDescription() ?? false
  }

  private func publish(_ event: ProgramOutputMediaEvent) {
    let channels = lock.withLock { Array(channelsByID.values) }
    for channel in channels { channel.enqueue(event) }
  }
}
