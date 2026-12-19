// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Serializes process-wide AVAssetWriter lifecycle transitions.
///
/// MediaToolbox can crash when one fragmented writer starts while another is
/// entering finish or cancellation. The lock intentionally spans the
/// asynchronous finish operation, not just the call to `finishWriting`.
///
/// Every writer in the process, the main recording's in LDTXMP4 as well as the audio side
/// streams' here, must pass this one gate; this dynamic library holds its only semaphore.
public enum AVAssetWriterLifecycleGate {
  private static let semaphore = DispatchSemaphore(value: 1)
  private static let queue = DispatchQueue(
    label: "tokyo.kaito.ldtx.asset-writer-lifecycle", qos: .userInitiated)

  public static func start(_ operation: () throws -> Void) rethrows {
    semaphore.wait()
    defer { semaphore.signal() }
    try operation()
  }

  public static func finish(
    _ operation: @escaping @Sendable () async -> Void,
    completion: @escaping @Sendable () -> Void
  ) {
    queue.async {
      semaphore.wait()
      Task {
        await operation()
        semaphore.signal()
        completion()
      }
    }
  }

  public static func cancel(_ operation: () -> Void) {
    semaphore.wait()
    defer { semaphore.signal() }
    operation()
  }
}
