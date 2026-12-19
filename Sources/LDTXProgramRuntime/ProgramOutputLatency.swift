// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How far an output may fall behind real time while it publishes. Every queue between the
/// Program and a destination fails the output, with an error of its own, once its oldest
/// pending media is older than this. It is a single figure on purpose, not a setting to tune:
/// an output that cannot keep up stops instead of piling up latency.
///
/// Media produced while a connection is being made or remade is discarded, not queued, so the
/// budget only ever measures a working connection; see `LDTXYouTubeRTMPS/docs/youtube-rtmps.md`.
public enum ProgramOutputLatency {
  public static let budget = Duration.seconds(2)
}

public enum ProgramOutputLatencyError: Error, LocalizedError, Equatable {
  /// The destination took media more slowly than the Program produced it.
  case fellBehind

  public var errorDescription: String? {
    switch self {
    case .fellBehind:
      "The output fell more than two seconds behind the Program and was stopped."
    }
  }
}

/// The serial chain that hands one output service its media in order. It fails the output with
/// ``ProgramOutputLatencyError/fellBehind`` once its oldest pending operation has waited
/// ``ProgramOutputLatency/budget``.
// @unchecked Sendable: `tail`, `acceptsMedia`, `pendingInstants` and `pendingHead` are read and
// written only inside `lock`, and the other members are immutable `let`s.
final class ProgramOutputMediaChain<Target: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private let target: Target
  private let budget: Duration
  private let now: @Sendable () -> ContinuousClock.Instant
  private let failure: @Sendable (Target, any Error) async -> Void
  private var tail: Task<Void, Never>?
  private var acceptsMedia = true
  /// When each pending operation was enqueued, oldest at `pendingHead`.
  private var pendingInstants: [ContinuousClock.Instant] = []
  private var pendingHead = 0

  /// `failure` reports an error to `target` at once, beside the operations still running.
  init(
    target: Target,
    budget: Duration = ProgramOutputLatency.budget,
    now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
    failure: @escaping @Sendable (Target, any Error) async -> Void
  ) {
    self.target = target
    self.budget = budget
    self.now = now
    self.failure = failure
  }

  func enqueue(_ operation: @escaping @Sendable (Target) async -> Void) {
    let now = now()
    lock.withLock {
      guard acceptsMedia else { return }
      if pendingHead < pendingInstants.count,
        pendingInstants[pendingHead].duration(to: now) >= budget
      {
        acceptsMedia = false
        let target = target
        let failure = failure
        Task { await failure(target, ProgramOutputLatencyError.fellBehind) }
        return
      }
      pendingInstants.append(now)
      append { target in
        await operation(target)
        self.lock.withLock { self.completePending() }
      }
    }
  }

  /// Stops taking media and reports `error` after the media already accepted.
  func fail(_ error: any Error) {
    lock.withLock {
      guard acceptsMedia else { return }
      acceptsMedia = false
      let failure = failure
      append { await failure($0, error) }
    }
  }

  /// Stops taking media and runs `operation` after the media already accepted.
  func finish(_ operation: @escaping @Sendable (Target) async -> Void) async {
    let task = lock.withLock {
      acceptsMedia = false
      return append(operation)
    }
    await task.value
  }

  @discardableResult
  private func append(_ operation: @escaping @Sendable (Target) async -> Void) -> Task<Void, Never>
  {
    let preceding = tail
    let target = target
    let task = Task {
      await preceding?.value
      await operation(target)
    }
    tail = task
    return task
  }

  private func completePending() {
    pendingHead += 1
    if pendingHead == pendingInstants.count {
      pendingInstants.removeAll(keepingCapacity: true)
      pendingHead = 0
    } else if pendingHead >= 1_024, pendingHead * 2 >= pendingInstants.count {
      pendingInstants.removeFirst(pendingHead)
      pendingHead = 0
    }
  }
}
