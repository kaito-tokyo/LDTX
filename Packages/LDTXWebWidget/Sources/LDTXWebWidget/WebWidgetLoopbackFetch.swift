// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

public import Foundation
import OSLog
import Synchronization
import WebKit

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "WebWidget")

/// Which loopback ports a web widget's `fetch` may reach through LDTX.
///
/// WebKit blocks `http://localhost` from an `https` page as mixed content, so widgets could not
/// reach local tools such as a speech engine. `loopback-fetch.js` sends those requests to LDTX
/// instead, and this policy decides natively whether each one goes.
public enum WebWidgetLoopbackPolicy: Sendable, Equatable {
  /// No loopback request goes.
  case deny
  /// Only requests to these ports go.
  case ports(Set<Int>)
  /// Every loopback port is reachable.
  case allowAll

  public func allows(port: Int) -> Bool {
    switch self {
    case .deny: false
    case .ports(let ports): ports.contains(port)
    case .allowAll: true
    }
  }
}

/// Why a loopback request was refused. The page sees the description in its `TypeError`.
public enum WebWidgetLoopbackFetchError: Error, Equatable, CustomStringConvertible {
  case malformedRequest
  case notHTTP
  case userInfo
  case notLoopback
  case portNotAllowed(Int)
  case requestTooLarge
  case responseTooLarge
  case redirect(Int)

  public var description: String {
    switch self {
    case .malformedRequest: "malformed request"
    case .notHTTP: "only http is relayed"
    case .userInfo: "URLs with user info are not relayed"
    case .notLoopback: "only loopback hosts are relayed"
    case .portNotAllowed(let port): "port \(port) is not allowed"
    case .requestTooLarge: "request body is too large"
    case .responseTooLarge: "response body is too large"
    case .redirect(let status): "redirect \(status) is not followed"
    }
  }
}

/// Turns the page's requests into native requests to the loopback.
public enum WebWidgetLoopbackFetch {
  /// The largest request or response body that is relayed.
  public static let maximumBodyBytes = 16 << 20
  /// How long a relayed request may wait for data before it fails.
  public static let timeout: TimeInterval = 30

  /// Request headers that LDTX sets itself or never forwards.
  static let droppedRequestHeaders: Set<String> = [
    "host", "origin", "referer", "cookie", "content-length", "connection", "transfer-encoding",
  ]
  /// Response headers the page never sees.
  static let droppedResponseHeaders: Set<String> = ["set-cookie", "set-cookie2"]

  /// Whether `host`, as `URLComponents` gives it, names the loopback.
  static func isLoopback(host: String) -> Bool {
    let host = host.lowercased()
    return host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1"
      || host == "::1" || host == "[::1]"
  }

  /// Builds the native request for a message from `loopback-fetch.js`, or throws why it may not
  /// go. The page's own check is only routing: everything is decided here.
  public static func request(for message: Any, policy: WebWidgetLoopbackPolicy) throws
    -> URLRequest
  {
    guard let message = message as? [String: Any],
      let urlString = message["url"] as? String,
      var components = URLComponents(string: urlString),
      let method = message["method"] as? String, !method.isEmpty
    else { throw WebWidgetLoopbackFetchError.malformedRequest }
    guard components.scheme?.lowercased() == "http" else {
      throw WebWidgetLoopbackFetchError.notHTTP
    }
    guard components.user == nil, components.password == nil else {
      throw WebWidgetLoopbackFetchError.userInfo
    }
    guard let host = components.host, isLoopback(host: host) else {
      throw WebWidgetLoopbackFetchError.notLoopback
    }
    let port = components.port ?? 80
    guard policy.allows(port: port) else { throw WebWidgetLoopbackFetchError.portNotAllowed(port) }
    // A *.localhost name never goes to DNS.
    if host.lowercased().hasSuffix(".localhost") { components.host = "localhost" }
    guard let url = components.url else { throw WebWidgetLoopbackFetchError.malformedRequest }

    var request = URLRequest(url: url, timeoutInterval: timeout)
    request.httpMethod = method
    request.httpShouldHandleCookies = false
    for pair in message["headers"] as? [[String]] ?? [] where pair.count == 2 {
      guard !droppedRequestHeaders.contains(pair[0].lowercased()) else { continue }
      request.addValue(pair[1], forHTTPHeaderField: pair[0])
    }
    if let encoded = message["body"] as? String {
      guard encoded.utf8.count <= (maximumBodyBytes + 2) / 3 * 4 else {
        throw WebWidgetLoopbackFetchError.requestTooLarge
      }
      guard let body = Data(base64Encoded: encoded) else {
        throw WebWidgetLoopbackFetchError.malformedRequest
      }
      request.httpBody = body
    }
    return request
  }

  /// The reply `loopback-fetch.js` turns into a `Response`.
  static func reply(response: HTTPURLResponse, body: Data) -> [String: Any] {
    var headers: [[String]] = []
    for (name, value) in response.allHeaderFields {
      let name = "\(name)"
      guard !droppedResponseHeaders.contains(name.lowercased()) else { continue }
      headers.append([name, "\(value)"])
    }
    return ["status": response.statusCode, "headers": headers, "body": body.base64EncodedString()]
  }
}

/// Receives `loopback-fetch.js`'s messages in the page world and sends the requests natively,
/// without the page's cookies, and never following a redirect.
@MainActor
final class WebWidgetLoopbackFetchRelay: NSObject, WKScriptMessageHandlerWithReply {
  /// Denies until the runtime sets the saved policy, so a host nobody configured is closed.
  var policy: WebWidgetLoopbackPolicy = .deny

  private let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.connectionProxyDictionary = [:]
    return URLSession(configuration: configuration)
  }()

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
    replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
  ) {
    let request: URLRequest
    do {
      request = try WebWidgetLoopbackFetch.request(for: message.body, policy: policy)
    } catch {
      logger.info(
        "Web widget loopback fetch refused: \(String(describing: error), privacy: .public)")
      replyHandler(nil, String(describing: error))
      return
    }
    let method = request.httpMethod ?? "GET"
    let port = request.url?.port ?? 80
    let path = request.url?.path ?? ""
    let transfer = LoopbackTransfer(limit: WebWidgetLoopbackFetch.maximumBodyBytes)
    Task {
      do {
        let (response, body) = try await transfer.run(request, in: session)
        logger.info(
          "Web widget loopback fetch: \(method, privacy: .private) port \(port, privacy: .public) \(path, privacy: .private) -> \(response.statusCode, privacy: .public), \(body.count, privacy: .public) bytes"
        )
        replyHandler(WebWidgetLoopbackFetch.reply(response: response, body: body), nil)
      } catch {
        let reason: String
        if let refusal = error as? WebWidgetLoopbackFetchError {
          reason = String(describing: refusal)
          logger.info(
            "Web widget loopback fetch failed: \(method, privacy: .private) port \(port, privacy: .public) \(path, privacy: .private): \(reason, privacy: .public)"
          )
        } else {
          reason = error.localizedDescription
          logger.info(
            "Web widget loopback fetch failed: \(method, privacy: .private) port \(port, privacy: .public) \(path, privacy: .private): \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)"
          )
        }
        replyHandler(nil, reason)
      }
    }
  }
}

/// One relayed request. It collects the body up to `limit`, refuses redirects, and fails as soon
/// as either is exceeded, so a large response is never held whole.
private final class LoopbackTransfer: NSObject, URLSessionDataDelegate, Sendable {
  private typealias Reply = (HTTPURLResponse, Data)

  private struct State {
    var body = Data()
    var response: HTTPURLResponse?
    var refusal: WebWidgetLoopbackFetchError?
    var continuation: CheckedContinuation<Reply, any Error>?
  }

  private let limit: Int
  private let state = Mutex(State())

  init(limit: Int) { self.limit = limit }

  func run(_ request: URLRequest, in session: URLSession) async throws -> (HTTPURLResponse, Data) {
    try await withCheckedThrowingContinuation { continuation in
      state.withLock { $0.continuation = continuation }
      let task = session.dataTask(with: request)
      task.delegate = self
      task.resume()
    }
  }

  private func refuse(_ refusal: WebWidgetLoopbackFetchError, _ task: URLSessionTask) {
    state.withLock { if $0.refusal == nil { $0.refusal = refusal } }
    task.cancel()
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    refuse(.redirect(response.statusCode), task)
    completionHandler(nil)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let response = response as? HTTPURLResponse else {
      state.withLock { $0.refusal = $0.refusal ?? .malformedRequest }
      completionHandler(.cancel)
      return
    }
    if response.expectedContentLength > Int64(limit) {
      state.withLock { $0.refusal = $0.refusal ?? .responseTooLarge }
      completionHandler(.cancel)
      return
    }
    state.withLock { $0.response = response }
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let exceeded = state.withLock { state -> Bool in
      state.body.append(data)
      return state.body.count > limit
    }
    if exceeded { refuse(.responseTooLarge, dataTask) }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    let (continuation, result) = state.withLock {
      state -> (CheckedContinuation<Reply, any Error>?, Result<Reply, any Error>) in
      let continuation = state.continuation
      state.continuation = nil
      if let refusal = state.refusal { return (continuation, .failure(refusal)) }
      if let error { return (continuation, .failure(error)) }
      guard let response = state.response else {
        return (continuation, .failure(WebWidgetLoopbackFetchError.malformedRequest))
      }
      return (continuation, .success((response, state.body)))
    }
    continuation?.resume(with: result)
  }
}
