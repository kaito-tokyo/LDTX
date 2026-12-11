// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import SwiftUI
import Testing

@MainActor
private final class Probe {
  var appeared = false
  var readURL: () -> URL? = { nil }
}

private struct ProbeView: View {
  weak var document: NSDocument?
  let probe: Probe

  var body: some View {
    Text("Explicit Document")
      .onAppear {
        probe.readURL = { [weak document] in document?.fileURL }
        probe.appeared = true
      }
  }
}

extension AppUIComponentTestSuite.Shard1 {
  @Suite("inject-document-explicitly", .serialized)
  @MainActor
  struct DocumentReferenceIntegrationTestSuite {
    init() { _ = UIComponentTestEnvironment.documentController }

    private func host(_ document: NSDocument?, probe: Probe) async throws -> NSWindow {
      _ = NSApplication.shared
      let root = VStack { ProbeView(document: document, probe: probe) }
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentViewController = NSHostingController(rootView: root)
      window.orderFront(nil)
      for _ in 0..<100 where !probe.appeared { try await Task.sleep(for: .milliseconds(10)) }
      expectTrue(probe.appeared)
      return window
    }

    @Test("LUB-1030: Nested views follow their own document URL")
    func nestedViewsReadCurrentURLAndDocumentsRemainSeparate() async throws {
      let first = NSDocument()
      let second = NSDocument()
      let firstReference = first
      let secondReference = second
      let firstProbe = Probe()
      let secondProbe = Probe()
      let firstWindow = try await host(firstReference, probe: firstProbe)
      let secondWindow = try await host(secondReference, probe: secondProbe)
      defer {
        firstWindow.close()
        secondWindow.close()
        first.close()
        second.close()
      }
      expectTrue(firstProbe.readURL() == nil)
      first.fileURL = URL(fileURLWithPath: "/tmp/First.ldtxworkspace")
      second.fileURL = URL(fileURLWithPath: "/tmp/Second.ldtxrecord")
      expectEqual(firstProbe.readURL(), first.fileURL)
      expectEqual(secondProbe.readURL(), second.fileURL)
      first.fileURL = URL(fileURLWithPath: "/tmp/Moved.ldtxworkspace")
      expectEqual(firstProbe.readURL(), first.fileURL)
      expectEqual(secondProbe.readURL(), second.fileURL)
    }

    @Test("LUB-1030: Hosted views do not retain the Document")
    func hostedViewsDoNotOwnDocument() async throws {
      var document: NSDocument? = NSDocument()
      weak var weakDocument = document
      let probe = Probe()
      let window = try await host(document, probe: probe)
      defer { window.close() }
      document = nil
      expectTrue(weakDocument == nil)
      expectTrue(probe.readURL() == nil)
      expectTrue(window.contentViewController != nil)
    }

    @Test("LUB-1030: A missing Explicit Document is safe")
    func missingEnvironmentIsSafe() async throws {
      let probe = Probe()
      let window = try await host(nil, probe: probe)
      defer { window.close() }
      expectTrue(probe.readURL() == nil)
    }
  }
}
