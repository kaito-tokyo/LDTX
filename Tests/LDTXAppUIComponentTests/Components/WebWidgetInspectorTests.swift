// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Synchronization
import Testing

private final class LockedFlag: Sendable {
  private let storage = Mutex(false)
  var value: Bool { storage.withLock { $0 } }
  func set() { storage.withLock { $0 = true } }
}

extension AppUIComponentTestSuite.Shard2 {
  @Suite("Web Widget Inspector", .serialized)
  @MainActor
  struct WebWidgetInspectorIntegrationTestSuite {
    init() { _ = UIComponentTestEnvironment.documentController }

    private func makeDocument() -> WorkspaceDocument {
      let document = WorkspaceDocument(definition: .init(), preferences: .init())
      document.editWorkspace(undoManager: nil) {
        $0.definition.videoComponents = [
          WorkspaceResourceFactory.makeWebWidget(
            id: 688131, name: "Widget", url: "https://example.com/a")
        ]
      }
      return document
    }

    private func widget(in document: WorkspaceDocument) -> Ldtx_Workspace_V4_WebWidgetComponent? {
      guard
        case .webWidget(let widget) = document.workspaceDefinition.videoComponents.first?
          .videoComponent
      else { return nil }
      return widget
    }

    @Test("LUB-1072: Each appearance edit is one Undo step and saves as edited")
    func appearanceEditsUndoAndSave() async throws {
      let document = makeDocument()
      let inspector = WebWidgetInspector(
        stateService: document, appletData: WorkspaceAppletData(), internalID: 688131)
      let undo = UndoManager()
      undo.groupsByEvent = false
      func edit(_ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
      }
      let original = document.workspace
      edit {
        inspector.binding(\.url, default: "", undoManager: undo).wrappedValue =
          "https://example.com/b"
      }
      edit { inspector.binding(\.viewportWidth, default: 0, undoManager: undo).wrappedValue = 640 }
      edit { inspector.binding(\.viewportHeight, default: 0, undoManager: undo).wrappedValue = 360 }
      // The frame rate stays absent until it is turned on, which stores 30 to start from.
      expectTrue(widget(in: document)?.frameRate == nil)
      let custom = inspector.customFrameRateBinding(undoManager: undo)
      expectTrue(!custom.wrappedValue)
      edit { custom.wrappedValue = true }
      expectEqual(widget(in: document)?.frameRate, 30)
      edit { inspector.binding(\.frameRate, default: 30, undoManager: undo).wrappedValue = 24 }
      let edited = document.workspace
      expectEqual(widget(in: document)?.url, "https://example.com/b")
      expectEqual(widget(in: document)?.viewportWidth, 640)
      expectEqual(widget(in: document)?.viewportHeight, 360)
      expectEqual(widget(in: document)?.frameRate, 24)

      // Setting the same value records nothing.
      let probe = UndoManager()
      inspector.binding(\.viewportWidth, default: 0, undoManager: probe).wrappedValue = 640
      expectTrue(!probe.canUndo)
      expectEqual(document.workspace, edited)
      undo.undo()
      expectEqual(widget(in: document)?.frameRate, 30)
      undo.redo()
      expectEqual(document.workspace, edited)

      edit { custom.wrappedValue = false }
      expectTrue(widget(in: document)?.frameRate == nil)
      undo.undo()
      expectEqual(document.workspace, edited)
      for _ in 0..<5 { undo.undo() }
      expectEqual(document.workspace, original)
      for _ in 0..<5 { undo.redo() }
      expectEqual(document.workspace, edited)

      // Saved as edited. Writing directly keeps the Workspace runtime, and with it WebKit, out of
      // this test bundle.
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.writableContentTypes[0])
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("ldtxworkspace")
      defer { try? FileManager.default.removeItem(at: url) }
      try WorkspaceBundleWriterV4().write(snapshot, to: url)
      let loaded = try WorkspaceBundleReaderV4(at: url).read()
      expectEqual(loaded.definition, edited.definition)
      await document.shutdown()
    }

    @Test("LUB-1072: Loopback access edits are Undo steps and keep the listed ports")
    func loopbackAccessEdits() async {
      let document = makeDocument()
      let inspector = WebWidgetInspector(
        stateService: document, appletData: WorkspaceAppletData(), internalID: 688131)
      let undo = UndoManager()
      undo.groupsByEvent = false
      func edit(_ action: () -> Void) {
        undo.beginUndoGrouping()
        action()
        undo.endUndoGrouping()
      }
      let access = inspector.loopbackAccessBinding(undoManager: undo)
      // An absent mode shows as every port.
      expectEqual(access.wrappedValue, .allPorts)
      expectTrue(widget(in: document)?.loopbackFetchAccess == nil)
      edit { access.wrappedValue = .listedPorts }
      edit { inspector.loopbackPortsBinding(undoManager: undo).wrappedValue = [50021, 8080] }
      expectEqual(widget(in: document)?.loopbackFetchAccess, .listedPorts)
      expectEqual(widget(in: document)?.loopbackFetch, .ports([50021, 8080]))
      // Denying keeps the ports, so listing them again restores them.
      edit { access.wrappedValue = .denied }
      expectEqual(widget(in: document)?.loopbackFetch, .denied)
      expectEqual(widget(in: document)?.loopbackFetchPorts, [50021, 8080])
      undo.undo()
      expectEqual(access.wrappedValue, .listedPorts)
      undo.undo()
      expectEqual(widget(in: document)?.loopbackFetchPorts, [])
      await document.shutdown()
    }

    @Test(
      "LUB-1072: Loopback ports are read from numbers separated by commas or spaces",
      arguments: [
        ("50021, 8080", [50021, 8080] as [UInt32]?), ("80 443", [80, 443]), ("", []),
        ("8080,,9000", [8080, 9000]), ("0", [0]), ("8080, x", nil), ("99999999999", nil),
      ] as [(String, [UInt32]?)])
    func loopbackPortsParse(text: String, ports: [UInt32]?) {
      expectEqual(WebWidgetInspector.PortListFormatter.ports(from: text), ports)
    }

    @Test("Capturing page audio is an Undo step and off removes the field")
    func capturesAudioEdits() async {
      let document = makeDocument()
      let inspector = WebWidgetInspector(
        stateService: document, appletData: WorkspaceAppletData(), internalID: 688131)
      let undo = UndoManager()
      undo.groupsByEvent = false
      let captures = inspector.capturesAudioBinding(undoManager: undo)
      expectTrue(!captures.wrappedValue)
      undo.beginUndoGrouping()
      captures.wrappedValue = true
      undo.endUndoGrouping()
      expectEqual(widget(in: document)?.capturesAudio, true)
      undo.beginUndoGrouping()
      captures.wrappedValue = false
      undo.endUndoGrouping()
      expectEqual(widget(in: document)?.capturesAudio, nil)
      undo.undo()
      expectTrue(captures.wrappedValue)
      await document.shutdown()
    }

    @Test("LUB-1072: Appearance does not change during output")
    func noEditsDuringOutput() async {
      let document = makeDocument()
      let inspector = WebWidgetInspector(
        stateService: document, appletData: WorkspaceAppletData(), internalID: 688131)
      let undo = UndoManager()
      document.isOutputActive = true
      inspector.binding(\.url, default: "", undoManager: undo).wrappedValue =
        "https://example.com/b"
      inspector.customFrameRateBinding(undoManager: undo).wrappedValue = true
      expectEqual(widget(in: document)?.url, "https://example.com/a")
      expectTrue(widget(in: document)?.frameRate == nil)
      expectTrue(!undo.canUndo)
      document.isOutputActive = false
      await document.shutdown()
    }

    @Test("LUB-1072: The page status follows the runtime and Reload leaves the Document alone")
    func statusAndReload() async throws {
      let document = makeDocument()
      let dispatcher = ToolbarDispatcher()
      let inspector = WebWidgetInspector(
        stateService: document, appletData: WorkspaceAppletData(), internalID: 688131,
        runtimeActions: { dispatcher })
      expectTrue(inspector.status == nil)

      // Reading the status tracks the runtime, so the shown status updates as the page loads.
      let changed = LockedFlag()
      withObservationTracking {
        _ = inspector.status
      } onChange: {
        changed.set()
      }
      dispatcher.webWidgetStatuses[688131] = .loading
      expectTrue(changed.value)
      expectEqual(inspector.status, .loading)
      dispatcher.webWidgetStatuses[688131] = .retrying(failures: 3)
      expectEqual(inspector.status, .retrying(failures: 3))

      // The Inspector renders with every status.
      let hosting = NSHostingView(rootView: inspector.frame(width: 480, height: 1200))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 480, height: 1200),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = hosting
      window.orderFront(nil)
      for status in [nil, .loading, .running, .retrying(failures: 2)] as [WorkspaceWebWidgetStatus?]
      {
        dispatcher.webWidgetStatuses[688131] = status
        await settleWorkspaceToolbar(window)
      }

      let before = document.workspace
      inspector.reload()
      expectEqual(dispatcher.actions, ["reloadWebWidget:688131"])
      expectEqual(document.workspace, before)
      // A closed Workspace no longer reloads.
      document.isClosed = true
      inspector.reload()
      expectEqual(dispatcher.actions, ["reloadWebWidget:688131"])
    }

    @Test("LUB-1072: Status descriptions")
    func statusDescriptions() {
      expectEqual(WebWidgetInspector.statusDescription(.running), "Running")
      expectEqual(WebWidgetInspector.statusDescription(.loading), "Loading…")
      expectEqual(
        WebWidgetInspector.statusDescription(.retrying(failures: 1)), "Failed to load. Retrying…")
      expectEqual(
        WebWidgetInspector.statusDescription(.failedToStart(message: "No GPU.")),
        "Could not start the page: No GPU.")
      expectEqual(
        WebWidgetInspector.statusDescription(nil),
        "Not running. Save the Workspace to start the page.")
    }

    @Test("LUB-1072: A Web Widget row in the Sidebar selects its Inspector")
    func sidebarSelectsInspector() {
      let document = makeDocument()
      let selector = WorkspaceInspectorSelector.webWidgetVideoComponent(688131)
      expectEqual(WorkspaceInspectorContainer.identity(of: selector), .selector(selector))
      expectEqual(selector.asRepresentation().selector, selector)
      WorkspaceResourceDeletion.delete(688131, kind: .videoComponent, from: document)
      expectTrue(document.workspaceDefinition.videoComponents.isEmpty)
    }
  }
}
