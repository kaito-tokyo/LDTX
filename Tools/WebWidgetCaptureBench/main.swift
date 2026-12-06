// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

// Benchmark for Web Widget capture (README.md): loads each case of pages/bench.html in a
// windowless WKWebView, runs the repository's capture.js in an isolated content world as
// WebWidgetHost does, and times its stages with pages/bench.js. It also times the IPC round trip
// of an empty call, of a whole capture, and of a capture as WebWidgetHost makes it, which is a
// delta when only transforms and opacity animate.
//
// Usage: main <repo-root> <out-dir> [case:n[:dirty] ...]

import AppKit
import Foundation
import WebKit

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
  print("usage: main <repo-root> <out-dir> [case:n[:dirty] ...]")
  exit(2)
}
let repoURL = URL(fileURLWithPath: arguments[1])
let outURL = URL(fileURLWithPath: arguments[2])
let pagesURL = repoURL.appending(path: "Tools/WebWidgetCaptureBench/pages")
let defaultCases = [
  "line:100", "line:200", "line:400", "line:800", "line:1600",
  "line-ja:100", "line-ja:200", "line-ja:400", "line-ja:800", "line-ja:1600",
  "spans:1600", "wrap:1600",
  "boxes:250", "boxes:1000", "boxes:4000", "boxes:1000:dirty",
  "transforms:0", "transforms:250", "transforms:1000", "transforms:1000:dirty",
  "hidden:4000",
  "overlay:20", "overlay:100", "overlay:100:dirty",
]
let cases = arguments.count > 3 ? Array(arguments[3...]) : defaultCases

@MainActor
final class Loader: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
  var continuation: CheckedContinuation<Void, Error>?
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    continuation?.resume()
    continuation = nil
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    continuation?.resume(throwing: error)
    continuation = nil
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    continuation?.resume(throwing: error)
    continuation = nil
  }
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {}
}

func milliseconds(_ duration: Duration) -> Double {
  Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
}

func format(_ value: Any?) -> String {
  guard let number = value as? NSNumber else { return "-" }
  return String(format: "%.3f", number.doubleValue)
}

@MainActor
func run() async throws {
  try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
  let capture = try String(
    contentsOf: repoURL.appending(
      path: "Packages/LDTXWebWidget/Sources/LDTXWebWidget/JavaScript/capture.js"),
    encoding: .utf8)
  let bench = try String(contentsOf: pagesURL.appending(path: "bench.js"), encoding: .utf8)
  let counts = ["elements", "visited", "transformed", "textNodes", "clusters", "items", "bytes"]
  let times = [
    "extractMs", "encodeMs", "styleMs", "orderStyleMs", "boxesMs", "overridesMs", "matrixStringMs",
    "matrixTypedMs", "sizeMs", "typedMapMs", "typedOriginMs", "typedTransformMs", "ownMatrixMs",
    "textMs", "textWithoutRectsMs", "textWholeNodeMs", "touchMs",
  ]
  var report =
    (["case"] + counts + times + ["ipcEmptyMs", "ipcWholeMs", "ipcCaptureMs"]).joined(
      separator: "\t") + "\n"

  for spec in cases {
    let parts = spec.split(separator: ":").map(String.init)
    let name = parts[0]
    let size = parts.count > 1 ? parts[1] : "50"
    let dirty = parts.count > 2 && parts[2] == "dirty"

    let worldConfiguration = WKContentWorld.Configuration()
    worldConfiguration.jsHandleCreationEnabled = true
    let world = WKContentWorld(configuration: worldConfiguration)
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.preferences.inactiveSchedulingPolicy = .none
    let loader = Loader()
    let content = configuration.userContentController
    content.addUserScript(
      WKUserScript(
        source: "window.__ldtxHarness = true", injectionTime: .atDocumentStart,
        forMainFrameOnly: false, in: .page))
    content.addUserScript(
      WKUserScript(
        source: capture, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
    content.addUserScript(
      WKUserScript(
        source: bench, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
    content.add(loader, contentWorld: world, name: "ldtxWebWidgetReady")
    let webView = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 1280, height: 720), configuration: configuration)
    webView.navigationDelegate = loader

    var components = URLComponents(
      url: pagesURL.appending(path: "bench.html"), resolvingAgainstBaseURL: false)!
    components.queryItems = [
      URLQueryItem(name: "case", value: name), .init(name: "n", value: size),
    ]
    try await withCheckedThrowingContinuation { continuation in
      loader.continuation = continuation
      webView.loadFileURL(components.url!, allowingReadAccessTo: pagesURL)
    }
    try await Task.sleep(for: .milliseconds(200))

    let result =
      try await webView.callAsyncJavaScript(
        "return __ldtxBench({ dirty })", arguments: ["dirty": dirty], in: nil, contentWorld: world)
      as? [String: Any] ?? [:]

    // IPC: the median round trip of an empty call, of a whole capture, and of a capture against
    // the generation of the last one, as the host holds it.
    var empty: [Double] = []
    var whole: [Double] = []
    var held: [Double] = []
    var generation = ""
    for _ in 0..<15 {
      var start = ContinuousClock.now
      _ = try await webView.callAsyncJavaScript("return 0", in: nil, contentWorld: world)
      empty.append(milliseconds(ContinuousClock.now - start))
      start = ContinuousClock.now
      var parts =
        try await webView.callAsyncJavaScript(
          "return window.__ldtxCapture('', true)", in: nil, contentWorld: world) as? [Any] ?? []
      whole.append(milliseconds(ContinuousClock.now - start))
      generation = parts.count > 4 ? parts[4] as? String ?? "" : ""
      start = ContinuousClock.now
      parts =
        try await webView.callAsyncJavaScript(
          "return window.__ldtxCapture(held)", arguments: ["held": generation], in: nil,
          contentWorld: world) as? [Any] ?? []
      held.append(milliseconds(ContinuousClock.now - start))
    }
    let median = { (values: [Double]) in values.sorted()[values.count / 2] }

    let columns =
      [spec] + counts.map { "\(result[$0] ?? "-")" } + times.map { format(result[$0]) }
      + [median(empty), median(whole), median(held)].map { String(format: "%.3f", $0) }
    report += columns.joined(separator: "\t") + "\n"
    print(spec, format(result["extractMs"]), format(result["encodeMs"]))
  }
  try report.write(to: outURL.appending(path: "report.tsv"), atomically: true, encoding: .utf8)
  print(report)
}

NSApplication.shared.setActivationPolicy(.prohibited)
Task { @MainActor in
  do { try await run() } catch {
    print("error: \(error)")
    exit(1)
  }
  exit(0)
}
NSApplication.shared.run()
