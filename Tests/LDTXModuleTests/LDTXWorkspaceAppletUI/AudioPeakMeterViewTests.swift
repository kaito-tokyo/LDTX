// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import LDTXWorkspaceAppletUI
import Testing

@Suite("Audio peak meter view", .tags(.easy))
@MainActor
struct AudioPeakMeterViewUnitTestSuite {
  @Test("Segments cover the current level and stay hidden below their ranges")
  func segmentsFollowLevel() throws {
    let view = AudioPeakMeterView(peakProvider: { nil })
    view.frame = NSRect(x: 0, y: 0, width: 200, height: 10)
    expectTrue(view.segmentFrames().allSatisfy { $0 == nil })

    // -6 dBFS is level 0.9: full green and yellow, part of red.
    view.advance(peak: .init(level: pow(10, -6.0 / 20), measuredAt: 1), timestamp: 1)
    let frames = view.segmentFrames()
    expectEqual(frames[0], CGRect(x: 0, y: 0, width: 140, height: 10))
    let yellow = try require(frames[1])
    expectTrue(abs(yellow.minX - 140) < 0.001 && abs(yellow.width - 30) < 0.001)
    let red = try require(frames[2])
    expectTrue(abs(red.minX - 170) < 0.001 && abs(red.width - 10) < 0.001)
  }

  @Test("Steps measure release time from the previous step")
  func stepsUseElapsedTime() {
    let view = AudioPeakMeterView(peakProvider: { nil })
    view.advance(peak: .init(level: 1, measuredAt: 10), timestamp: 10)
    expectEqual(view.envelope.level, 1)
    view.advance(peak: .init(level: 0, measuredAt: 11.7), timestamp: 11.7)
    expectTrue(abs(view.envelope.decibels + 20) < 0.001)
  }

  @Test("LUB-1068: Assistive queries read the displayed sample without consuming engine peaks")
  func readPeak() {
    var polls = 0
    var now = 1.0
    let view = AudioPeakMeterView(
      title: "Portrait Master Peak", currentTime: { now },
      peakProvider: {
        polls += 1
        return .init(level: 1, measuredAt: now)
      })
    expectEqual(view.accessibilityLabel(), "Portrait Master Peak")
    expectEqual(view.accessibilityValueDescription(), "Level unavailable")
    view.advance(peak: .init(level: 0.5, measuredAt: now), timestamp: 1)
    expectTrue(view.accessibilityValueDescription()?.contains("dBFS") == true)
    expectTrue(abs(((view.accessibilityValue() as? NSNumber)?.floatValue ?? 0) + 6.02) < 0.05)
    now = 2
    view.advance(peak: .init(level: 0, measuredAt: now), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "No signal detected")
    expectEqual((view.accessibilityValue() as? NSNumber)?.floatValue, -60)
    expectTrue(view.envelope.decibels > -60)
    now = 3
    view.advance(peak: .init(level: .nan, measuredAt: now), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "Level unavailable")
    expectTrue(view.accessibilityValue() == nil)
    now = 4
    view.advance(peak: .init(level: 0.0001, measuredAt: now), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "Below -60 dBFS")
    now = 6
    expectEqual(view.accessibilityValueDescription(), "Level unavailable")
    expectTrue(view.accessibilityValue() == nil)
    expectEqual(polls, 0)
  }

  @Test("LUB-1068: A brief overload remains queryable after the next sample")
  func readOverload() {
    var now = 1.0
    let view = AudioPeakMeterView(currentTime: { now }, peakProvider: { nil })
    view.advance(peak: .init(level: 1, measuredAt: now), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "Full scale, 0 dBFS")
    now = 2
    view.advance(peak: .init(level: 1.1, measuredAt: now, lastOverload: 2), timestamp: now)
    expectEqual((view.accessibilityValue() as? NSNumber)?.floatValue, 0)
    now = 3
    view.advance(peak: .init(level: 0.1, measuredAt: now, lastOverload: 2), timestamp: now)
    expectTrue(view.accessibilityValueDescription()?.contains("clipping risk") == true)
    now = 4
    expectTrue(view.accessibilityValueDescription()?.contains("clipping risk") == false)
    view.advance(peak: .init(level: 0, measuredAt: now, lastOverload: 2), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "No signal detected")
  }

  @Test("LUB-1068: Returning to the meter never restarts a two-second overload warning")
  func delayedRead() {
    var now = 10.0
    let view = AudioPeakMeterView(currentTime: { now }, peakProvider: { nil })
    view.advance(peak: .init(level: 1.25, measuredAt: 1, lastOverload: 1), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "Level unavailable")
    expectTrue(view.accessibilityValue() == nil)
    view.advance(peak: .init(level: 0, measuredAt: now, lastOverload: 1), timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "No signal detected")
    // A recent overload is still reported, but only for the original interval.
    view.advance(peak: .init(level: 0, measuredAt: now, lastOverload: 8.5), timestamp: now)
    expectTrue(view.accessibilityValueDescription()?.contains("clipping risk") == true)
    now = 10.5
    expectEqual(view.accessibilityValueDescription(), "No signal detected")
    view.advance(peak: nil, timestamp: now)
    expectEqual(view.accessibilityValueDescription(), "Level unavailable")
    expectTrue(view.accessibilityValue() == nil)
  }

  @Test("LUB-1068: The accessible meter passes events through")
  func passesEventsThrough() {
    let view = AudioPeakMeterView(peakProvider: { nil })
    view.frame = NSRect(x: 0, y: 0, width: 200, height: 10)
    expectTrue(view.isAccessibilityElement())
    expectEqual(view.accessibilityRole(), .levelIndicator)
    expectEqual(view.accessibilityCustomActions()?.first?.name, "Read Audio Peak")
    expectEqual(view.accessibilityIdentifier(), "audioPeakMeter")
    expectTrue(view.hitTest(NSPoint(x: 10, y: 5)) == nil)
    expectTrue(!view.accessibilityPerformPress())
  }
}
