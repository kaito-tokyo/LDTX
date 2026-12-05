// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

public import CoreGraphics
public import Foundation
import LDTXWebWidgetWire
import OSLog
public import WebKit

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "WebWidget")

public enum WebWidgetError: Error, Equatable {
  /// A bundled script is missing from the package resources.
  case missingScript(String)
  /// The top frame did not finish parsing its document in time.
  case notReady
  /// A frame returned a capture that does not have the expected shape or encoding.
  case malformedCapture
}

/// Runs a web page in a windowless WKWebView whose time is driven by the host.
///
/// The page never advances on its own: every call to `renderFrame(at:)` runs the page's timers,
/// animation updates and rAF callbacks up to the given time, then captures the display list of
/// every frame, including iframes. WebKit's own rendering of the page is not used.
@MainActor
public final class WebWidgetHost {
  public let webView: WKWebView
  /// The isolated world that runs the capture script. Pages cannot see it.
  private let captureWorld: WKContentWorld
  private let readiness = ReadinessHandler()
  /// Nested iframes deeper than this are not captured.
  public var maximumFrameDepth = 4

  public init(viewportSize: CGSize) throws {
    let clock = try Self.script("clock")
    let capture = try Self.script("capture")
    let worldConfiguration = WKContentWorld.Configuration()
    worldConfiguration.jsHandleCreationEnabled = true
    captureWorld = WKContentWorld(configuration: worldConfiguration)

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    // The view is never in a window. Without this, WebKit suspends an idle detached view.
    configuration.preferences.inactiveSchedulingPolicy = .none
    let content = configuration.userContentController
    content.addUserScript(
      WKUserScript(
        source: clock, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    content.addUserScript(
      WKUserScript(
        source: capture, injectionTime: .atDocumentStart, forMainFrameOnly: false,
        in: captureWorld))
    content.add(readiness, contentWorld: captureWorld, name: "ldtxWebWidgetReady")
    webView = WKWebView(
      frame: CGRect(origin: .zero, size: viewportSize), configuration: configuration)
  }

  /// Starts loading `url`. Page time restarts at zero.
  public func load(_ url: URL) {
    readiness.isReady = false
    webView.load(URLRequest(url: url))
  }

  /// Starts loading an HTML document. Page time restarts at zero.
  public func loadHTMLString(_ html: String, baseURL: URL?) {
    readiness.isReady = false
    webView.loadHTMLString(html, baseURL: baseURL)
  }

  /// Waits until the top frame has parsed its document, or throws `notReady` after `timeout`.
  public func waitUntilReady(timeout: Duration = .seconds(10)) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !readiness.isReady {
      guard clock.now < deadline else { throw WebWidgetError.notReady }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  /// Advances every frame to `time` milliseconds of page time and captures the display list.
  /// Time must not go backwards; an earlier time is treated as the latest time reached.
  public func renderFrame(at time: Double) async throws -> WebWidgetDisplayList {
    guard readiness.isReady else { throw WebWidgetError.notReady }
    return try await capture(frame: nil, time: time, depth: 0)
  }

  private func capture(frame: WKFrameInfo?, time: Double, depth: Int) async throws
    -> WebWidgetDisplayList
  {
    let errors = try await webView.callAsyncJavaScript(
      "return await window.__ldtxTick(t)", arguments: ["t": time], in: frame, contentWorld: .page)
    for error in errors as? [String] ?? [] {
      logger.debug("Web widget callback failed: \(error, privacy: .private)")
    }
    let result = try await webView.callAsyncJavaScript(
      "return window.__ldtxCapture()", in: frame, contentWorld: captureWorld)
    guard let parts = result as? [Any], parts.count == 4, let payload = parts[0] as? String,
      let byteLength = (parts[1] as? NSNumber)?.intValue, let strings = parts[2] as? [String]
    else { throw WebWidgetError.malformedCapture }
    var capture = try WebWidgetFrameCapture(
      payload: payload, byteLength: byteLength, strings: strings)
    guard !capture.frames.isEmpty, depth < maximumFrameDepth else { return capture.list }

    let handles = parts[3] as? [Any] ?? []
    for (index, embedding) in capture.frames.enumerated() where embedding.visible != 0 {
      guard index < handles.count, let handle = handles[index] as? WKJSHandle,
        let child = await handle.windowProxyFrame
      else { continue }
      do {
        let list = try await self.capture(frame: child, time: time, depth: depth + 1)
        capture.list.embed(list, at: embedding)
      } catch {
        // A frame that is still loading, or that the scripts cannot run in, is skipped.
        logger.debug("Web widget frame skipped: \(error, privacy: .public)")
      }
    }
    return capture.list
  }

  private static func script(_ name: String) throws -> String {
    guard
      let url = Bundle.module.url(
        forResource: name, withExtension: "js", subdirectory: "JavaScript"),
      let source = try? String(contentsOf: url, encoding: .utf8)
    else { throw WebWidgetError.missingScript(name) }
    return source
  }
}

/// Receives the top frame's ready message from the capture world.
@MainActor
private final class ReadinessHandler: NSObject, WKScriptMessageHandler {
  var isReady = false

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    if message.frameInfo.isMainFrame { isReady = true }
  }
}
