// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCorelibs
@testable import LDTXProgramRuntime
import Synchronization
import Testing

extension OutputTestSuite {
  @Suite
  struct WorkspaceProgramClockUnitTestSuite {
    @Test("LUB-1059: A tick requested during publication sees both new Canvases")
    func tickDuringProgramPublication() async throws {
      let capture = WorkspaceCaptureSessionCoordinator()
      let clock = WorkspaceProgramClock(
        captureSessionCoordinator: capture,
        configuration: .init(frameRate: 60, videoPTSMasterCameraID: nil), runsTimer: false)
      let landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      let portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      landscape.updateProgram(Self.configuration(width: 32, height: 18))
      portrait.updateProgram(Self.configuration(width: 18, height: 32))
      let wide = FrameLog()
      let tall = FrameLog()
      let first = landscape.subscribeFrames { wide.append($0) }
      let second = portrait.subscribeFrames { tall.append($0) }
      defer {
        first.cancel()
        second.cancel()
      }
      let requested = DispatchSemaphore(value: 0)
      let delivered = DispatchSemaphore(value: 0)
      let timing = WorkspaceProgramClockConfiguration(
        frameRate: 60, videoPTSMasterCameraID: nil, keyFrameIntervalSeconds: 3)
      let nextWide = Self.configuration(width: 64, height: 36)
      let nextTall = Self.configuration(width: 36, height: 64)
      await MainActor.run {
        clock.update(timing) {
          landscape.updateProgram(nextWide)
          DispatchQueue.global(qos: .userInitiated).async {
            requested.signal()
            clock.tickNow()
            delivered.signal()
          }
          expectEqual(requested.wait(timeout: .now() + 5), .success)
          // A concurrent tick cannot pass the halfway point of publication.
          expectEqual(delivered.wait(timeout: .now() + .milliseconds(50)), .timedOut)
          portrait.updateProgram(nextTall)
        }
      }
      try await waitUntil { wide.count == 1 && tall.count == 1 }
      let a = try require(wide.frames.first)
      let b = try require(tall.frames.first)
      expectEqual(a.clockTick, b.clockTick)
      expectEqual(a.clockTick?.keyFrameIntervalTicks, 180)
      expectEqual(CVPixelBufferGetWidth(a.pixelBuffer), 64)
      expectEqual(CVPixelBufferGetWidth(b.pixelBuffer), 36)
    }

    @Test("LUB-1059: Canvases on one Workspace clock render each tick with the same PTS")
    func canvasesOnOneClockRenderEachTickWithTheSamePTS() async throws {
      let capture = WorkspaceCaptureSessionCoordinator()
      let clock = WorkspaceProgramClock(
        captureSessionCoordinator: capture,
        configuration: WorkspaceProgramClockConfiguration(
          frameRate: 60, videoPTSMasterCameraID: nil),
        runsTimer: false)
      let landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      let portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
      landscape.updateProgram(Self.configuration(width: 32, height: 18))
      portrait.updateProgram(Self.configuration(width: 18, height: 32))
      let landscapeFrames = FrameLog()
      let portraitFrames = FrameLog()
      let landscapeSubscription = landscape.subscribeFrames(replayLatestFrame: false) {
        landscapeFrames.append($0)
      }
      let portraitSubscription = portrait.subscribeFrames(replayLatestFrame: false) {
        portraitFrames.append($0)
      }
      defer {
        landscapeSubscription.cancel()
        portraitSubscription.cancel()
      }

      for count in 1...4 {
        let tick = try require(clock.tickNow())
        expectEqual(tick.index, Int64(count - 1))
        try await waitUntil { landscapeFrames.count == count && portraitFrames.count == count }
      }

      let landscapeTicks = landscapeFrames.frames.map(\.clockTick)
      let portraitTicks = portraitFrames.frames.map(\.clockTick)
      expectEqual(landscapeTicks, portraitTicks)
      expectEqual(
        landscapeFrames.frames.map(\.presentationTime),
        portraitFrames.frames.map(\.presentationTime))
      expectEqual(landscapeTicks.compactMap { $0?.index }, [0, 1, 2, 3])
      expectTrue(landscapeFrames.frames.allSatisfy { $0.presentationTime?.isNumeric == true })
    }

    @Test(
      "LUB-1059: Workspace clock counts ticks per timeline and marks key frame ticks",
      arguments: [
        ClockTimelineCase(
          frameRate: 60, keyFrameIntervalSeconds: 2, tickCount: 241,
          expectedKeyFrameIndexes: [0, 120, 240]),
        ClockTimelineCase(
          frameRate: 30, keyFrameIntervalSeconds: 1, tickCount: 61,
          expectedKeyFrameIndexes: [0, 30, 60]),
      ])
    func workspaceClockCountsTicksPerTimelineAndMarksKeyFrameTicks(
      _ timelineCase: ClockTimelineCase
    ) throws {
      let clock = WorkspaceProgramClock(
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
        configuration: WorkspaceProgramClockConfiguration(
          frameRate: timelineCase.frameRate, videoPTSMasterCameraID: nil,
          keyFrameIntervalSeconds: timelineCase.keyFrameIntervalSeconds),
        runsTimer: false)

      let ticks = try (0..<timelineCase.tickCount).map { _ in try require(clock.tickNow()) }

      expectEqual(ticks.map(\.index), (0..<Int64(timelineCase.tickCount)).map { $0 })
      expectEqual(Set(ticks.map(\.timelineID)).count, 1)
      expectEqual(
        ticks.filter(\.isKeyFrameTick).map(\.index), timelineCase.expectedKeyFrameIndexes)
      expectTrue(ticks.allSatisfy { $0.frameRate == timelineCase.frameRate })
    }

    @Test(
      "LUB-1059: Workspace timing changes start a new clock timeline",
      arguments: ClockTimingChange.allCases)
    func workspaceTimingChangesStartANewClockTimeline(_ change: ClockTimingChange) throws {
      let clock = WorkspaceProgramClock(
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
        configuration: WorkspaceProgramClockConfiguration(
          frameRate: 60, videoPTSMasterCameraID: nil),
        runsTimer: false)
      _ = try require(clock.tickNow())
      let before = try require(clock.tickNow())

      switch change {
      case .frameRate:
        clock.update(WorkspaceProgramClockConfiguration(frameRate: 30, videoPTSMasterCameraID: nil))
      case .keyFrameInterval:
        clock.update(
          WorkspaceProgramClockConfiguration(
            frameRate: 60, videoPTSMasterCameraID: nil, keyFrameIntervalSeconds: 1))
      case .epochReset:
        clock.resetEpoch()
      case .unchanged:
        clock.update(WorkspaceProgramClockConfiguration(frameRate: 60, videoPTSMasterCameraID: nil))
      }
      let after = try require(clock.tickNow())

      if change == .unchanged {
        expectEqual(after.timelineID, before.timelineID)
        expectEqual(after.index, before.index + 1)
      } else {
        expectEqual(after.timelineID, before.timelineID + 1)
        expectEqual(after.index, 0)
        expectTrue(after.isKeyFrameTick)
      }
    }

    @Test(
      "LUB-1059: A slow renderer coalesces ticks but never skips a key frame tick",
      arguments: TickBacklogCase.all)
    func slowRendererCoalescesTicksButNeverSkipsAKeyFrameTick(_ backlogCase: TickBacklogCase) {
      var backlog = WorkspaceProgramClockTickBacklog()
      for tick in backlogCase.arrivals { backlog.append(tick) }

      var rendered: [WorkspaceProgramClockTick] = []
      while let entry = backlog.next() { rendered.append(entry.tick) }

      expectEqual(rendered, backlogCase.expectedRenders)
      expectTrue(backlog.isEmpty)
    }

    @Test("LUB-1058: The backlog reports each tick it coalesces away")
    func backlogReportsCoalescedTicks() {
      var backlog = WorkspaceProgramClockTickBacklog()
      expectTrue(!backlog.append(TickBacklogCase.tick(1)))
      expectTrue(backlog.append(TickBacklogCase.tick(2)))
      _ = backlog.next()
      expectTrue(!backlog.append(TickBacklogCase.tick(3, key: true)))
      expectTrue(!backlog.append(TickBacklogCase.tick(4)))
      expectTrue(backlog.append(TickBacklogCase.tick(5)))
    }

    @Test("LUB-1058: For an output the backlog keeps every tick up to its limit, in order")
    func backlogKeepsEveryTickUpToLimit() {
      var backlog = WorkspaceProgramClockTickBacklog()
      for index in 1...3 {
        expectTrue(!backlog.append(TickBacklogCase.tick(Int64(index)), keepingEveryTickUpTo: 3))
      }
      expectTrue(backlog.append(TickBacklogCase.tick(4), keepingEveryTickUpTo: 3))
      var rendered: [Int64] = []
      while let entry = backlog.next() { rendered.append(entry.tick.index) }
      expectEqual(rendered, [1, 2, 4])
      expectTrue(backlog.isEmpty)
    }

    @Test("LUB-1058: A pending preview key frame leaves the whole output lag allowance available")
    func previewKeyFrameBeforeOutput() {
      var backlog = WorkspaceProgramClockTickBacklog()
      backlog.append(TickBacklogCase.tick(0, key: true))
      backlog.append(TickBacklogCase.tick(1))
      backlog.beginOutput()
      for index in 2...4 {
        expectTrue(!backlog.append(TickBacklogCase.tick(Int64(index)), keepingEveryTickUpTo: 3))
      }
      expectTrue(backlog.append(TickBacklogCase.tick(5), keepingEveryTickUpTo: 3))
      var ticks: [Int64] = []
      while let entry = backlog.next() { ticks.append(entry.tick.index) }
      expectEqual(ticks, [0, 2, 3, 5])
      expectTrue(backlog.isEmpty)

      backlog.append(TickBacklogCase.tick(6, key: true))
      backlog.beginOutput()
      backlog.append(TickBacklogCase.tick(0, timeline: 2, key: true), keepingEveryTickUpTo: 3)
      expectEqual(backlog.next()?.tick.timelineID, 2)
      expectTrue(backlog.isEmpty)
    }

    @Test("LUB-1058: The allowed output lag is half a second of frames, and at least two")
    func outputLagCoversHalfASecond() {
      expectEqual(ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 60), 30)
      expectEqual(ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 30), 15)
      expectEqual(ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 1), 2)
    }

    private static func configuration(width: Int, height: Int) -> ProgramRuntimeConfiguration {
      ProgramRuntimeConfiguration(
        composite: CompositeProgramDefinition(),
        audioChannels: [],
        canvasWidth: width,
        canvasHeight: height,
        outputWidth: width,
        outputHeight: height,
        frameRate: 60,
        timeSeconds: 0,
        videoPTSMasterCameraID: nil,
        cameraIDsByInputKey: [:],
        cameraInputColorOverrides: [:],
        backgroundRemovalInputKeys: []
      )
    }

    private func waitUntil(
      timeout: Duration = .seconds(5), _ condition: () -> Bool
    ) async throws {
      let deadline = ContinuousClock.now + timeout
      while !condition() {
        guard ContinuousClock.now < deadline else {
          Issue.record("Timed out waiting for rendered frames")
          return
        }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
  }

  struct ClockTimelineCase: Sendable, CustomTestStringConvertible {
    var frameRate: Int
    var keyFrameIntervalSeconds: Int
    var tickCount: Int
    var expectedKeyFrameIndexes: [Int64]

    var testDescription: String { "\(frameRate) fps, \(keyFrameIntervalSeconds) s" }
  }

  enum ClockTimingChange: CaseIterable, Sendable {
    case frameRate, keyFrameInterval, epochReset, unchanged
  }

  struct TickBacklogCase: Sendable, CustomTestStringConvertible {
    var name: String
    var arrivals: [WorkspaceProgramClockTick]
    var expectedRenders: [WorkspaceProgramClockTick]

    var testDescription: String { name }

    static func tick(_ index: Int64, timeline: UInt64 = 1, key: Bool = false)
      -> WorkspaceProgramClockTick
    {
      WorkspaceProgramClockTick(
        timelineID: timeline, index: index,
        presentationTime: CMTime(value: index, timescale: 60),
        uptimeSeconds: Double(index) / 60, frameRate: 60, isKeyFrameTick: key)
    }

    static let all: [TickBacklogCase] = [
      TickBacklogCase(
        name: "ordinary ticks coalesce to the latest",
        arrivals: [tick(1), tick(2), tick(3)],
        expectedRenders: [tick(3)]),
      TickBacklogCase(
        name: "a skipped key frame tick renders before the latest",
        arrivals: [tick(119), tick(120, key: true), tick(121), tick(122)],
        expectedRenders: [tick(120, key: true), tick(122)]),
      TickBacklogCase(
        name: "a latest key frame tick renders once",
        arrivals: [tick(119), tick(120, key: true)],
        expectedRenders: [tick(120, key: true)]),
      TickBacklogCase(
        name: "a key frame tick of an ended timeline is dropped",
        arrivals: [tick(120, key: true), tick(0, timeline: 2), tick(1, timeline: 2)],
        expectedRenders: [tick(1, timeline: 2)]),
      TickBacklogCase(
        name: "a new timeline's key frame tick replaces an ended timeline's",
        arrivals: [tick(120, key: true), tick(0, timeline: 2, key: true), tick(1, timeline: 2)],
        expectedRenders: [tick(0, timeline: 2, key: true), tick(1, timeline: 2)]),
    ]
  }
}

private final class FrameLog: Sendable {
  private let storage = Mutex<[ProgramFrame]>([])

  func append(_ frame: ProgramFrame) { storage.withLock { $0.append(frame) } }
  var frames: [ProgramFrame] { storage.withLock { $0 } }
  var count: Int { storage.withLock { $0.count } }
}
