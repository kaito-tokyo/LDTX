// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
@testable import LDTXProgramRuntime
import Testing

extension OutputTestSuite {
  @Suite
  struct ProgramOutputVideoTimelineUnitTestSuite {
    @Test("LUB-1059: Held frame owns a copy independent from renderer buffer reuse")
    func heldFrameOwnsACopyIndependentFromRendererBufferReuse() throws {
      let source = try makeNV12PixelBuffer()
      fillFirstLumaByte(of: source, with: 17)
      let heldFrame = ProgramOutputHeldVideoFrame()

      heldFrame.update(from: source)
      fillFirstLumaByte(of: source, with: 99)

      let copy = try require(heldFrame.pixelBuffer)
      expectTrue(copy !== source)
      expectEqual(firstLumaByte(of: copy), 17)
    }

    @Test("LUB-1059: Missing source PTS advances at nominal frame rate")
    func missingSourcePTSAdvancesAtNominalFrameRate() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 30)
      let pipelineID = UUID()

      let first = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID,
        initialFallback: .zero
      )
      let second = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID
      )

      expectEqual(first, .zero)
      expectEqual(second, CMTime(value: 1, timescale: 30))
    }

    @Test("LUB-1059: Missing source PTS preserves skipped frame cadence")
    func missingSourcePTSPreservesSkippedFrameCadence() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 30)
      let pipelineID = UUID()

      _ = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID,
        frameID: 10,
        initialFallback: .zero
      )
      let coalesced = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID,
        frameID: 14
      )

      expectEqual(coalesced, CMTime(value: 4, timescale: 30))
    }

    @Test("LUB-1059: Missing source PTS advances by Workspace clock ticks, not frame IDs")
    func missingSourcePTSAdvancesByWorkspaceClockTicks() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 30)
      let pipelineID = UUID()
      func tick(_ index: Int64) -> WorkspaceProgramClockTick {
        WorkspaceProgramClockTick(
          timelineID: 1, index: index, presentationTime: nil, uptimeSeconds: 0, frameRate: 30,
          isKeyFrameTick: false)
      }

      _ = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID,
        frameID: 10,
        clockTick: tick(40),
        initialFallback: .zero
      )
      let coalesced = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: pipelineID,
        frameID: 11,
        clockTick: tick(43)
      )

      expectEqual(coalesced, CMTime(value: 3, timescale: 30))
    }

    @Test("LUB-1059: New pipeline does not use previous frame ID sequence")
    func newPipelineDoesNotUsePreviousFrameIDSequence() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 30)

      _ = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: UUID(),
        frameID: 10,
        initialFallback: .zero
      )
      let switched = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: UUID(),
        frameID: 10_000
      )

      expectEqual(switched, CMTime(value: 1, timescale: 30))
    }

    @Test("LUB-1059: New pipeline is rebased without continuing capture PTS")
    func newPipelineIsRebasedWithoutContinuingCapturePTS() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 30)
      let firstPipelineID = UUID()
      let secondPipelineID = UUID()

      let first = timeline.presentationTime(
        sourcePresentationTime: CMTime(value: 300, timescale: 30),
        pipelineID: firstPipelineID
      )
      let held = timeline.presentationTime(
        sourcePresentationTime: nil,
        pipelineID: firstPipelineID
      )
      let restarted = timeline.presentationTime(
        sourcePresentationTime: CMTime(value: 1, timescale: 30),
        pipelineID: secondPipelineID
      )

      expectEqual(first, CMTime(value: 300, timescale: 30))
      expectEqual(held, CMTime(value: 301, timescale: 30))
      expectEqual(restarted, CMTime(value: 302, timescale: 30))
    }

    @Test("LUB-1059: Repeated source PTS uses frame hold cadence")
    func repeatedSourcePTSUsesFrameHoldCadence() {
      var timeline = ProgramOutputVideoTimeline(frameRate: 60)
      let pipelineID = UUID()
      let sourcePTS = CMTime(value: 42, timescale: 60)

      _ = timeline.presentationTime(
        sourcePresentationTime: sourcePTS,
        pipelineID: pipelineID
      )
      let repeated = timeline.presentationTime(
        sourcePresentationTime: sourcePTS,
        pipelineID: pipelineID
      )

      expectEqual(repeated, CMTime(value: 43, timescale: 60))
    }

    private func makeNV12PixelBuffer() throws -> CVPixelBuffer {
      var pixelBuffer: CVPixelBuffer?
      let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        16,
        16,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
        &pixelBuffer)
      expectEqual(status, kCVReturnSuccess)
      return try require(pixelBuffer)
    }

    private func fillFirstLumaByte(of pixelBuffer: CVPixelBuffer, with value: UInt8) {
      CVPixelBufferLockBaseAddress(pixelBuffer, [])
      defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
      CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.storeBytes(of: value, as: UInt8.self)
    }

    private func firstLumaByte(of pixelBuffer: CVPixelBuffer) -> UInt8? {
      CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
      return CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.load(as: UInt8.self)
    }
  }
}
