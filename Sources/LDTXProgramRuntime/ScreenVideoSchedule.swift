// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreMedia
import LDTXWorkspaceAppletInterface

struct ScreenVideoDisplay: Equatable, Sendable {
  let id: UInt32?
  let minimumInterval: TimeInterval
  let maximumInterval: TimeInterval

  @MainActor static var current: [Self] {
    NSScreen.screens.map {
      Self(
        id: $0.cgDirectDisplayID, minimumInterval: $0.minimumRefreshInterval,
        maximumInterval: $0.maximumRefreshInterval)
    }
  }

  static func resolve(ids: [UInt32], in displays: [Self]) -> Self? {
    // An independent window need not have an associated display. Don't guess
    // between multiple screens or substitute the main screen for a disconnected one.
    if ids.isEmpty { return displays.count == 1 ? displays.first : nil }
    guard ids.count == 1, let id = ids.first, id != 0 else { return nil }
    return displays.first { $0.id == id }
  }
}

/// The only mapping from display timing to the policy used by both the
/// copy scheduler and the Inspector. All intervals are in seconds.
struct ScreenVideoPlan: Equatable, Sendable {
  enum CopyTrigger: Sendable {
    case sample, renderCompletion
  }

  let timing: ScreenCaptureTiming
  let copyTrigger: CopyTrigger
  let fps: Int
  let sourcePeriod: CMTime?

  init(display: ScreenVideoDisplay?, fps: Int) {
    self.fps = fps
    guard let display, fps > 0, fps <= Int(Int32.max),
      display.minimumInterval >= 0.0001, display.maximumInterval <= 1,
      display.minimumInterval <= display.maximumInterval
    else {
      sourcePeriod = nil
      timing = .init(quality: .bestEffort, refreshRate: nil)
      copyTrigger = .renderCompletion
      return
    }
    let shortestPeriod = Self.period(hz: 1 / display.minimumInterval)
    let hz = 1 / shortestPeriod.seconds
    if display.minimumInterval != display.maximumInterval {
      sourcePeriod = nil
      let low = 1 / Self.period(hz: 1 / display.maximumInterval).seconds
      timing = .init(quality: .bestEffort, refreshRate: min(low, hz)...hz)
      copyTrigger = .renderCompletion
      return
    }
    sourcePeriod = shortestPeriod
    let quality: ScreenCaptureQuality
    if fps == 60, shortestPeriod == CMTime(value: 1001, timescale: 60000) {
      // Only one spare tick per 1,000 inputs. Give the copy the full interval
      // after pinning the current image so a long render need not fill the FIFO.
      quality = .buffered
      copyTrigger = .sample
    } else if fps == 60, shortestPeriod == CMTime(value: 1, timescale: 50) {
      quality = .buffered
      copyTrigger = .renderCompletion
    } else if Int64(shortestPeriod.timescale).isMultiple(of: shortestPeriod.value * Int64(fps)) {
      quality = .optimal
      copyTrigger = .sample
    } else if hz > Double(fps) {
      quality = .scheduled
      copyTrigger = .sample
    } else {
      quality = .bestEffort
      copyTrigger = .renderCompletion
    }
    timing = .init(quality: quality, refreshRate: hz...hz)
  }

  private static func period(hz: Double) -> CMTime {
    // Fixed 60 Hz can report 59.9967. Keep 60000/1001 distinct even when
    // NSScreen.maximumFramesPerSecond rounds both values to 60.
    let nominal = hz.rounded()
    let tolerance = nominal * 0.0002
    if abs(hz - nominal) <= tolerance {
      return CMTime(value: 1, timescale: Int32(nominal))
    }
    if abs(hz - nominal * 1000 / 1001) <= tolerance {
      return CMTime(value: 1001, timescale: Int32(nominal) * 1000)
    }
    return CMTime(value: 1000, timescale: Int32((hz * 1000).rounded()))
  }
}

/// Number of display periods per Program tick. The remainder distributes the
/// fractional steps across their common cycle without a high-frequency timer.
struct ScreenVideoCadence: Sendable {
  private let numerator: Int64
  private let denominator: Int64
  private var remainder: Int64 = 0

  init(sourcePeriod: CMTime, fps: Int, phase: Double = 0) {
    numerator = Int64(sourcePeriod.timescale)
    denominator = sourcePeriod.value * Int64(fps)
    // Carry up to one missed display period in addition to the fractional
    // phase. Dropping that whole period would keep the cycle one frame late.
    remainder = Int64(min(max(phase, 0), 2) * Double(denominator))
  }

  mutating func nextStride() -> Int64 {
    remainder += numerator
    // Catch up on shorter steps without inserting an oversized jump.
    let maximum = (numerator + denominator - 1) / denominator
    let stride = min(remainder / denominator, maximum)
    remainder -= stride * denominator
    return stride
  }
}

/// A Program tick opens at most one copy opportunity. When no Canvas is
/// rendering this component, a pending frame alone can wake the copy queue.
struct ScreenVideoSchedule {
  let plan: ScreenVideoPlan
  private let interval: TimeInterval
  private let decimating: Bool
  private var cadence: ScreenVideoCadence?
  private var targetPTS: Double?
  private var pushesUntilTarget: Int64 = 0
  private var calibrated = false
  private var newerInputBeforeCutoff = false
  private var ticksWithNewerInput = 0
  private var lastRender: WorkspaceProgramClockTick?
  private var nextRender: TimeInterval?
  private var permit = false
  private var lastCopy: TimeInterval?
  private var copyBudget: TimeInterval = 0.005

  init(plan: ScreenVideoPlan) {
    self.plan = plan
    let interval = 1 / Double(max(1, plan.fps))
    self.interval = interval
    decimating =
      plan.timing.quality == .scheduled
      || (plan.timing.quality == .optimal && (plan.sourcePeriod?.seconds ?? interval) < interval)
  }

  mutating func receivedFrame(at arrival: TimeInterval) {
    guard targetPTS != nil else { return }
    pushesUntilTarget -= 1
    // Leave half a display period of headroom for timestamp jitter before
    // switching to a newer phase. Barely making the cutoff is not enough.
    if plan.timing.quality == .optimal, !calibrated, !permit, let nextRender,
      let period = plan.sourcePeriod,
      arrival + copyBudget + period.seconds / 2 < nextRender
    {
      newerInputBeforeCutoff = true
    }
  }

  private mutating func resetPhase(restarting: Bool = false) {
    if restarting { calibrated = false }
    targetPTS = nil
    pushesUntilTarget = 0
    newerInputBeforeCutoff = false
    ticksWithNewerInput = 0
    cadence = nil
  }

  mutating func observeTick(
    _ tick: WorkspaceProgramClockTick, now: TimeInterval, pending: Bool, unread: Bool
  ) {
    guard tick.frameRate == plan.fps else { return }
    var anchor = tick.uptimeSeconds
    if let last = lastRender {
      if tick.timelineID == last.timelineID {
        guard tick.index > last.index else { return }
        if tick.index - last.index != 1 || tick.uptimeSeconds - last.uptimeSeconds > 1.5 * interval
        {
          resetPhase(restarting: true)
        } else if let nextRender, abs(nextRender - anchor) < interval / 2 {
          // A late timer callback does not move the Program pacer's next
          // deadline. Keep the earlier estimate until a discontinuity.
          anchor = min(nextRender, anchor)
        }
      } else {
        guard tick.uptimeSeconds >= last.uptimeSeconds else { return }
        resetPhase(restarting: true)
      }
    }
    lastRender = tick
    // Do not replay an overdue backlog as a burst of screen copies.
    guard tick.uptimeSeconds + interval > now else { return }
    nextRender = anchor + interval
    // An isolated late push can lock an integer stride to an older phase.
    // Calibrate once per continuous run, after half a second of usable
    // newer input. Do not repeatedly switch back and forth under jitter.
    if newerInputBeforeCutoff {
      newerInputBeforeCutoff = false
      ticksWithNewerInput += 1
      if ticksWithNewerInput * 2 >= plan.fps {
        resetPhase()
        calibrated = true
      }
    } else {
      ticksWithNewerInput = 0
    }
    // A late or still-running copy is already the next frame. Keep it until
    // the renderer samples it and reacquire phase on the following tick.
    if decimating && unread {
      copyBudget = min(interval / 2, copyBudget + 0.002)
      resetPhase()
    }
    permit = !unread && (pending || plan.timing.quality != .buffered)
  }

  func deadline(pts: CMTime, arrival: TimeInterval, now: TimeInterval) -> TimeInterval {
    let unpaced = lastCopy.map { $0 + interval } ?? now
    guard let nextRender else { return unpaced }
    // Drain a final still or keep capturing a hidden layer if renders cease.
    let fallback = max(unpaced, nextRender + interval)
    guard permit else { return fallback }
    switch plan.timing.quality {
    case .bestEffort, .buffered:
      return now
    case .optimal, .scheduled:
      // No input to skip at 1:1. Otherwise wait for the chosen PTS or
      // copy the latest available update just before the next render.
      guard decimating, let period = plan.sourcePeriod else { return now }
      let cutoff = nextRender - copyBudget
      guard let targetPTS, pts.isNumeric else { return cutoff }
      // SCK timestamps for consecutive display refreshes can jitter by more
      // than half a period. Use the number of pushes to disambiguate adjacent
      // frames, but let PTS catch up if an update was skipped or the source
      // animates at a lower rate. Never wait past the copy deadline.
      let reached = pushesUntilTarget <= 0 || pts.seconds >= targetPTS
      let fresh = cutoff - arrival < 2 * period.seconds + 0.001
      return reached && fresh ? now : cutoff
    }
  }

  mutating func beganCopy(pts: CMTime, arrival: TimeInterval, now: TimeInterval) {
    lastCopy = now
    defer { permit = false }
    guard decimating, let period = plan.sourcePeriod else { return }
    // A hidden layer drains its last still independently of the Program.
    // Never use that update to set the phase when the layer becomes visible.
    guard permit, let nextRender, now < nextRender, pts.isNumeric else {
      resetPhase()
      return
    }
    // A missed stride invalidates the previous phase. Restart at the last
    // usable update or the next fractional step can add a full period of lag.
    if let targetPTS, pushesUntilTarget != 0 || abs(pts.seconds - targetPTS) > period.seconds {
      resetPhase()
    }
    if cadence == nil, plan.timing.quality == .scheduled {
      let lead = nextRender - copyBudget - arrival
      cadence = ScreenVideoCadence(
        sourcePeriod: period, fps: plan.fps, phase: lead / period.seconds)
    }
    pushesUntilTarget = cadence?.nextStride() ?? Int64((interval / period.seconds).rounded())
    targetPTS = pts.seconds + Double(pushesUntilTarget) * period.seconds
  }

  mutating func completedCopy(duration: TimeInterval) {
    guard decimating, nextRender != nil else { return }
    // Increase quickly under load, then decay toward recent copy cost.
    copyBudget = min(interval / 2, max(0.005, copyBudget * 0.97, duration + 0.003))
  }
}
