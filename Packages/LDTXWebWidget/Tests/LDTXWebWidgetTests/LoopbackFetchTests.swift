// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWebWidget
import Testing

@Suite struct LoopbackFetchRequestTests {
  private func message(
    _ url: String, method: String = "GET", headers: [[String]] = [], body: String? = nil
  ) -> [String: Any] {
    var message: [String: Any] = ["url": url, "method": method, "headers": headers]
    if let body { message["body"] = body }
    return message
  }

  @Test(arguments: [
    "http://localhost:50021/speakers", "http://127.0.0.1:50021/", "http://[::1]:50021/",
    "http://LOCALHOST:50021/",
  ])
  func relaysLoopbackHosts(_ url: String) throws {
    let request = try WebWidgetLoopbackFetch.request(for: message(url), policy: .allowAll)
    #expect(request.url?.port == 50021)
    #expect(request.httpMethod == "GET")
    #expect(!request.httpShouldHandleCookies)
  }

  @Test func sendsLocalhostSubdomainsToLocalhost() throws {
    let request = try WebWidgetLoopbackFetch.request(
      for: message("http://voicevox.localhost:50021/speakers?x=1"), policy: .allowAll)
    #expect(request.url?.absoluteString == "http://localhost:50021/speakers?x=1")
  }

  @Test func defaultsToPort80() throws {
    #expect(throws: WebWidgetLoopbackFetchError.portNotAllowed(80)) {
      try WebWidgetLoopbackFetch.request(for: message("http://localhost/"), policy: .ports([8080]))
    }
  }

  @Test(arguments: [
    ("https://localhost:50021/", WebWidgetLoopbackFetchError.notHTTP),
    ("http://example.com/", .notLoopback),
    ("http://127.0.0.2/", .notLoopback),
    ("http://localhost.example.com/", .notLoopback),
    ("http://user:pass@localhost:50021/", .userInfo),
    ("relative/path", .notHTTP),
    ("http://[::1", .malformedRequest),
  ])
  func refusesOtherURLs(_ url: String, _ error: WebWidgetLoopbackFetchError) {
    #expect(throws: error) {
      try WebWidgetLoopbackFetch.request(for: message(url), policy: .allowAll)
    }
  }

  @Test func refusesMalformedMessages() {
    #expect(throws: WebWidgetLoopbackFetchError.malformedRequest) {
      try WebWidgetLoopbackFetch.request(for: "http://localhost/", policy: .allowAll)
    }
    #expect(throws: WebWidgetLoopbackFetchError.malformedRequest) {
      try WebWidgetLoopbackFetch.request(
        for: message("http://localhost/", method: "POST", body: "not base64!"), policy: .allowAll)
    }
  }

  @Test func followsThePolicy() throws {
    #expect(throws: WebWidgetLoopbackFetchError.portNotAllowed(50021)) {
      try WebWidgetLoopbackFetch.request(for: message("http://localhost:50021/"), policy: .deny)
    }
    #expect(throws: WebWidgetLoopbackFetchError.portNotAllowed(50021)) {
      try WebWidgetLoopbackFetch.request(
        for: message("http://localhost:50021/"), policy: .ports([50022]))
    }
    _ = try WebWidgetLoopbackFetch.request(
      for: message("http://localhost:50021/"), policy: .ports([50021]))
  }

  @Test func forwardsHeadersAndBodyButNotIdentity() throws {
    let request = try WebWidgetLoopbackFetch.request(
      for: message(
        "http://localhost:50021/synthesis", method: "POST",
        headers: [
          ["content-type", "application/json"], ["x-test", "1"], ["origin", "https://a.example"],
          ["cookie", "a=b"], ["host", "evil.example"], ["referer", "https://a.example/"],
        ],
        body: Data("{}".utf8).base64EncodedString()),
      policy: .allowAll)
    #expect(request.httpMethod == "POST")
    #expect(request.httpBody == Data("{}".utf8))
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "X-Test") == "1")
    for name in ["Origin", "Cookie", "Host", "Referer"] {
      #expect(request.value(forHTTPHeaderField: name) == nil)
    }
  }
}

/// Runs `body` as an async function in the page world and returns its result, or
/// `"<name>: <message>"` for what it threw.
@MainActor
private func run(_ host: WebWidgetHost, _ body: String) async throws -> String {
  let result = try await host.webView.callAsyncJavaScript(
    "try { \(body) } catch (e) { return e.name + ': ' + e.message; }", arguments: [:], in: nil,
    contentWorld: .page)
  return "\(result ?? "nil")"
}

@MainActor
private func secureHost(
  policy: WebWidgetLoopbackPolicy = .allowAll, html: String = "<!doctype html><body>"
) async throws -> WebWidgetHost {
  let host = try WebWidgetHost.forTesting(viewportSize: CGSize(width: 100, height: 100))
  host.loopbackPolicy = policy
  host.loadHTMLString(html, baseURL: URL(string: "https://widget.invalid/"))
  try await host.waitUntilReady()
  return host
}

@Suite(.serialized) @MainActor struct LoopbackFetchHostTests {
  @Test func httpsPagesReachTheLoopback() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost()
    let url = "http://localhost:\(server.port)/text"
    let result = try await run(
      host,
      """
      const r = await fetch('\(url)');
      return [isSecureContext, r.status, r.ok, await r.text(), r.headers.get('x-widget'),
        r.headers.get('set-cookie'), r.url].join(' ');
      """)
    #expect(result == "true 200 true ok yes  \(url)")
    let request = try #require(server.requests.first)
    #expect(request.headers["origin"] == nil)
    #expect(request.headers["cookie"] == nil)
    #expect(request.headers["host"] == "localhost:\(server.port)")
  }

  @Test func bodiesAndHeadersTravelBothWays() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost()
    let result = try await run(
      host,
      """
      const r = await fetch('http://127.0.0.1:\(server.port)/echo', {
        method: 'POST', headers: {'Content-Type': 'application/json', 'X-Test': '1'},
        body: JSON.stringify({text: 'こんにちは'}) });
      return r.headers.get('content-type') + ' ' + await r.text();
      """)
    #expect(result == #"application/json {"text":"こんにちは"}"#)
    let request = try #require(server.requests.first)
    #expect(request.method == "POST")
    #expect(request.headers["x-test"] == "1")
  }

  @Test func errorStatusesAreResponses() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost()
    let result = try await run(
      host,
      "const r = await fetch('http://localhost:\(server.port)/missing'); return r.status + ' ' + r.ok + ' ' + await r.text();"
    )
    #expect(result == "404 false nope")
  }

  @Test func redirectsAreNotFollowed() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost()
    let result = try await run(
      host, "await fetch('http://localhost:\(server.port)/redirect'); return 'resolved';")
    #expect(result == "TypeError: Load failed: redirect 302 is not followed")
    #expect(server.requests.count == 1)
  }

  @Test func refusedPortsNeverReachTheServer() async throws {
    let server = try await LoopbackHTTPServer()
    for policy in [WebWidgetLoopbackPolicy.deny, .ports([server.port == 1 ? 2 : 1])] {
      let host = try await secureHost(policy: policy)
      let result = try await run(
        host, "await fetch('http://localhost:\(server.port)/text'); return 'resolved';")
      #expect(result == "TypeError: Load failed: port \(server.port) is not allowed")
    }
    #expect(server.requests.isEmpty)

    let allowed = try await secureHost(policy: .ports([server.port]))
    #expect(
      try await run(allowed, "return (await fetch('http://localhost:\(server.port)/text')).status")
        == "200")
  }

  @Test func abortingRejectsWithTheSignalsReason() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost()
    let result = try await run(
      host,
      """
      const controller = new AbortController();
      const pending = fetch('http://localhost:\(server.port)/slow', {signal: controller.signal});
      controller.abort();
      await pending;
      return 'resolved';
      """)
    #expect(result.hasPrefix("AbortError: "))
  }

  @Test func iframesAreRelayedToo() async throws {
    let server = try await LoopbackHTTPServer()
    let host = try await secureHost(html: "<!doctype html><iframe srcdoc='<p>child</p>'></iframe>")
    // Let the iframe load.
    try await Task.sleep(for: .milliseconds(300))
    let result = try await run(
      host,
      """
      const child = document.querySelector('iframe').contentWindow;
      return (await child.fetch('http://localhost:\(server.port)/text')).status;
      """)
    #expect(result == "200")
  }
}
