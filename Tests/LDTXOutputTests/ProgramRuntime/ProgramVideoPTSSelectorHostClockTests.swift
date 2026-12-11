// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXProgramRuntime
import Testing

extension OutputTestSuite {
  @Suite
  struct ProgramVideoPTSSelectorHostClockIntegrationTestSuite {
    @Test("LUB-1059: No configured master uses the host clock")
    func noConfiguredMasterUsesTheHostClock() {
      var selector = ProgramVideoPTSSelector()

      guard
        case .advanced(let presentationTime) = selector.select(
          masterCameraID: nil,
          masterPresentationTime: nil
        )
      else {
        Issue.record("An unconfigured master must advance using the host clock")
        return
      }

      expectTrue(presentationTime.isNumeric)
    }
  }
}
