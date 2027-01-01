// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
@testable import LDTXProgramRuntime
import Testing

@Suite(.tags(.medium))
struct ScreenVideoScheduleUnitTestSuite {
  private func fixed(_ hz: Double, _ fps: Int) -> ScreenVideoPlan {
    ScreenVideoPlan(
      display: .init(id: 1, minimumInterval: 1 / hz, maximumInterval: 1 / hz), fps: fps)
  }

  @Test(
    "LUB-1087: Assign timing from display intervals, including near-integer and fractional rates")
  func quality() {
    let rows: [(Double, ScreenCaptureQuality, ScreenCaptureQuality)] = [
      (30, .optimal, .bestEffort), (50, .scheduled, .buffered),
      (59.94, .scheduled, .buffered), (1 / 0.016683333, .scheduled, .buffered),
      (60, .optimal, .optimal), (1 / 0.016667583, .optimal, .optimal),
      (120, .optimal, .optimal), (144, .scheduled, .scheduled),
      (165, .scheduled, .scheduled), (180, .optimal, .optimal),
      (180.003, .optimal, .optimal), (75, .scheduled, .scheduled),
      (240, .optimal, .optimal), (59.8, .scheduled, .bestEffort),
    ]
    for (hz, at30, at60) in rows {
      expectEqual(fixed(hz, 30).timing.quality, at30)
      expectEqual(fixed(hz, 60).timing.quality, at60)
    }
    expectEqual(fixed(59.94, 30).sourcePeriod, CMTime(value: 1001, timescale: 60000))
    expectEqual(fixed(1 / 0.016667583, 30).timing.refreshRate, 60...60)
    for hz in [Double.nan, .infinity, -1, 0] {
      expectEqual(fixed(hz, 60).timing.quality, .bestEffort)
      expectTrue(fixed(hz, 60).timing.refreshRate == nil)
    }
  }

  @Test("LUB-1087: Choose the copy trigger from the fixed source period and Canvas rate")
  func copyTrigger() {
    for hz in [59.94, 60000.0 / 1001, 1 / 0.016683333] {
      let plan = fixed(hz, 60)
      expectEqual(plan.timing.quality, .buffered)
      expectEqual(plan.copyTrigger, .sample)
    }
    expectEqual(fixed(50, 60).copyTrigger, .renderCompletion)
    expectEqual(fixed(59.8, 60).copyTrigger, .renderCompletion)
    expectEqual(fixed(59.94, 120).copyTrigger, .renderCompletion)
    expectEqual(fixed(60, 60).copyTrigger, .sample)
    expectEqual(fixed(59.94, 30).copyTrigger, .sample)
    expectEqual(fixed(50, 30).copyTrigger, .sample)
    let variable = ScreenVideoDisplay(id: 1, minimumInterval: 0.016683333, maximumInterval: 0.02)
    expectEqual(ScreenVideoPlan(display: variable, fps: 60).copyTrigger, .renderCompletion)
    expectEqual(ScreenVideoPlan(display: nil, fps: 60).copyTrigger, .renderCompletion)
  }

  @Test("LUB-1087: Choose Best Effort for variable and unidentified screens")
  func displaySelection() {
    let pro = ScreenVideoDisplay(id: 1, minimumInterval: 0.008333291, maximumInterval: 0.041666667)
    let vrr = ScreenVideoDisplay(id: 2, minimumInterval: 0.005555458, maximumInterval: 0.020832958)
    let screens = [pro, vrr]
    expectEqual(ScreenVideoDisplay.resolve(ids: [2], in: screens), vrr)
    expectEqual(ScreenVideoDisplay.resolve(ids: [], in: [pro]), pro)
    for ids: [UInt32] in [[], [0], [3], [1, 2]] {
      expectTrue(ScreenVideoDisplay.resolve(ids: ids, in: screens) == nil)
    }
    expectTrue(ScreenVideoDisplay.resolve(ids: [2], in: [pro]) == nil)
    for fps in [30, 60] {
      expectEqual(
        ScreenVideoPlan(display: pro, fps: fps).timing,
        .init(quality: .bestEffort, refreshRate: 24...120))
      expectEqual(
        ScreenVideoPlan(display: vrr, fps: fps).timing,
        .init(quality: .bestEffort, refreshRate: 48...180))
      expectEqual(
        ScreenVideoPlan(display: nil, fps: fps).timing,
        .init(quality: .bestEffort, refreshRate: nil))
    }
  }

  @Test("LUB-1087: Fractional selection closes exactly on each common cycle")
  func ratios() throws {
    for (hz, fps, count, expected) in [
      (50.0, 30, 3, 5), (59.94, 30, 1001, 2000),
      (144, 30, 5, 24), (144, 60, 5, 12), (165, 30, 2, 11), (165, 60, 4, 11),
    ] {
      let source = try require(fixed(hz, fps).sourcePeriod)
      var cadence = ScreenVideoCadence(sourcePeriod: source, fps: fps)
      for _ in 0..<10 {
        var sum: Int64 = 0
        for index in 1...count {
          sum += cadence.nextStride()
          try require(sum == Int64(expected * index / count))
        }
        expectEqual(sum, Int64(expected))
      }
    }
  }

  private func tick(_ index: Int64, fps: Int, timeline: UInt64 = 1) -> WorkspaceProgramClockTick {
    .init(
      timelineID: timeline, index: index, presentationTime: nil,
      uptimeSeconds: Double(index) / Double(fps), frameRate: fps, isKeyFrameTick: index == 0)
  }

  @Test("LUB-1087: Share one opportunity per tick and never overwrite a late copy")
  func permits() {
    for hz in [30.0, 50, 59.94, 60, 120, 144, 165, 180] {
      var schedule = ScreenVideoSchedule(plan: fixed(hz, 60))
      let a = tick(0, fps: 60)
      schedule.observeTick(a, now: 0.001, pending: true, unread: false)
      let deadline = schedule.deadline(pts: .zero, arrival: 0.001, now: 0.001)
      expectTrue(deadline < 1 / 60.0)
      schedule.beganCopy(pts: .zero, arrival: deadline, now: deadline)
      schedule.observeTick(a, now: deadline, pending: true, unread: false)
      expectTrue(schedule.deadline(pts: .zero, arrival: deadline, now: deadline) > 1 / 60.0)
      schedule.observeTick(tick(1, fps: 60), now: 0.018, pending: true, unread: true)
      expectTrue(schedule.deadline(pts: .zero, arrival: 0.018, now: 0.018) > 2 / 60.0)
      schedule.observeTick(tick(2, fps: 60), now: 0.035, pending: true, unread: false)
      expectTrue(schedule.deadline(pts: .zero, arrival: 0.035, now: 0.035) < 3 / 60.0)
    }
  }

  @Test("LUB-1087: Buffered waits for the next tick and Best Effort accepts a late push")
  func latePush() {
    var buffered = ScreenVideoSchedule(plan: fixed(59.94, 60))
    var best = ScreenVideoSchedule(plan: fixed(30, 60))
    buffered.observeTick(tick(0, fps: 60), now: 0.001, pending: false, unread: false)
    best.observeTick(tick(0, fps: 60), now: 0.001, pending: false, unread: false)
    expectEqual(best.deadline(pts: .zero, arrival: 0.005, now: 0.005), 0.005)
    let fallback = buffered.deadline(pts: .zero, arrival: 0.005, now: 0.005)
    expectTrue(fallback > 1 / 60.0 && fallback <= 2 / 60.0)
    buffered.observeTick(tick(1, fps: 60), now: 0.018, pending: true, unread: false)
    expectEqual(buffered.deadline(pts: .zero, arrival: 0.018, now: 0.018), 0.018)
  }

  @Test("LUB-1087: Ignore duplicate, obsolete, mismatched and overdue Program ticks")
  func discontinuity() {
    var schedule = ScreenVideoSchedule(plan: fixed(50, 60))
    let first = tick(3, fps: 60)
    schedule.observeTick(first, now: first.uptimeSeconds, pending: true, unread: false)
    schedule.beganCopy(pts: .zero, arrival: 0.05, now: 0.05)
    let fallback = schedule.deadline(pts: .zero, arrival: 0.051, now: 0.051)
    expectTrue(fallback > 0.051)
    for late in [first, tick(2, fps: 60), tick(2, fps: 30), tick(4, fps: 60)] {
      let now = late.index == 4 ? 0.09 : max(0.051, late.uptimeSeconds)
      schedule.observeTick(late, now: now, pending: true, unread: false)
      expectEqual(schedule.deadline(pts: .zero, arrival: 0.051, now: now), fallback)
    }
    let resumed = WorkspaceProgramClockTick(
      timelineID: 2, index: 0, presentationTime: nil, uptimeSeconds: 0.1,
      frameRate: 60, isKeyFrameTick: true)
    schedule.observeTick(resumed, now: 0.101, pending: true, unread: false)
    expectEqual(schedule.deadline(pts: .zero, arrival: 0.1, now: 0.101), 0.101)
    schedule.beganCopy(pts: .zero, arrival: 0.1, now: 0.101)
    schedule.observeTick(tick(5, fps: 60), now: 0.102, pending: true, unread: false)
    expectTrue(schedule.deadline(pts: .zero, arrival: 0.102, now: 0.102) > 0.102)
  }

  @Test("LUB-1087: A missing or reset source timestamp still gets a delivery deadline")
  func timestampReset() {
    var schedule = ScreenVideoSchedule(plan: fixed(50, 30))
    let timestamps: [CMTime] = [
      CMTime(value: 1234, timescale: 50), .invalid, .zero, .indefinite,
      CMTime(value: 77, timescale: 50), CMTime(value: 2, timescale: 50),
    ]
    for (i, pts) in timestamps.enumerated() {
      let start = Double(i) / 30
      schedule.observeTick(tick(Int64(i), fps: 30), now: start, pending: false, unread: false)
      let arrival = start + 0.007
      let due = schedule.deadline(pts: pts, arrival: arrival, now: arrival)
      expectTrue(due >= arrival && due < start + 1 / 30.0)
      schedule.beganCopy(pts: pts, arrival: arrival, now: due)
    }
  }

  // Simulate arrival and deadline events, including updates between
  // selection and rendering. Keep the same latest-only policy as the stream.
  private func selections(
    hz: Double, fps: Int, ticks: Int, arrival: (Int) -> Double
  ) -> [Int] {
    let plan = fixed(hz, fps)
    var schedule = ScreenVideoSchedule(plan: plan)
    var input = 0
    var pending: Int?
    var selected = [Int]()
    func pts(_ i: Int) -> CMTime {
      CMTime(seconds: arrival(i) - 0.001, preferredTimescale: 1_000_000_000)
    }
    for index in 0..<ticks {
      let start = Double(index) / Double(fps)
      let end = Double(index + 1) / Double(fps)
      schedule.observeTick(
        tick(Int64(index), fps: fps), now: start, pending: pending != nil, unread: false)
      var now = start
      while true {
        let due =
          pending.map { schedule.deadline(pts: pts($0), arrival: arrival($0), now: now) }
          ?? .infinity
        if arrival(input) <= due && arrival(input) < end {
          now = arrival(input)
          schedule.receivedFrame(at: now)
          pending = input
          input += 1
        } else if let current = pending, due < end {
          now = max(now, due)
          schedule.beganCopy(pts: pts(current), arrival: arrival(current), now: now)
          selected.append(current)
          pending = nil
        } else {
          break
        }
      }
    }
    return selected
  }

  @Test("LUB-1087: Timestamp jitter does not alternate one and three frame strides at 60 Hz")
  func captureJitter() {
    // An on-time producer can still see over half a period of variation
    // between its presentation and the SCK callback timestamp.
    for phase in [0.15, 0.48, 0.87] {
      let selected = selections(hz: 60, fps: 30, ticks: 300) { i in
        let jitter = (17 * i) % 29 < 10 ? 0.011 : 0
        return (Double(i) + phase) / 60 + jitter
      }
      expectEqual(selected.count, 300)
      let stable = selected.dropFirst(10)
      expectTrue(zip(stable, stable.dropFirst()).allSatisfy { $1 - $0 == 2 })
    }
  }

  @Test("LUB-1087: An isolated late update does not permanently delay an integer stride")
  func integerRecovery() {
    let delayed = selections(hz: 60, fps: 30, ticks: 120) { i in
      (Double(i) + 0.1) / 60 + (i == 1 ? 0.012 : 0)
    }
    let ideal = selections(hz: 60, fps: 30, ticks: 120) { (Double($0) + 0.1) / 60 }
    expectTrue(delayed.first != ideal.first)
    expectTrue(delayed.dropFirst(30).elementsEqual(ideal.dropFirst(30)))

    let recurring = selections(hz: 60, fps: 30, ticks: 300) { i in
      (Double(i) + 0.1) / 60 + (i % 80 == 1 ? 0.012 : 0)
    }
    let settled = recurring.dropFirst(50)
    expectEqual(settled.count, 250)
    expectTrue(zip(settled, settled.dropFirst()).allSatisfy { $1 - $0 == 2 })
  }

  @Test("LUB-1087: Keep a regular integer stride when the next update barely meets the cutoff")
  func marginalUpdates() {
    let selected = selections(hz: 60, fps: 30, ticks: 300) { i in
      (Double(i) + 0.61) / 60 + (i % 60 == 1 ? 0.003 : 0)
    }
    expectEqual(selected.count, 300)
    expectTrue(zip(selected, selected.dropFirst()).allSatisfy { $1 - $0 == 2 })
  }

  @Test("LUB-1087: Simulated input and Program clocks select one fresh frame per tick")
  func steadyClocks() {
    let cases: [(Double, Int, Int, Int)] = [
      (30, 30, 1, 1), (50, 30, 3, 5), (60000.0 / 1001, 30, 1001, 2000),
      (60, 30, 1, 2), (60, 60, 1, 1), (120, 30, 1, 4), (120, 60, 1, 2),
      (144, 30, 5, 24), (144, 60, 5, 12), (165, 30, 2, 11), (165, 60, 4, 11),
      (180, 30, 1, 6), (180, 60, 1, 3),
    ]
    for (hz, fps, cycle, periods) in cases {
      for phase in [0.15, 0.48, 0.87] {
        let ticks = 1002
        let selected = selections(hz: hz, fps: fps, ticks: ticks) { (Double($0) + phase) / hz }
        let ratio = hz / Double(fps)
        let message = Comment(rawValue: "\(hz) Hz -> \(fps) fps, phase \(phase)")
        expectEqual(selected.count, ticks, message)
        expectTrue(
          zip(selected, selected.dropFirst(cycle)).allSatisfy { $1 - $0 == periods }, message)
        expectTrue(
          zip(selected, selected.dropFirst()).allSatisfy {
            ($1 - $0) == Int(floor(ratio)) || ($1 - $0) == Int(ceil(ratio))
          }, message)
      }
    }
  }

  @Test("LUB-1087: Start a visible layer on Program timing after unpaced copies")
  func initialVisibleFrame() {
    var plan = ScreenVideoSchedule(plan: fixed(60, 30))
    plan.beganCopy(pts: .zero, arrival: 0, now: 0)
    plan.completedCopy(duration: 0.02)
    plan.observeTick(tick(1, fps: 30), now: 0.034, pending: true, unread: false)
    plan.receivedFrame(at: 0.017)
    plan.receivedFrame(at: 0.034)
    let due = plan.deadline(
      pts: CMTime(value: 2, timescale: 60), arrival: 0.034, now: 0.034)
    expectTrue(due > 0.05 && due < 2 / 30.0)
  }

  @Test("LUB-1087: Reacquire the 50 Hz cycle after missing a selection deadline")
  func fractionalRecovery() throws {
    let period = try require(fixed(50, 30).sourcePeriod)
    var cadence = ScreenVideoCadence(sourcePeriod: period, fps: 30, phase: 1.2)
    expectEqual(cadence.nextStride(), 2)
    // A late push and its successor arrive just 9 ms apart. Do not keep
    // selecting a picture from an earlier tick once regular delivery resumes.
    let selected = selections(hz: 50, fps: 30, ticks: 300) { i in
      (Double(i) + 0.1) / 50 + (i == 11 ? 0.011 : 0)
    }
    expectEqual(selected.count, 300)
    let ideal = selections(hz: 50, fps: 30, ticks: 300) { (Double($0) + 0.1) / 50 }
    expectTrue(selected.dropFirst(10).elementsEqual(ideal.dropFirst(10)))
  }
}
