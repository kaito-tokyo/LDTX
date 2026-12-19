// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Sends one HTTP request; `URLSession` conforms, and tests substitute a fake.
///
/// Every LDTX HTTP client takes one, so they share the same seam for tests. Callers set the
/// request's own `timeoutInterval`; the shared session's default of 60 seconds is never relied on.
public protocol HTTPSession: Sendable {
  func data(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
  )
}

extension HTTPSession {
  /// Sends `request` for callers that are already asynchronous.
  public func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
    try await withCheckedThrowingContinuation { continuation in
      data(for: request) { continuation.resume(with: $0) }
    }
  }
}

extension URLSession: HTTPSession {
  public func data(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
  ) {
    dataTask(with: request) { data, response, error in
      if let error {
        completionHandler(.failure(error))
        return
      }
      guard let data, let response else {
        completionHandler(.failure(URLError(.badServerResponse)))
        return
      }
      completionHandler(.success((data, response)))
    }.resume()
  }
}
