// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import LDTXWebWidget

extension WebWidgetHost {
  /// A host for tests. Its frames may take up to 10 s instead of the default 500 ms: the first
  /// frames after a page loads can take longer than 500 ms on a busy CI runner, and only the
  /// tests of the timeout itself should fail when a frame is slow. Those set `frameTimeout`.
  static func forTesting(
    viewportSize: CGSize,
    audioOutput: (@Sendable (WebWidgetAudioEvent) -> Void)? = nil
  ) throws -> WebWidgetHost {
    let host = try WebWidgetHost(viewportSize: viewportSize, audioOutput: audioOutput)
    host.frameTimeout = .seconds(10)
    return host
  }
}
