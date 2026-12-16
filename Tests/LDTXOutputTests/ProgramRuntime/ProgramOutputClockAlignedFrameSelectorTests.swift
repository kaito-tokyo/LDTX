// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import LDTXMP4
@testable import LDTXProgramRuntime
import Testing

extension OutputTestSuite {
  @Suite
  struct ProgramOutputClockAlignedFrameSelectorUnitTestSuite {
    @Test(
      "LUB-1059: Clock-aligned renditions key on the Workspace clock",
      arguments: FrameSelectorCase.all)
    func clockAlignedRenditionsKeyOnTheWorkspaceClock(_ testCase: FrameSelectorCase) {
      var selector = ProgramOutputClockAlignedFrameSelector(frameRateDivisor: testCase.divisor)
      var encoded: [Int64] = []
      var keyed: [Int64] = []
      for tick in testCase.ticks {
        let decision = selector.select(tick)
        if decision.encodes { encoded.append(tick.index) }
        if decision.forcesKeyFrame {
          #expect(decision.encodes)
          keyed.append(tick.index)
        }
      }
      #expect(encoded == testCase.encoded)
      #expect(keyed == testCase.keyed)
    }

    @Test("LUB-1059: Frames without clock ticks are thinned by count without forced keys")
    func framesWithoutClockTicksAreThinnedByCount() {
      var selector = ProgramOutputClockAlignedFrameSelector(frameRateDivisor: 2)
      let decisions = (0..<4).map { _ in selector.select(nil) }
      #expect(decisions.map(\.encodes) == [true, false, true, false])
      #expect(decisions.map(\.forcesKeyFrame) == [false, false, false, false])
    }

    @Test(
      "LUB-1059: Renditions must fit the Canvas and the Workspace clock",
      arguments: RenditionFitCase.all)
    func renditionsMustFitTheCanvasAndTheClock(_ testCase: RenditionFitCase) {
      let divisor = testCase.rendition.frameRateDivisor(
        canvasWidth: 1_920, canvasHeight: 1_080, canvasFrameRate: 60,
        clockKeyFrameIntervalSeconds: testCase.clockKeyFrameIntervalSeconds)
      #expect(divisor == testCase.divisor)
    }
  }
}

struct FrameSelectorCase: CustomTestStringConvertible, Sendable {
  var name: String
  var divisor: Int
  var ticks: [WorkspaceProgramClockTick]
  var encoded: [Int64]
  var keyed: [Int64]

  var testDescription: String { name }

  static func tick(_ index: Int64, timeline: UInt64 = 1) -> WorkspaceProgramClockTick {
    WorkspaceProgramClockTick(
      timelineID: timeline, index: index,
      presentationTime: CMTime(value: index, timescale: 60),
      uptimeSeconds: Double(index) / 60, frameRate: 60,
      isKeyFrameTick: index.isMultiple(of: 120), keyFrameIntervalTicks: 120)
  }

  static let all: [FrameSelectorCase] = [
    FrameSelectorCase(
      name: "encoding starts at a key frame tick",
      divisor: 1, ticks: [3, 4, 5, 120, 121, 122].map { tick($0) },
      encoded: [120, 121, 122], keyed: [120]),
    FrameSelectorCase(
      name: "a divisor of two encodes even ticks",
      divisor: 2, ticks: (0...4).map { tick($0) },
      encoded: [0, 2, 4], keyed: [0]),
    FrameSelectorCase(
      name: "a lost key frame tick keys the next tick of its interval",
      divisor: 1, ticks: [0, 1, 121].map { tick($0) },
      encoded: [0, 1, 121], keyed: [0, 121]),
    FrameSelectorCase(
      name: "a repeated tick is not encoded again",
      divisor: 1, ticks: [0, 1, 1].map { tick($0) },
      encoded: [0, 1], keyed: [0]),
    FrameSelectorCase(
      name: "a new timeline starts with a key frame",
      divisor: 1, ticks: [tick(0), tick(1), tick(0, timeline: 2)],
      encoded: [0, 1, 0], keyed: [0, 0]),
  ]
}

struct RenditionFitCase: CustomTestStringConvertible, Sendable {
  var name: String
  var rendition: ProgramOutputVideoRendition
  var clockKeyFrameIntervalSeconds: Int?
  var divisor: Int?

  var testDescription: String { name }

  static func rendition(
    _ width: Int, _ height: Int, _ frameRate: Int, keyFrameIntervalSeconds: Int = 2
  ) -> ProgramOutputVideoRendition {
    ProgramOutputVideoRendition(
      width: width, height: height, frameRate: frameRate, videoBitRate: 500_000,
      profile: .main, keyFrameIntervalSeconds: keyFrameIntervalSeconds)
  }

  static let all: [RenditionFitCase] = [
    RenditionFitCase(
      name: "the Canvas size and rate", rendition: rendition(1_920, 1_080, 60),
      clockKeyFrameIntervalSeconds: 2, divisor: 1),
    RenditionFitCase(
      name: "half the Canvas rate", rendition: rendition(640, 360, 30),
      clockKeyFrameIntervalSeconds: 2, divisor: 2),
    RenditionFitCase(
      name: "larger than the Canvas", rendition: rendition(2_560, 1_440, 60),
      clockKeyFrameIntervalSeconds: 2, divisor: nil),
    RenditionFitCase(
      name: "a rate that does not divide the Canvas rate", rendition: rendition(1_280, 720, 25),
      clockKeyFrameIntervalSeconds: 2, divisor: nil),
    RenditionFitCase(
      name: "another key frame interval",
      rendition: rendition(1_280, 720, 60, keyFrameIntervalSeconds: 4),
      clockKeyFrameIntervalSeconds: 2, divisor: nil),
  ]
}
