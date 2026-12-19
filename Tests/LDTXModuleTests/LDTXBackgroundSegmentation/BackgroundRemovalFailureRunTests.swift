// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXBackgroundSegmentation
import Testing

@Suite(.tags(.easy))
struct BackgroundRemovalFailureRunUnitTestSuite {
  @Test("LUB-1010: A repeating background removal failure is logged once per run")
  func repeatingFailureIsLoggedOncePerRun() {
    var run = BackgroundRemovalFailureRun()
    var logged = 0

    for _ in 0..<3 { run.fail { logged += 1 } }
    run.succeed()
    run.fail { logged += 1 }

    expectEqual(logged, 2)
  }
}
