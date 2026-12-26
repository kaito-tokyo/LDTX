// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Metal

/// A committed command buffer that ended in an error.
struct CommandBufferFailure: Error {
  let underlyingError: (any Error)?

  /// Whether the same work may succeed when submitted again.
  ///
  /// When any process hangs the GPU, the system resets it and discards the command buffers of
  /// every other process. Metal has no public code for such a victim and reports
  /// `MTLCommandBufferError.internal`, which also covers other internal errors. The remaining
  /// codes, such as a timeout or a page fault, blame the submitted work itself.
  var mayBeInterruption: Bool {
    (underlyingError as? MTLCommandBufferError)?.code == .internal
  }
}

/// Submits GPU work again after an interruption that the work did not cause.
enum InterruptedCommandBufferRetry {
  /// The first submission and two more. A GPU that keeps failing fails the render.
  static let maximumAttempts = 3

  /// Runs `attempt`, which submits a new command buffer each time, and returns how many attempts
  /// it took. Errors other than an interruption are thrown at once.
  static func run(_ attempt: () throws -> Void) throws -> Int {
    var attempts = 1
    while true {
      do {
        try attempt()
        return attempts
      } catch let failure as CommandBufferFailure
        where failure.mayBeInterruption && attempts < maximumAttempts
      {
        attempts += 1
      }
    }
  }
}
