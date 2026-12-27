// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Dispatch
@testable import LDTXWorkspaceAppletController
import Testing

@Suite(.tags(.easy)) struct StreamDeckWorkerUnitTestSuite {
  @Test("LUB-1063: The wait ends while the device does not answer")
  func waitEndsWhileTheDeviceDoesNotAnswer() {
    let thread = StreamDeckThread()
    let answer = DispatchSemaphore(value: 0)
    thread.start { answer.wait() }
    expectTrue(!thread.wait(atMost: .milliseconds(10)))
    answer.signal()
    expectTrue(thread.wait(atMost: .seconds(30)))
  }

  @Test("LUB-1063: The logo is not tried again after a failure")
  func logoIsNotTriedAgainAfterAFailure() {
    var logo = StreamDeckLogoRestoration()
    var attempts = 0
    func restore(_ result: Bool) {
      logo.attempt {
        attempts += 1
        return result
      }
    }
    restore(true)
    restore(true)
    expectEqual(attempts, 2)
    restore(false)
    restore(true)
    expectEqual(attempts, 3)
  }
}
