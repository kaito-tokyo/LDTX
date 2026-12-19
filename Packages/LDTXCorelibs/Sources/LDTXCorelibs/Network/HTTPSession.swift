// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Only the macOS HTTP clients use this seam. Linux builds of Corelibs carry no network client,
// and swift-corelibs-foundation keeps URLSession in FoundationNetworking, so they leave it out.
#if !os(Linux)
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
#endif
