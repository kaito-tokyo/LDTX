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
    let view = AudioPeakMeterView(peakProvider: { 0 })
    view.frame = NSRect(x: 0, y: 0, width: 200, height: 10)
    expectTrue(view.segmentFrames().allSatisfy { $0 == nil })

    // -6 dBFS is level 0.9: full green and yellow, part of red.
    view.advance(peak: pow(10, -6.0 / 20), timestamp: 1)
    let frames = view.segmentFrames()
    expectEqual(frames[0], CGRect(x: 0, y: 0, width: 140, height: 10))
    let yellow = try require(frames[1])
    expectTrue(abs(yellow.minX - 140) < 0.001 && abs(yellow.width - 30) < 0.001)
    let red = try require(frames[2])
    expectTrue(abs(red.minX - 170) < 0.001 && abs(red.width - 10) < 0.001)
  }

  @Test("Steps measure release time from the previous step")
  func stepsUseElapsedTime() {
    let view = AudioPeakMeterView(peakProvider: { 0 })
    view.advance(peak: 1, timestamp: 10)
    expectEqual(view.envelope.level, 1)
    view.advance(peak: 0, timestamp: 11.7)
    expectTrue(abs(view.envelope.decibels + 20) < 0.001)
  }

  @Test("The meter is hidden from accessibility and passes events through")
  func passesEventsThrough() {
    let view = AudioPeakMeterView(peakProvider: { 0 })
    view.frame = NSRect(x: 0, y: 0, width: 200, height: 10)
    expectTrue(!view.isAccessibilityElement())
    expectEqual(view.accessibilityIdentifier(), "audioPeakMeter")
    expectTrue(view.hitTest(NSPoint(x: 10, y: 5)) == nil)
  }
}
