// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXMP4
import Testing

extension OutputTestSuite {
  @Suite
  struct H264VideoEncoderAdmissionUnitTestSuite {
    @Test(
      "LUB-1078: The backlog limit is one second of frames, and at least 8",
      arguments: [(60, 60), (30, 30), (24, 24), (4, 8)])
    func backlogLimitIsOneSecondOfFrames(frameRate: Int, limit: Int) {
      #expect(H264VideoEncoderAdmission(frameRate: frameRate).maximumFramesInFlight == limit)
    }

    @Test("LUB-1078: Stop the output when an encoder falls a second behind")
    func stopTheOutputWhenAnEncoderFallsBehind() {
      var admission = H264VideoEncoderAdmission(maximumFramesInFlight: 2)
      #expect(admission.admit() == .accepted)
      #expect(admission.admit() == .accepted)
      #expect(admission.admit() == .rejected(reportsFailure: true))
      #expect(admission.admit() == .rejected(reportsFailure: false))
      // The output is stopping: even with room again, frames are refused without a report.
      admission.complete(latency: .milliseconds(10))
      #expect(admission.admit() == .rejected(reportsFailure: false))
      #expect(admission.statistics.inFlight == 1)
      #expect(admission.hasExceededLimit)
    }

    @Test("LUB-1078: Report encoder statistics")
    func reportEncoderStatistics() {
      var admission = H264VideoEncoderAdmission(maximumFramesInFlight: 8)
      for _ in 0..<3 { _ = admission.admit() }
      admission.complete(latency: .milliseconds(10))
      admission.complete(latency: .milliseconds(30))
      admission.complete(latency: nil)
      _ = admission.admit()

      let first = admission.takeStatistics()
      #expect(first.encodedFrames == 2)
      #expect(first.inFlight == 1)
      #expect(first.maximumInFlight == 3)
      #expect(first.averageLatency == .milliseconds(20))
      #expect(first.maximumLatency == .milliseconds(30))
      let second = admission.takeStatistics()
      #expect(second == .init(inFlight: 1, maximumInFlight: 1))
    }
  }
}
