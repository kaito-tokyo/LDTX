// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Dispatch
import Foundation

/// The thread that owns the Stream Deck connection, and a bounded wait for its end.
struct StreamDeckThread: Sendable {
  private let completion = DispatchGroup()

  func start(_ body: @escaping @Sendable () -> Void) {
    completion.enter()
    Thread.detachNewThread { [completion] in
      defer { completion.leave() }
      body()
    }
  }

  /// Whether the thread has ended within the limit. It keeps running when it has not.
  func wait(atMost limit: DispatchTimeInterval) -> Bool {
    completion.wait(timeout: .now() + limit) == .success
  }
}

/// Restores the logo of one connected device. A device that does not answer blocks each attempt for
/// seconds, so after a failure there is no other attempt until the device connects again.
struct StreamDeckLogoRestoration {
  private var hasFailed = false

  mutating func attempt(_ restore: () -> Bool) {
    guard !hasFailed else { return }
    hasFailed = !restore()
  }
}
