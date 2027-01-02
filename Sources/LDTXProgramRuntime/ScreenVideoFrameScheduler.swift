// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCapture
import LDTXWorkspaceAppletInterface
import Synchronization

/// A single, re-armable wakeup per stream. No GPU work runs on the Program
/// clock, either Canvas render queue or ScreenCaptureKit's delivery queue.
// @unchecked Sendable: state is protected by its mutex. Only the serial
// timer queue uses the frame writer. An admitted IOSurface is read-only.
final class ScreenVideoFrameScheduler: @unchecked Sendable {
  private struct Input: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let pts: CMTime
    let arrival: TimeInterval
  }

  /// A pending picker can outlive a locally failed stream. Keep only
  /// the delegate's end signal alive, without retaining the copy resources.
  final class Termination: Sendable {
    private enum Cause { case userStopped, failed }
    private let cause = Mutex<Cause?>(nil)

    var ended: Bool { cause.withLock { $0 != nil } }
    var stoppedByUser: Bool { cause.withLock { $0 == .userStopped } }

    fileprivate func record(_ reason: String?) {
      cause.withLock {
        if $0 == nil { $0 = reason == nil ? .userStopped : .failed }
      }
    }
  }

  private struct State {
    var schedule: ScreenVideoSchedule
    var pending: [Input] = []
    var generation: UInt64 = 0
    var copying: Input?
    var blank = false
    var publishedSize: CGSize?
    var alarm: TimeInterval?

    mutating func reset(plan: ScreenVideoPlan) {
      generation &+= 1
      copying = nil
      pending.removeAll(keepingCapacity: true)
      schedule = ScreenVideoSchedule(plan: plan)
      alarm = nil
    }
  }

  let slot = ScreenVideoSlot()
  let termination = Termination()
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.screen-copy", qos: .userInitiated)
  private let timer: DispatchSourceTimer
  private let state: Mutex<State>
  private let writer: any ScreenVideoFrameWriting
  private let availabilityChanged: @Sendable (ScreenVideoSlot) -> Void
  private let ended: @Sendable (String?) -> Void

  init(
    plan: ScreenVideoPlan, writer: sending any ScreenVideoFrameWriting,
    availabilityChanged: @escaping @Sendable (ScreenVideoSlot) -> Void,
    ended: @escaping @Sendable (String?) -> Void
  ) {
    state = Mutex(State(schedule: ScreenVideoSchedule(plan: plan)))
    self.writer = writer
    self.availabilityChanged = availabilityChanged
    self.ended = ended
    timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
    timer.setEventHandler { [weak self] in self?.copyIfDue() }
    timer.activate()
  }

  deinit { timer.cancel() }

  var timing: ScreenCaptureTiming { state.withLock { $0.schedule.plan.timing } }
  /// Retiring a slot stops copies. Only ScreenCaptureKit can confirm that
  /// the underlying stream has already stopped.
  var streamEnded: Bool { termination.ended }
  var presentation: (blank: Bool, size: CGSize?) {
    state.withLock { ($0.blank, $0.publishedSize) }
  }

  func apply(_ plan: ScreenVideoPlan) {
    state.withLock { state in
      guard !slot.retired, state.schedule.plan != plan else { return }
      // The same stream may be showing a still. Pass its final pending
      // update to the new policy without carrying over the old FIFO.
      let newest = state.pending.last ?? state.copying
      state.reset(plan: plan)
      if let newest { state.pending.append(newest) }
      arm(&state)
    }
  }

  @discardableResult
  func retire() -> Bool {
    state.withLock { state in
      let wasActive = slot.retire()
      state.copying = nil
      state.pending.removeAll()
      timer.cancel()
      return wasActive
    }
  }

  func drain() async {
    await withCheckedContinuation { continuation in
      queue.async { continuation.resume() }
    }
  }

  func receive(_ event: ScreenVideoEvent) {
    switch event {
    case .ended(let reason):
      termination.record(reason)
      // A local failure may have retired the slot before the user stopped
      // sharing. The pending picker still needs that stop notification.
      if retire() || reason == nil { ended(reason) }
    case .failed(let reason):
      if retire() { ended(reason) }
    case .blank:
      let changed = state.withLock { state in
        guard !slot.retired else { return false }
        state.reset(plan: state.schedule.plan)
        slot.publish(nil)
        state.publishedSize = nil
        timer.schedule(deadline: .distantFuture)
        defer { state.blank = true }
        return !state.blank
      }
      if changed { availabilityChanged(slot) }
    case .frame(let buffer, let pts):
      state.withLock { state in
        guard !slot.retired else { return }
        let arrival = Self.now
        state.schedule.receivedFrame(at: arrival)
        let capacity = state.schedule.plan.timing.quality == .buffered ? 2 : 1
        if state.pending.count == capacity { state.pending.removeFirst() }
        state.pending.append(Input(buffer: buffer, pts: pts, arrival: arrival))
        arm(&state)
      }
    }
  }

  func didSample(_ tick: WorkspaceProgramClockTick) {
    notify(tick, at: .sample)
  }

  func didRender(_ tick: WorkspaceProgramClockTick) {
    notify(tick, at: .renderCompletion)
  }

  private func notify(_ tick: WorkspaceProgramClockTick, at trigger: ScreenVideoPlan.CopyTrigger) {
    state.withLock { state in
      guard trigger == state.schedule.plan.copyTrigger else { return }
      guard let unread = slot.unread(after: tick) else { return }
      state.schedule.observeTick(
        tick, now: Self.now, pending: !state.pending.isEmpty,
        unread: unread || state.copying != nil)
      arm(&state)
    }
  }

  private static var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

  private func arm(_ state: inout State) {
    guard let input = state.pending.first else { return }
    let deadline = state.schedule.deadline(pts: input.pts, arrival: input.arrival, now: Self.now)
    // An earlier wakeup will recheck the current policy and the current PTS.
    if let alarm = state.alarm, alarm <= deadline { return }
    state.alarm = deadline
    timer.schedule(deadline: DispatchTime(uptimeNanoseconds: UInt64(max(0, deadline) * 1e9)))
  }

  private func copyIfDue() {
    let start = Self.now
    let work = state.withLock { state -> (Input, UInt64)? in
      state.alarm = nil
      guard !slot.retired, let input = state.pending.first else { return nil }
      guard state.schedule.deadline(pts: input.pts, arrival: input.arrival, now: start) <= start
      else {
        arm(&state)
        return nil
      }
      state.schedule.beganCopy(pts: input.pts, arrival: input.arrival, now: start)
      state.copying = input
      return (state.pending.removeFirst(), state.generation)
    }
    guard let (input, generation) = work else { return }

    let result = Result { try writer.copy(input.buffer, time: input.pts) }
    let notify = state.withLock { state -> (@Sendable () -> Void)? in
      state.copying = nil
      guard generation == state.generation, !slot.retired else { return nil }
      switch result {
      case .success(let frame):
        state.schedule.completedCopy(duration: Self.now - start)
        slot.publish(frame)
        arm(&state)
        let size = CVImageBufferGetEncodedSize(frame.pixelBuffer)
        guard state.blank || size != state.publishedSize else { return nil }
        state.publishedSize = size
        state.blank = false
        return { [availabilityChanged, slot] in availabilityChanged(slot) }
      case .failure(let error):
        state.pending.removeAll()
        timer.cancel()
        guard slot.retire() else { return nil }
        return { [ended] in ended(error.localizedDescription) }
      }
    }
    notify?()
  }
}
