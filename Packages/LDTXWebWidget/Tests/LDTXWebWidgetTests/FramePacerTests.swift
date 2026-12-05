// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWebWidget
import Testing

@Suite struct FramePacerTests {
  @Test func handsOutEachFrameOnce() {
    var pacer = WebWidgetFramePacer(frameRate: 30)
    #expect(pacer.nextFrame(at: 0) == 0)
    #expect(pacer.pageTime == 0)
    #expect(pacer.nextFrame(at: 0.01) == nil)
    #expect(pacer.nextDeadline == 1.0 / 30)
    #expect(pacer.nextFrame(at: 1.0 / 30 + 1e-9) == 1)
    #expect(abs(pacer.pageTime - 1_000.0 / 30) < 1e-9)
  }

  @Test func catchesUpWithRealTimeAfterDroppedFrames() {
    var pacer = WebWidgetFramePacer(frameRate: 30)
    _ = pacer.nextFrame(at: 0)
    // Half a second late: frames 1 to 14 are dropped, and page time follows real time.
    #expect(pacer.nextFrame(at: 0.5) == 15)
    #expect(pacer.pageTime == 500)
    #expect(pacer.nextDeadline == 16.0 / 30)
  }

  @Test func hiddenWidgetsOnlyAdvance() {
    #expect(WebWidgetFramePacer.work(isVisible: true) == .render)
    #expect(WebWidgetFramePacer.work(isVisible: false) == .advance)
  }

  @Test func frameRateChangeKeepsPageTimeMonotonic() {
    var pacer = WebWidgetFramePacer(frameRate: 10)
    _ = pacer.nextFrame(at: 0)
    _ = pacer.nextFrame(at: 1.05)
    #expect(pacer.frame == 10)
    #expect(pacer.pageTime == 1_000)
    pacer.setFrameRate(20)
    #expect(pacer.frameRate == 20)
    #expect(pacer.pageTime == 1_000)
    #expect(pacer.nextFrame(at: 1.05) == 11)
    #expect(pacer.pageTime == 1_050)
    #expect(pacer.nextFrame(at: 2) == 30)
    #expect(pacer.pageTime == 2_000)
  }

  @Test func clampsFrameRate() {
    #expect(WebWidgetFramePacer(frameRate: 0).frameRate == 1)
    #expect(WebWidgetFramePacer(frameRate: 240).frameRate == 60)
  }
}
