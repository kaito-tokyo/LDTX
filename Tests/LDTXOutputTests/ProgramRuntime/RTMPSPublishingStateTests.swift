// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXProgramRuntime
import Testing

extension OutputTestSuite {
  @Suite
  struct RTMPSPublishingStateUnitTestSuite {
    private struct Stopped: Error {}
    private struct Failed: Error {}

    @Test("LUB-1026.6: Publishing state resumes waiters once and keeps the first failure")
    func publishingStateResumesWaitersOnce() async throws {
      var state = RTMPSPublishingState()
      expectTrue(try !state.checkPublishing(stopped: Stopped()))
      expectTrue(state.publish())
      expectTrue(try state.checkPublishing(stopped: Stopped()))

      expectTrue(state.fail(Failed()))
      expectTrue(!state.fail(Stopped()))
      expectTrue(state.failure is Failed)
      expectTrue(!state.canAcceptMedia)

      var unpublished = RTMPSPublishingState()
      expectTrue(unpublished.finish(stopped: Stopped()))
      expectTrue(!unpublished.finish(stopped: Stopped()))
      expectTrue(!unpublished.publish())
      #expect(throws: Stopped.self) { try unpublished.checkPublishing(stopped: Stopped()) }
    }
  }
}
