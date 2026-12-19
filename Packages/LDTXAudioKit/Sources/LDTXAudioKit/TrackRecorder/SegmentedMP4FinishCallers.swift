// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The callers of a segmented writer, in LDTXMP4 or here,'s `finish`. The first call finishes the writer; a later
/// call gets the same result, waiting for it while the first is still running, instead of
/// success. Not thread-safe: a writer uses it only on its serial queue.
public struct SegmentedMP4FinishCallers: Sendable {
  public typealias Handler = @Sendable (Result<Void, any Error>) -> Void

  private var result: Result<Void, any Error>?
  private var waiting: [Handler] = []

  public init() {}

  /// Answers a finish after the first, at once or when the first completes.
  public mutating func join(_ handler: @escaping Handler) {
    if let result { handler(result) } else { waiting.append(handler) }
  }

  /// Records the first finish's result and answers every caller that joined it.
  public mutating func complete(_ result: Result<Void, any Error>) {
    guard self.result == nil else { return }
    self.result = result
    let waiting = waiting
    self.waiting = []
    for handler in waiting { handler(result) }
  }
}
