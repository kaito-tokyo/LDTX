// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

public import AppKit
public import Foundation
import LDTXWebWidgetWire
import OSLog
import Synchronization
public import WebKit

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "WebWidget")

public enum WebWidgetError: Error, Equatable {
  /// A bundled script is missing from the package resources.
  case missingScript(String)
  /// The top frame did not finish parsing its document in time.
  case notReady
  /// A frame returned a capture that does not have the expected shape or encoding.
  case malformedCapture
  /// A capture exceeded `WebWidgetHost.captureLimits`.
  case captureTooLarge
  /// A frame did not finish within `WebWidgetHost.frameTimeout`.
  case timedOut
}

/// Runs a web page in a WKWebView whose time is driven by the host.
///
/// The page never advances on its own: every call to `renderFrame(at:)` runs the page's timers,
/// animation updates and rAF callbacks up to the given time, then captures the display list of
/// every frame, including iframes. `advance(to:)` moves page time the same way without capturing.
/// WebKit's own rendering of the page is not used.
///
/// A host made with an audio output also captures the audio the page plays, instead of letting
/// it reach the speakers. WebKit interrupts audio in a view that is not in a window, so such a
/// host keeps its view in a borderless window that is never ordered on screen.
@MainActor
public final class WebWidgetHost {
  public let webView: WKWebView
  /// The isolated world that runs the capture script. Pages cannot see it.
  private let captureWorld: WKContentWorld
  private let readiness = ReadinessHandler()
  private let policy = WebWidgetPolicyDelegate()
  private let loopbackFetch = WebWidgetLoopbackFetchRelay()
  private let audioCapture: WebWidgetAudioCapture?
  private let audioWindow: NSWindow?
  /// Which loopback ports the page's `fetch` may reach through LDTX. Every port by default.
  public var loopbackPolicy: WebWidgetLoopbackPolicy {
    get { loopbackFetch.policy }
    set { loopbackFetch.policy = newValue }
  }
  /// Nested iframes deeper than this are neither ticked nor captured.
  public var maximumFrameDepth = 4
  /// Bounds on each frame's capture and on the merged display list of a page.
  public var captureLimits = WebWidgetCaptureLimits()
  /// How long `renderFrame(at:)` or `advance(to:)` may take before it throws `timedOut`.
  /// The page keeps running the abandoned work; its result is discarded.
  public var frameTimeout: Duration = .milliseconds(500)
  /// Each frame's last capture, by its path of iframe indices from the top frame, and the
  /// generation capture.js named it with. A frame sends a delta only against the generation
  /// the host holds, so a frame missing here, or one that was discarded, is sent whole.
  var frameStates: [[Int]: FrameState] = [:]
  /// Captures every frame in full, without partial frames or deltas. For tests.
  var capturesWholeFrames = false
  /// How many frame captures arrived as deltas. For tests.
  private(set) var deltaCount = 0

  struct FrameState {
    var generation: String
    var capture: WebWidgetFrameCapture
  }

  /// Makes a host for a page with the given viewport. With `audioOutput`, the page's audio is
  /// captured and sent there on a serial queue; without it, the page's audio does not run.
  public init(
    viewportSize: CGSize,
    audioOutput: (@Sendable (WebWidgetAudioEvent) -> Void)? = nil
  ) throws {
    let clock = try Self.script("clock")
    let capture = try Self.script("capture")
    let loopback = try Self.script("loopback-fetch")
    let audio = try audioOutput.map { _ in try Self.script("audio-capture") }
    let worldConfiguration = WKContentWorld.Configuration()
    worldConfiguration.jsHandleCreationEnabled = true
    captureWorld = WKContentWorld(configuration: worldConfiguration)

    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    // The view is never on screen. Without this, WebKit suspends an idle view.
    configuration.preferences.inactiveSchedulingPolicy = .none
    // Captured audio reaches only the capture, so media may start on its own, as it does in a
    // browser source. Without capture, media must not start.
    configuration.mediaTypesRequiringUserActionForPlayback = audioOutput == nil ? .all : []
    let content = configuration.userContentController
    content.addUserScript(
      WKUserScript(
        source: clock, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    content.addUserScript(
      WKUserScript(
        source: loopback, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
    content.addScriptMessageHandler(loopbackFetch, contentWorld: .page, name: "ldtxLoopbackFetch")
    if let audioOutput, let audio {
      let audioCapture = WebWidgetAudioCapture(output: audioOutput)
      self.audioCapture = audioCapture
      content.addUserScript(
        WKUserScript(
          source: audio, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page))
      content.add(audioCapture, contentWorld: .page, name: "ldtxAudioCapture")
    } else {
      audioCapture = nil
    }
    content.addUserScript(
      WKUserScript(
        source: capture, injectionTime: .atDocumentStart, forMainFrameOnly: false,
        in: captureWorld))
    content.add(readiness, contentWorld: captureWorld, name: "ldtxWebWidgetReady")
    webView = WKWebView(
      frame: CGRect(origin: .zero, size: viewportSize), configuration: configuration)
    webView.navigationDelegate = policy
    webView.uiDelegate = policy
    audioWindow = audioOutput == nil ? nil : Self.offscreenWindow(for: webView)
  }

  isolated deinit {
    audioCapture?.endAll()
    audioWindow?.close()
  }

  /// A borderless window that is never ordered on screen, so WebKit lets the view's audio run.
  /// It stays out of the Window menu, window cycling and state restoration.
  private static func offscreenWindow(for view: WKWebView) -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.isExcludedFromWindowsMenu = true
    window.isRestorable = false
    window.collectionBehavior = [.transient, .ignoresCycle]
    window.contentView = view
    return window
  }

  /// Lays the page out for a new viewport without reloading it. The next capture uses the new
  /// layout.
  public func setViewportSize(_ size: CGSize) {
    if let audioWindow {
      audioWindow.setContentSize(size)
    } else {
      webView.frame = CGRect(origin: .zero, size: size)
    }
  }

  /// Starts loading `url`. Page time restarts at zero.
  public func load(_ url: URL) {
    readiness.isReady = false
    audioCapture?.endAll()
    frameStates = [:]
    webView.load(URLRequest(url: url))
  }

  /// Starts loading an HTML document. Page time restarts at zero.
  public func loadHTMLString(_ html: String, baseURL: URL?) {
    readiness.isReady = false
    audioCapture?.endAll()
    frameStates = [:]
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
  /// Throws `captureTooLarge` if the capture exceeds `captureLimits`, and `timedOut` if it takes
  /// longer than `frameTimeout`.
  public func renderFrame(at time: Double) async throws -> WebWidgetDisplayList {
    guard readiness.isReady else { throw WebWidgetError.notReady }
    return try await withFrameTimeout { [self] in
      var captured: Set<[Int]> = []
      let list = try await capture(frame: nil, path: [], time: time, captured: &captured)
      try list.check(captureLimits)
      // Frames that were not captured this time are gone, hidden or failed.
      frameStates = frameStates.filter { captured.contains($0.key) }
      return list
    }
  }

  /// Advances every frame to `time` milliseconds of page time without capturing, so the page
  /// keeps running while its display list is not needed. Time follows the same rules as in
  /// `renderFrame(at:)`, and the call throws `timedOut` if it takes longer than `frameTimeout`.
  public func advance(to time: Double) async throws {
    guard readiness.isReady else { throw WebWidgetError.notReady }
    try await withFrameTimeout { [self] in try await advance(frame: nil, time: time, depth: 0) }
  }

  /// Logs the errors page callbacks threw during a tick.
  private func logCallbackErrors(_ errors: Any?) {
    for error in errors as? [String] ?? [] {
      logger.debug("Web widget callback failed: \(error, privacy: .private)")
    }
  }

  /// Ticks `frame` and, up to `maximumFrameDepth`, every frame nested in it. The capture world
  /// runs the page world's tick, so each frame takes one call.
  private func advance(frame: WKFrameInfo?, time: Double, depth: Int) async throws {
    let result =
      try await webView.callAsyncJavaScript(
        "return await window.__ldtxAdvance(t)", arguments: ["t": time], in: frame,
        contentWorld: captureWorld) as? [Any] ?? []
    logCallbackErrors(result.first)
    guard depth < maximumFrameDepth, result.count == 2 else { return }
    for handle in result[1] as? [Any] ?? [] {
      try await advanceChild(handle, time: time, depth: depth + 1)
    }
  }

  private func advanceChild(_ handle: Any, time: Double, depth: Int) async throws {
    guard let handle = handle as? WKJSHandle, let child = await handle.windowProxyFrame else {
      return
    }
    do {
      try await advance(frame: child, time: time, depth: depth)
    } catch let error as WebWidgetError {
      throw error
    } catch {
      // A frame that is still loading, or that the scripts cannot run in, is skipped.
      logger.debug(
        "Web widget frame skipped: \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
      )
    }
  }

  /// Captures `frame` at `path` and the frames nested in it, and returns the merged list.
  private func capture(
    frame: WKFrameInfo?, path: [Int], time: Double, captured: inout Set<[Int]>
  ) async throws -> WebWidgetDisplayList {
    let depth = path.count
    let (capture, handles) = try await captureOwnList(frame: frame, path: path, time: time)
    captured.insert(path)
    guard capture.frameCount > 0, depth < maximumFrameDepth else { return capture.list }

    let visible = capture.visibleFrames
    var children: [Int: WebWidgetDisplayList] = [:]
    for index in 0..<min(capture.frameCount, handles.count) {
      // Hidden iframes are not captured, but their page time still advances.
      guard visible.contains(index) else {
        try await advanceChild(handles[index], time: time, depth: depth + 1)
        continue
      }
      guard let handle = handles[index] as? WKJSHandle, let child = await handle.windowProxyFrame
      else { continue }
      do {
        let list = try await self.capture(
          frame: child, path: path + [index], time: time, captured: &captured)
        try list.check(captureLimits)
        children[index] = list
      } catch let error as WebWidgetError {
        throw error
      } catch {
        // A frame that is still loading, or that the scripts cannot run in, is skipped.
        logger.debug(
          "Web widget frame skipped: \((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
        )
      }
    }
    let list = capture.list.composed(children)
    try list.check(captureLimits)
    return list
  }

  /// Ticks `frame` to `time` and captures its own list in one call, as a delta against the list
  /// held for `path` when the frame sends one, and returns it with the frame's iframe handles.
  private func captureOwnList(frame: WKFrameInfo?, path: [Int], time: Double) async throws
    -> (WebWidgetFrameCapture, [Any])
  {
    var held = frameStates[path]
    // A delta against a list the host no longer holds (after an abandoned frame finished out of
    // order) is answered by asking again, without ticking and without a generation, which gets
    // a whole list.
    for attempt in 0..<2 {
      let arguments: [String: Any] = [
        "t": time, "held": held?.generation ?? "", "whole": capturesWholeFrames,
      ]
      let result = try await webView.callAsyncJavaScript(
        attempt == 0
          ? "return await window.__ldtxTickAndCapture(t, held, whole)"
          : "return window.__ldtxCapture(held, whole)",
        arguments: arguments, in: frame, contentWorld: captureWorld)
      if attempt == 0, let parts = result as? [Any], parts.count == 6 {
        logCallbackErrors(parts[5])
      }
      guard let parts = result as? [Any], parts.count == 5 + (attempt == 0 ? 1 : 0),
        let payload = parts[0] as? String, let strings = parts[1] as? [String],
        let generation = parts[3] as? String, let base = parts[4] as? String
      else { throw WebWidgetError.malformedCapture }
      let handles = parts[2] as? [Any] ?? []
      var capture: WebWidgetFrameCapture
      if !base.isEmpty {
        guard let state = frameStates[path], state.generation == base else {
          held = nil
          continue
        }
        capture = state.capture
        deltaCount += 1
      } else {
        capture = WebWidgetFrameCapture()
      }
      do {
        try capture.apply(payload: payload, strings: strings, limits: captureLimits)
      } catch {
        // The held tables may no longer match what the frame sent, so the next capture is whole.
        frameStates[path] = nil
        throw error
      }
      frameStates[path] = FrameState(generation: generation, capture: capture)
      return (capture, handles)
    }
    throw WebWidgetError.malformedCapture
  }

  /// Runs `operation`, or throws `timedOut` once `frameTimeout` passes. WebKit cannot interrupt
  /// a page's script, so a timed-out operation is left to finish and its result is discarded.
  private func withFrameTimeout<T: Sendable>(
    _ operation: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let timeout = frameTimeout
    let gate = FrameDeadlineGate<T>()
    return try await withCheckedThrowingContinuation { continuation in
      gate.arm(continuation)
      let deadline = Task {
        guard (try? await Task.sleep(for: timeout)) != nil else { return }
        gate.resume(with: .failure(WebWidgetError.timedOut))
      }
      Task { @MainActor in
        let result: Result<T, any Error>
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        deadline.cancel()
        gate.resume(with: result)
      }
    }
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

/// Resumes a continuation once, with whichever of an operation and its deadline finishes first.
private final class FrameDeadlineGate<T: Sendable>: Sendable {
  private let continuation = Mutex<CheckedContinuation<T, any Error>?>(nil)

  func arm(_ continuation: CheckedContinuation<T, any Error>) {
    self.continuation.withLock { $0 = continuation }
  }

  func resume(with result: Result<T, any Error>) {
    continuation.withLock { $0.take() }?.resume(with: result)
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

/// Which URLs a web widget may navigate any of its frames to. Pages are untrusted, so everything
/// else, including `file:` and custom schemes, is refused.
public enum WebWidgetNavigationPolicy {
  /// Schemes a frame may navigate to. `about:` is limited to `about:blank` and the
  /// `about:srcdoc` of iframes whose document is inline.
  static let allowedSchemes: Set<String> = ["https", "http", "data", "blob"]

  /// Whether a frame may navigate to `url`.
  public static func allows(_ url: URL?) -> Bool {
    guard let url, let scheme = url.scheme?.lowercased() else { return false }
    if scheme == "about" {
      return ["about:blank", "about:srcdoc"].contains(url.absoluteString.lowercased())
    }
    return allowedSchemes.contains(scheme)
  }
}

/// Applies `WebWidgetNavigationPolicy`, refuses downloads, new windows and capture devices.
@MainActor
private final class WebWidgetPolicyDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    guard !navigationAction.shouldPerformDownload,
      WebWidgetNavigationPolicy.allows(navigationAction.request.url)
    else {
      logger.debug(
        "Web widget navigation refused: \(navigationAction.request.url?.absoluteString ?? "", privacy: .private)"
      )
      return .cancel
    }
    return .allow
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse
  ) async -> WKNavigationResponsePolicy {
    // A response WebKit cannot display would become a download.
    navigationResponse.canShowMIMEType ? .allow : .cancel
  }

  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    nil
  }

  func webView(
    _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
    initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
  ) async -> WKPermissionDecision {
    .deny
  }
}
