// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXProgramRuntime
import Synchronization
import Testing

extension OutputTestSuite {
  @Suite
  struct ProgramOutputMediaChainTests {
    @Test("LUB-1067: An output that falls behind the latency budget fails")
    func outputThatFallsBehindTheLatencyBudgetFails() async throws {
      let clock = Mutex(ContinuousClock.now)
      let failures = Mutex<[ProgramOutputLatencyError]>([])
      let ran = Mutex(0)
      let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
      let chain = ProgramOutputMediaChain(
        target: 0, now: { clock.withLock { $0 } },
        failure: { _, error in
          if let error = error as? ProgramOutputLatencyError {
            failures.withLock { $0.append(error) }
          }
        })

      chain.enqueue { _ in
        ran.withLock { $0 += 1 }
        for await _ in release { break }
      }
      chain.enqueue { _ in ran.withLock { $0 += 1 } }
      clock.withLock { $0 += ProgramOutputLatency.budget - .milliseconds(1) }
      chain.enqueue { _ in ran.withLock { $0 += 1 } }
      #expect(failures.withLock { $0 }.isEmpty)
      clock.withLock { $0 += .milliseconds(1) }
      chain.enqueue { _ in ran.withLock { $0 += 1 } }
      for _ in 0..<200 where failures.withLock({ $0 }).isEmpty {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(failures.withLock { $0 } == [.fellBehind])

      releaseContinuation.yield()
      await chain.finish { _ in }
      // The media accepted before the failure still runs; nothing after it does.
      #expect(ran.withLock { $0 } == 3)
    }

    @Test("LUB-1067: The latency budget is two seconds")
    func latencyBudgetIsTwoSeconds() {
      #expect(ProgramOutputLatency.budget == .seconds(2))
      #expect(ProgramOutputMediaChannelLimits().maximumPendingDuration == .seconds(2))
    }
  }
}
