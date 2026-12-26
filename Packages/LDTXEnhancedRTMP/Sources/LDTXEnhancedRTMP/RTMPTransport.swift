// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The byte stream under an RTMP session. ``RTMPPublisher`` reports any error a transport
/// throws as ``RTMPPublisherError/connectionFailed``.
public protocol RTMPTransport: Sendable {
  /// Opens the byte stream, inside TLS when `usesTLS` is true and as plain TCP otherwise.
  func connect(host: String, port: UInt16, usesTLS: Bool) async throws
  func send(_ data: Data) async throws
  /// Returns between `minimum` and `maximum` bytes, or throws when the connection ends.
  func receive(minimum: Int, maximum: Int) async throws -> Data
  func close() async
}
