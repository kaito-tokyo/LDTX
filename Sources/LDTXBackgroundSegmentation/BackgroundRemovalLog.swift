// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import OSLog

/// Failures of background removal. A camera layer whose removal fails is omitted from the
/// Program rather than shown with its background, so each failure is logged with its cause.
let backgroundRemovalLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "BackgroundRemoval")

/// Logs the first failure of a run of failures and nothing more until a success ends the run,
/// so a failure that repeats on every frame is logged once.
struct BackgroundRemovalFailureRun {
  private var isFailing = false

  mutating func fail(_ log: () -> Void) {
    guard !isFailing else { return }
    isFailing = true
    log()
  }

  mutating func succeed() { isFailing = false }
}
