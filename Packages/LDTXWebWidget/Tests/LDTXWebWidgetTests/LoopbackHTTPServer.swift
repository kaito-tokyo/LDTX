// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Network
import Synchronization

/// An HTTP/1.1 server on the loopback that answers one request per connection.
///
/// - `/text` answers `ok` with an `X-Widget` header and a cookie.
/// - `/echo` answers with the request's body and content type.
/// - `/redirect` redirects to another host.
/// - `/missing` answers 404.
/// - `/slow` answers after a second.
final class LoopbackHTTPServer: Sendable {
  struct Request: Sendable {
    var method: String
    var path: String
    /// Header values by lowercased name.
    var headers: [String: String]
    var body: Data
  }

  /// Where connections record their requests.
  final class Log: Sendable {
    let requests = Mutex<[Request]>([])
  }

  let port: Int
  private let listener: NWListener
  private let log: Log

  /// The requests that arrived, in order.
  var requests: [Request] { log.requests.withLock { $0 } }

  init() async throws {
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    let listener = try NWListener(using: parameters, on: .any)
    let queue = DispatchQueue(label: "LoopbackHTTPServer")
    let log = Log()
    listener.newConnectionHandler = { connection in
      connection.start(queue: queue)
      Self.receive(connection, buffer: Data(), log: log, queue: queue)
    }
    let started = Once()
    port = try await withCheckedThrowingContinuation { continuation in
      listener.stateUpdateHandler = { state in
        let result: Result<Int, any Error>
        switch state {
        case .ready: result = .success(Int(listener.port?.rawValue ?? 0))
        case .failed(let error): result = .failure(error)
        default: return
        }
        if started.claim() { continuation.resume(with: result) }
      }
      listener.start(queue: queue)
    }
    self.listener = listener
    self.log = log
  }

  deinit {
    listener.cancel()
  }

  private static func receive(
    _ connection: NWConnection, buffer: Data, log: Log, queue: DispatchQueue
  ) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
      data, _, isComplete, error in
      var buffer = buffer
      if let data { buffer.append(data) }
      if let request = parse(buffer) {
        log.requests.withLock { $0.append(request) }
        respond(to: request, on: connection, queue: queue)
      } else if isComplete || error != nil {
        connection.cancel()
      } else {
        receive(connection, buffer: buffer, log: log, queue: queue)
      }
    }
  }

  /// The request in `buffer`, or nil until all of it has arrived.
  private static func parse(_ buffer: Data) -> Request? {
    guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)),
      let head = String(data: buffer[..<end.lowerBound], encoding: .utf8)
    else { return nil }
    var lines = head.components(separatedBy: "\r\n")
    let requestLine = lines.removeFirst().split(separator: " ")
    guard requestLine.count >= 2 else { return nil }
    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
        .trimmingCharacters(in: .whitespaces)
    }
    let length = Int(headers["content-length"] ?? "0") ?? 0
    let body = buffer[end.upperBound...]
    guard body.count >= length else { return nil }
    return Request(
      method: String(requestLine[0]), path: String(requestLine[1]), headers: headers,
      body: Data(body.prefix(length)))
  }

  private static func respond(
    to request: Request, on connection: NWConnection, queue: DispatchQueue
  ) {
    let send: @Sendable (String, [(String, String)], Data) -> Void = { status, headers, body in
      var head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
      for (name, value) in headers { head += "\(name): \(value)\r\n" }
      connection.send(
        content: Data((head + "\r\n").utf8) + body,
        completion: .contentProcessed { _ in connection.cancel() })
    }
    switch request.path {
    case "/text":
      send(
        "200 OK", [("Content-Type", "text/plain"), ("X-Widget", "yes"), ("Set-Cookie", "a=b")],
        Data("ok".utf8))
    case "/echo":
      send(
        "200 OK", [("Content-Type", request.headers["content-type"] ?? "application/octet-stream")],
        request.body)
    case "/redirect":
      send("302 Found", [("Location", "http://example.invalid/")], Data())
    case "/slow":
      queue.asyncAfter(deadline: .now() + 1) { send("200 OK", [], Data("late".utf8)) }
    default:
      send("404 Not Found", [("Content-Type", "text/plain")], Data("nope".utf8))
    }
  }
}

/// True for the first caller of `claim()` only.
private final class Once: Sendable {
  private let claimed = Mutex(false)

  func claim() -> Bool {
    claimed.withLock { claimed in
      defer { claimed = true }
      return !claimed
    }
  }
}
