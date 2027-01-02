// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletInterface
@testable import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletUI
import Observation
import SwiftUI
import Synchronization
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("Workspace synchronous document editing", .serialized)
  @MainActor
  struct WorkspaceDocumentEditingUnitTestSuite {
    private func openScreenInspector(
      automatic: Bool, status: WorkspaceScreenCaptureStatus? = nil,
      document: WorkspaceDocument = WorkspaceDocument()
    ) throws -> (NSWindow, ToolbarDispatcher, Int64) {
      _ = UIComponentTestEnvironment.documentController
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      let actions = ToolbarDispatcher()
      actions.screenStatuses[id] = status
      let inspector = ScreenCaptureVideoInspector(
        document: document, appletData: WorkspaceAppletData(), internalID: id,
        runtimeActions: { actions })
      inspector.automaticSize(undoManager: nil).wrappedValue = automatic
      let hosting = NSHostingView(rootView: inspector.frame(width: 320, height: 850))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 850),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = hosting
      window.orderFront(nil)
      return (window, actions, id)
    }

    @Test(
      "LUB-1087: Auto and Custom follow live timing without reopening",
      arguments: [false, true])
    func captureTimingRows(automatic: Bool) async throws {
      let (window, actions, id) = try openScreenInspector(automatic: automatic)
      defer { window.close() }
      let cases: [(WorkspaceScreenCaptureStatus.State?, ScreenCaptureTiming?, String, String)] = [
        (nil, nil, "—", "—"),
        (.capturing, .init(quality: .optimal, refreshRate: 60...60), "Optimal", "60 Hz"),
        (.capturing, .init(quality: .scheduled, refreshRate: 144...144), "Scheduled", "144 Hz"),
        (
          .capturing, .init(quality: .buffered, refreshRate: 59.94...59.94),
          "Buffered", "\(59.94.formatted()) Hz"
        ),
        (
          .changingContent, .init(quality: .bestEffort, refreshRate: 24...120),
          "Best Effort", "24–120 Hz"
        ),
        (.unavailable, .init(quality: .bestEffort, refreshRate: nil), "Best Effort", "Unknown"),
        (.unselected, nil, "—", "—"),
      ]
      for (state, timing, quality, rate) in cases {
        let hasFrame = state == .capturing || state == .changingContent
        let resized = automatic && timing?.quality == .scheduled
        let size = resized ? CGSize(width: 1002, height: 666) : CGSize(width: 1920, height: 1080)
        let status = state.map {
          WorkspaceScreenCaptureStatus(state: $0, resolution: hasFrame ? size : nil, timing: timing)
        }
        actions.screenStatuses[id] = status
        let resolution = hasFrame ? (resized ? "1002 × 666 px" : "1920 × 1080 px") : "—"
        let expected = ["Refresh Rate", "Capture Quality", "Resolution", resolution, rate, quality]
        let placeholders = expected.filter { $0 == "—" }.count
        // The macOS 27.0.1 runner retained the hosting view's first accessibility
        // values. Check the open Inspector's read and the text exposed by
        // the window together, including every placeholder after a stop.
        let deadline = ContinuousClock.now + .seconds(3)
        var displayed = ""
        repeat {
          await settleWorkspaceToolbar(window)
          displayed = workspaceAXElements(in: window, role: .staticText).flatMap { element in
            ["accessibilityValue", "accessibilityLabel"].compactMap {
              workspaceAXObject(element, $0) as? String
            }
          }.joined(separator: "\n")
          if actions.lastScreenStatusRead == status,
            expected.allSatisfy({ displayed.contains($0) }),
            displayed.filter({ $0 == "—" }).count >= placeholders
          {
            break
          }
        } while ContinuousClock.now < deadline
        expectEqual(actions.lastScreenStatusRead, status)
        for label in expected {
          expectTrue(displayed.contains(label), "Expected \(label) in \(displayed)")
        }
        expectTrue(displayed.filter { $0 == "—" }.count >= placeholders)
        expectEqual(displayed.contains("Width (px)"), !automatic)
        expectEqual(displayed.contains("Height (px)"), !automatic)
      }
    }

    @Test("LUB-1087: A stale screen Inspector cannot edit or delete a replacement component")
    func screenInspectorReusedID() async throws {
      let document = WorkspaceDocument()
      let (window, _, id) = try openScreenInspector(automatic: true, document: document)
      defer { window.close() }
      func hasDelete() -> Bool {
        workspaceAXElements(in: window, role: .button).contains {
          workspaceAXObject($0, "accessibilityIdentifier") as? String == "deleteVideoComponent"
        }
      }
      func displays(_ text: String) -> Bool {
        workspaceAXElements(in: window, role: .staticText).contains { row in
          ["accessibilityValue", "accessibilityLabel"].contains {
            workspaceAXObject(row, $0) as? String == text
          }
        }
      }
      await settleWorkspaceToolbar(window)
      expectTrue(hasDelete())
      expectTrue(displays("No program selected"))
      document.inspectorSelector = .screenCaptureVideoComponent(id)
      let original = document.workspace
      var changed = original
      changed.definition.videoComponents = [
        WorkspaceResourceFactory.makeSolidColor(id: id, name: "Replacement")
      ]
      document.isOutputActive = true
      try await document.apply(snapshot: changed, previous: original)
      document.isOutputActive = false
      await settleWorkspaceToolbar(window)
      expectTrue(displays("This item is no longer present in the Workspace."))
      expectTrue(!hasDelete())
      expectTrue(!displays("No program selected"))
      try await document.apply(snapshot: original, previous: changed)
      await settleWorkspaceToolbar(window)
      expectTrue(hasDelete())
      expectTrue(displays("No program selected"))
    }

    @Test("LUB-1087: The Inspector shows capture and selection failures independently")
    func screenInspectorFailures() async throws {
      let failure = "The stream ended unexpectedly."
      let selection = "The picker could not open."
      let status = WorkspaceScreenCaptureStatus(state: .failed(failure), selectionError: selection)
      let (window, _, _) = try openScreenInspector(automatic: true, status: status)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let text = workspaceAXElements(in: window, role: .staticText).flatMap { element in
        ["accessibilityValue", "accessibilityLabel"].compactMap {
          workspaceAXObject(element, $0) as? String
        }
      }
      expectTrue(text.contains(failure))
      expectTrue(text.contains(selection))
    }

    @Test("LUB-1087: A screen failure appears in Content and clears on recovery")
    func screenFailureInContent() async throws {
      let document = WorkspaceDocument()
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Game", undoManager: nil))
      let actions = ToolbarDispatcher()
      let message = "Could not copy the captured frame."
      actions.screenStatuses[id] = .init(state: .capturing)
      let window = makeWorkspaceTestWindow(document: document, dispatcher: actions)
      defer { window.close() }
      document.inspectorSelector = .workspaceOutput
      document.isInspectorVisible = false
      document.isOutputActive = true
      window.orderFront(nil)
      let root = try require(window.contentView)
      func issueButton() -> NSObject? {
        workspaceAXElements(in: root, role: .button).first {
          let label = workspaceAXObject($0, "accessibilityLabel") as? String ?? ""
          return label.contains("Game") && label.contains(message)
        }
      }
      await settleWorkspaceToolbar(window)
      expectTrue(issueButton() == nil)
      actions.screenStatuses[id] = .init(state: .failed(message))
      await settleWorkspaceToolbar(window)
      let button: AnyObject = try require(issueButton())
      expectTrue(button.accessibilityPerformPress?() == true)
      await drainWorkspaceTestTasks()
      expectEqual(document.inspectorSelector, .screenCaptureVideoComponent(id))
      actions.screenStatuses[id] = .init(state: .capturing)
      await settleWorkspaceToolbar(window)
      expectTrue(issueButton() == nil)
    }

    @Test(
      "LUB-1087: Capture Size exposes its value and only available VoiceOver actions",
      arguments: [true, false])
    func captureSizeActions(automatic: Bool) async throws {
      let document = WorkspaceDocument()
      let (window, _, id) = try openScreenInspector(automatic: automatic, document: document)
      defer { window.close() }
      let root = try require(window.contentView)
      for locked in [false, true] {
        document.isOutputActive = locked
        await settleWorkspaceToolbar(window)
        let button = try require(
          workspaceAXElements(in: root, role: .popUpButton).first {
            workspaceAXObject($0, "accessibilityIdentifier") as? String == "screenCaptureSize"
          })
        let current = locked ? !automatic : automatic
        expectEqual(
          workspaceAXObject(button, "accessibilityValue") as? String, current ? "Auto" : "Custom")
        let actions =
          workspaceAXObject(button, "accessibilityCustomActions") as? [NSAccessibilityCustomAction]
        expectEqual(
          actions?.map(\.name) ?? [],
          locked ? [] : ["Set Capture Size to Auto", "Set Capture Size to Custom"])
        if !locked {
          let change = try require(automatic ? actions?.last : actions?.first)
          expectEqual(change.handler?(), true)
          await drainWorkspaceTestTasks()
          let screen = try require(
            document.videoComponent(id, as: Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self))
          expectEqual(screen.usesAutomaticSize, !automatic)
        }
      }
    }

    @Test("LUB-1087: Each capture value has its own accessibility identifier")
    func captureRowIdentifiers() async throws {
      let status = WorkspaceScreenCaptureStatus(
        state: .capturing, resolution: CGSize(width: 1280, height: 720),
        timing: .init(quality: .scheduled, refreshRate: 144...144))
      let (window, _, _) = try openScreenInspector(automatic: true, status: status)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let rows = workspaceAXElements(in: try require(window.contentView), role: .staticText)
      for (id, value) in [
        "screenCaptureResolution": "1280 × 720 px",
        "screenCaptureRefreshRate": "144 Hz",
        "screenCaptureQuality": "Scheduled",
      ] {
        let matches = rows.filter {
          workspaceAXObject($0, "accessibilityIdentifier") as? String == id
        }
        expectEqual(
          matches.compactMap { workspaceAXObject($0, "accessibilityValue") as? String }, [value])
      }
    }

    @Test("LUB-1087: Capture rows display the installed quality without reclassifying the rate")
    func captureTiming() {
      let cases: [(ScreenCaptureQuality, String)] = [
        (.optimal, "Optimal"), (.scheduled, "Scheduled"),
        (.buffered, "Buffered"), (.bestEffort, "Best Effort"),
      ]
      for (quality, name) in cases {
        // Holding the same rate across modes checks that the UI never reclassifies it.
        let view = ScreenCaptureTimingView(timing: .init(quality: quality, refreshRate: 60...60))
        expectEqual(view.quality, name)
        expectEqual(view.refreshRate, "60 Hz")
      }
    }

    @Test("LUB-1087: Retained screen controls release the closed Document")
    func screenControlsReleaseDocument() throws {
      typealias Screen = Ldtx_Workspace_V4_ScreenCaptureVideoComponent
      weak var released: WorkspaceDocument?
      let runtime = ToolbarDispatcher()
      let controls = try autoreleasepool {
        let document = WorkspaceDocument()
        released = document
        let id = try require(
          document.addScreenCapture(Screen.self, name: "Game", undoManager: nil))
        let actions = WorkspaceDocumentContent(document: document).runtimeActions(for: runtime)
        let inspector = ScreenCaptureVideoInspector(
          document: document, appletData: WorkspaceAppletData(), internalID: id,
          runtimeActions: actions)
        expectTrue(inspector.runtimeActions() === runtime)
        let automatic = inspector.automaticSize(undoManager: nil)
        automatic.wrappedValue = false
        let width = inspector.binding(\Screen.width, default: 0, undoManager: nil)
        expectEqual(width.wrappedValue, 1920)
        document.isClosed = true
        expectTrue(inspector.runtimeActions() == nil)
        return (automatic, width, inspector.runtimeActions)
      }
      expectTrue(released == nil)
      expectTrue(controls.2() == nil)
      // A retained Picker or text field can still read and write during teardown.
      controls.0.wrappedValue = false
      controls.1.wrappedValue = 640
      expectTrue(controls.0.wrappedValue)
      expectEqual(controls.1.wrappedValue, 0)
    }

    @Test("LUB-1048: Screen capture creation, editing, duplication and deletion share history")
    func screenCaptureHistory() throws {
      try checkHistory(Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self)
    }

    private func checkHistory<Component: WorkspaceScreenCaptureVideo & WorkspaceVideoComponentCase>(
      _ type: Component.Type
    ) throws {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      undo.beginUndoGrouping()
      let id = try require(document.addScreenCapture(type, name: "Screen", undoManager: undo))
      undo.endUndoGrouping()
      let original = try require(document.videoComponent(id, as: type))
      if case .screenCaptureVideo(let flexible) = original.wrapped {
        expectTrue(flexible.usesAutomaticSize)
      }
      expectEqual(original.hidesCursor, false)
      undo.undo()
      expectTrue(document.workspaceDefinition.videoComponents.isEmpty)
      undo.redo()
      undo.beginUndoGrouping()
      let inspector = ScreenCaptureVideoInspector(
        document: document, appletData: WorkspaceAppletData(), internalID: id,
        runtimeActions: { nil })
      if case .screenCaptureVideo = original.wrapped {
        typealias Flexible = Ldtx_Workspace_V4_ScreenCaptureVideoComponent
        inspector.automaticSize(undoManager: undo).wrappedValue = false
        expectEqual(document.videoComponent(id, as: Flexible.self)?.width, 1920)
        expectEqual(document.videoComponent(id, as: Flexible.self)?.height, 1080)
        inspector.binding(\Flexible.width, default: 0, undoManager: undo).wrappedValue = 1280
        inspector.binding(\Flexible.height, default: 0, undoManager: undo).wrappedValue = 720
      }
      inspector.binding(\Component.hidesCursor, default: false, undoManager: undo).wrappedValue =
        true
      undo.endUndoGrouping()
      undo.undo()
      expectEqual(document.videoComponent(id, as: type), original)
      undo.redo()
      undo.beginUndoGrouping()
      let copyID = try require(
        document.addScreenCapture(type, name: "Copy", copying: id, undoManager: undo))
      undo.endUndoGrouping()
      expectTrue(copyID != id)
      let copy = try require(document.videoComponent(copyID, as: type))
      if case .screenCaptureVideo(let flexible) = copy.wrapped {
        expectEqual(flexible.width, 1280)
        expectEqual(flexible.height, 720)
      }
      expectEqual(copy.hidesCursor, true)
      expectEqual(copy.displayName, "Copy")
      undo.beginUndoGrouping()
      WorkspaceResourceDeletion.delete(id, kind: .videoComponent, from: document, undoManager: undo)
      undo.endUndoGrouping()
      expectTrue(document.videoComponent(id, as: type) == nil)
      undo.undo()
      expectTrue(document.videoComponent(id, as: type) != nil)
      undo.redo()
      expectEqual(document.workspaceDefinition.videoComponents.compactMap(\.internalID), [copyID])
    }

    @Test("LUB-1048.33: Inspectors edit video components through one shared path")
    func videoComponentEditsShareOnePath() throws {
      let document = WorkspaceDocument()
      document.editWorkspace(undoManager: nil) {
        $0.definition.videoComponents = [
          WorkspaceResourceFactory.makeSolidColor(id: 11, name: "Fill")
        ]
      }
      let undo = UndoManager()
      undo.groupsByEvent = false
      func edit(_ id: Int64, _ name: String) {
        undo.beginUndoGrouping()
        document.editVideoComponent(
          id, as: Ldtx_Workspace_V4_FillSolidColorComponent.self, undoManager: undo
        ) { $0.displayName = name }
        undo.endUndoGrouping()
      }

      edit(11, "Renamed")
      expectEqual(
        document.videoComponent(11, as: Ldtx_Workspace_V4_FillSolidColorComponent.self)?
          .displayName, "Renamed")
      expectTrue(undo.canUndo)
      undo.undo()
      expectTrue(!undo.canUndo)

      // An unchanged component records no step: with no group open, registering one would
      // fail loudly. A missing component is reported.
      document.editVideoComponent(
        11, as: Ldtx_Workspace_V4_FillSolidColorComponent.self, undoManager: undo
      ) { $0.displayName = "Fill" }
      expectTrue(!undo.canUndo)
      edit(99, "Missing")
      expectEqual(document.operationErrors.count, 1)

      document.isOutputActive = true
      edit(11, "During output")
      expectEqual(
        document.videoComponent(11, as: Ldtx_Workspace_V4_FillSolidColorComponent.self)?
          .displayName, "Fill")
    }

    @Test("LUB-1047: Apply is immediate and snapshot preserves later edits")
    func applyIsImmediateAndSnapshotPreservesLaterEdits() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let saved = root.appendingPathComponent("Saved/11/Model.mlmodel")
      let chosen = root.appendingPathComponent("Pending/Model.mlpackage")
      try FileManager.default.createDirectory(
        at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data([1]).write(to: saved)
      try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
      try Data("{}".utf8).write(to: chosen.appendingPathComponent("Manifest.json"))
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      document.isSidebarVisible = false
      document.visionResults[7] = "Live result"
      var incoming = document.workspace
      incoming.definition.displayName = "Canonical read"
      incoming.visionModels[11] = saved
      try await document.apply(snapshot: incoming, previous: nil)
      expectEqual(document.workspace, incoming)
      expectEqual(document.workspaceSnapshot, incoming)
      expectTrue(!undo.canUndo)
      expectTrue(!document.isSidebarVisible)
      expectEqual(document.visionResults[7], "Live result")
      undo.beginUndoGrouping()
      document.editWorkspace(undoManager: undo) {
        $0.definition.displayName = "Local edit after reading"
        $0.outputSettings.recordingEnabled = true
        $0.visionModels[15] = chosen
      }
      undo.endUndoGrouping()
      let pending = document.workspace
      let captured = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      var capturedSources = captured
      capturedSources.visionModels = pending.visionModels
      expectEqual(capturedSources, pending)
      // The snapshot references copies outside the package, not the chosen files.
      for (id, source) in pending.visionModels {
        let copy = try require(captured.visionModels[id])
        expectTrue(copy.path.hasPrefix(document.modelCacheURL.path))
        expectEqual(copy.lastPathComponent, source.lastPathComponent)
      }
      expectEqual(document.workspace, pending)
      expectEqual(document.workspaceSnapshot, incoming)
      undo.undo()
      expectEqual(document.workspace, incoming)
      expectEqual(document.workspaceSnapshot, incoming)
      undo.redo()
      expectEqual(document.workspace, pending)
      expectEqual(document.workspaceSnapshot, incoming)
    }

    @Test("LUB-1047: Unchanged persisted confirmation does not notify or replace pending edits")
    func unchangedPersistedConfirmationDoesNotNotifyOrReplacePendingEdits() {
      let document = WorkspaceDocument()
      let saved = document.workspace
      document.confirmPersistedWorkspace(saved)
      document.editWorkspace(undoManager: nil) { $0.outputSettings.recordingEnabled = true }
      let pending = document.workspace
      let changed = Mutex(false)
      withObservationTracking {
        _ = document.workspaceSnapshot
      } onChange: {
        changed.withLock { $0 = true }
      }
      document.confirmPersistedWorkspace(saved)
      expectTrue(!changed.withLock { $0 })
      expectEqual(document.workspace, pending)
      var nextSave = saved
      nextSave.definition.displayName = "New canonical content"
      document.confirmPersistedWorkspace(nextSave)
      expectTrue(changed.withLock { $0 })
      expectEqual(document.workspaceSnapshot, nextSave)
      expectEqual(document.workspace, pending)
    }

    @Test("LUB-1031: First edit uses the supplied manager without connection setup")
    func firstEditUsesTheSuppliedManagerWithoutConnectionSetup() {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      let original = document.workspace
      undo.beginUndoGrouping()
      document.editWorkspace(undoManager: undo) { $0.definition.displayName = "First input" }
      undo.endUndoGrouping()
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(undo.canRedo)
      undo.redo()
      expectEqual(document.workspace.definition.displayName, "First input")
    }

    @Test("LUB-1031: Reverse registration uses the manager executing undo")
    func reverseRegistrationUsesTheManagerExecutingUndo() {
      let document = WorkspaceDocument()
      let originalManager = UndoManager()
      originalManager.groupsByEvent = false
      let otherManager = UndoManager()
      otherManager.groupsByEvent = false
      let original = document.workspace
      originalManager.beginUndoGrouping()
      document.editWorkspace(undoManager: originalManager) { $0.definition.displayName = "Edited" }
      originalManager.endUndoGrouping()
      let edited = document.workspace
      // There is no stored connection to redirect the inverse operation.
      originalManager.undo()
      expectEqual(document.workspace, original)
      expectTrue(originalManager.canRedo)
      expectTrue(!otherManager.canUndo)
      originalManager.redo()
      expectEqual(document.workspace, edited)
      expectTrue(originalManager.canUndo)
      originalManager.undo()
      expectEqual(document.workspace, original)
    }

    @Test("LUB-1031: No op preserves redo and new edit invalidates it")
    func noOpPreservesRedoAndNewEditInvalidatesIt() {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false

      undo.beginUndoGrouping()
      document.editWorkspace(undoManager: undo) { $0.definition.displayName = "First" }
      undo.endUndoGrouping()
      undo.undo()
      expectTrue(undo.canRedo)
      document.editWorkspace(undoManager: undo) {
        $0.definition.displayName = document.workspace.definition.displayName
      }
      expectTrue(!undo.canUndo)
      expectTrue(undo.canRedo)
      undo.beginUndoGrouping()
      document.editWorkspace(undoManager: undo) { $0.definition.displayName = "Second" }
      undo.endUndoGrouping()
      expectTrue(undo.canUndo)
      expectTrue(!undo.canRedo)
    }

    @Test("LUB-1031: Throwing edit does not change content or history")
    func throwingEditDoesNotChangeContentOrHistory() {
      enum Failure: Error { case invalid }
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      do {
        try document.editWorkspace(undoManager: undo) {
          $0.definition.displayName = "Incomplete"
          throw Failure.invalid
        }
        Issue.record("The mutation must throw")
      } catch {}
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
    }

    @Test("LUB-1031: Document does not open or close undo groups")
    func documentDoesNotOpenOrCloseUndoGroups() {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      undo.beginUndoGrouping()
      let level = undo.groupingLevel
      document.editWorkspace(undoManager: undo) { $0.definition.displayName = "One" }
      document.editWorkspace(undoManager: undo) { $0.outputSettings.recordingEnabled = true }
      expectEqual(undo.groupingLevel, level)
      undo.endUndoGrouping()
      let edited = document.workspace
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
      undo.redo()
      expectEqual(document.workspace, edited)
    }

    @Test("LUB-1031: Manager is not retained by the document or its undo handler")
    func managerIsNotRetainedByTheDocumentOrItsUndoHandler() {
      let document = WorkspaceDocument()
      weak var releasedManager: UndoManager?
      do {
        let undo = UndoManager()
        releasedManager = undo
        undo.groupsByEvent = false

        undo.beginUndoGrouping()
        document.editWorkspace(undoManager: undo) { $0.definition.displayName = "Edited" }
        undo.endUndoGrouping()
      }
      expectTrue(releasedManager == nil)
    }

    @Test("LUB-1031: Deletion is one undo for definition and both canvas preferences")
    func deletionIsOneUndoForDefinitionAndBothCanvasPreferences() {
      let document = WorkspaceDocument(
        definition: .with {
          $0.videoComponents = [
            .with { $0.videoComponent = .vfxSource(.with { $0.internalID = 7 }) }
          ]
          $0.canvasConfiguration = .with {
            $0.ptsMasterVfxSourceInternalID = 7
          }
        },
        preferences: .with {
          $0.landscapeProgramPreferences[1] = .with { $0.videoLayerInternalIds = [7] }
          $0.portraitProgramPreferences[2] = .with { $0.videoLayerInternalIds = [7] }
        })
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      undo.beginUndoGrouping()
      WorkspaceResourceDeletion.delete(7, kind: .videoComponent, from: document, undoManager: undo)
      undo.endUndoGrouping()
      let deleted = document.workspace
      expectTrue(deleted.definition.videoComponents.isEmpty)
      expectTrue(deleted.definition.canvasConfiguration?.ptsMasterVfxSourceInternalID == nil)
      expectEqual(deleted.preferences.landscapeProgramPreferences[1]?.videoLayerInternalIds, [])
      expectEqual(deleted.preferences.portraitProgramPreferences[2]?.videoLayerInternalIds, [])
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
      undo.redo()
      expectEqual(document.workspace, deleted)
    }

    @Test("LUB-1031: One edit restores all content without restoring UI state")
    func oneEditRestoresAllContentWithoutRestoringUIState() {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      undo.beginUndoGrouping()
      document.editWorkspace(undoManager: undo) {
        $0.definition.displayName = "Edited"
        $0.preferences.audioChannelGainsDecibels[7] = .with { $0.set(num: -12, den: 1) }
        $0.outputSettings.recordingEnabled = true
        $0.visionModels[7] = URL(fileURLWithPath: "/tmp/one-edit.mlpackage")
      }
      undo.endUndoGrouping()
      let edited = document.workspace
      document.isSidebarVisible = false
      document.visionResults[7] = "Live result"
      expectTrue(undo.canUndo)
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
      expectTrue(!document.isSidebarVisible)
      expectEqual(document.visionResults[7], "Live result")
      expectTrue(undo.canRedo)
      undo.redo()
      expectEqual(document.workspace, edited)
    }

    @Test("LUB-1047: Reading does not create undo and snapshot does not publish content")
    func readingDoesNotCreateUndoAndSnapshotDoesNotPublishContent() async throws {
      let document = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false

      var loaded = document.workspace
      loaded.definition.displayName = "Loaded"
      try await document.apply(snapshot: loaded, previous: nil)
      expectEqual(document.workspace, loaded)
      expectTrue(!undo.canUndo)
      undo.beginUndoGrouping()
      document.editingBinding(\.definition, undoManager: undo).wrappedValue.displayName =
        "Edited after read"
      undo.endUndoGrouping()
      expectTrue(undo.canUndo)
      let captured = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectEqual(captured, document.workspace)
      expectEqual(document.workspaceSnapshot, loaded)
      expectTrue(document.workspaceSnapshot != captured)
      undo.undo()
      expectEqual(document.workspace, loaded)
    }

    @Test("LUB-1031: Model choice registers one undo for identifier and asset")
    func modelChoiceRegistersOneUndoForIdentifierAndAsset() throws {
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
        $0.visions = [.with { $0.vision = .ldtxSceneDetectorVision(.with { $0.internalID = 1 }) }]
      }
      let document = WorkspaceDocument(definition: definition)
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      let model = URL(fileURLWithPath: "/tmp/model-choice.mlpackage")
      undo.beginUndoGrouping()
      document.setVisionModelURL(model, for: 1, undoManager: undo)
      undo.endUndoGrouping()
      let selected = document.workspace
      guard case .ldtxSceneDetectorVision(let vision) = selected.definition.visions[0].vision else {
        Issue.record("Missing classifier")
        return
      }
      let id = try require(vision.modelInternalID)
      expectTrue(id > 0)
      expectEqual(selected.visionModels[id], model)
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
      undo.redo()
      expectEqual(document.workspace, selected)
    }

    @Test("LUB-1031: Image choice registers one undo and never reuses a model ID")
    func imageChoiceRegistersOneUndoWithItsOwnID() throws {
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
        $0.videoComponents = [.with { $0.videoComponent = .image(.with { $0.internalID = 1 }) }]
        $0.visions = [.with { $0.vision = .ldtxSceneDetectorVision(.with { $0.internalID = 2 }) }]
      }
      let document = WorkspaceDocument(definition: definition)
      document.setVisionModelURL(
        URL(fileURLWithPath: "/tmp/model-choice.mlmodel"), for: 2, undoManager: nil)
      let undo = UndoManager()
      undo.groupsByEvent = false

      let original = document.workspace
      let image = URL(fileURLWithPath: "/tmp/image-choice.png")
      undo.beginUndoGrouping()
      document.setImageURL(image, for: 1, undoManager: undo)
      undo.endUndoGrouping()
      let selected = document.workspace
      guard case .image(let component) = selected.definition.videoComponents[0].videoComponent
      else {
        Issue.record("Missing Image")
        return
      }
      let id = try require(component.imageInternalID)
      expectTrue(id > 0)
      expectTrue(selected.visionModels[id] == nil)
      expectEqual(selected.images[id], image)
      document.setImageURL(image, for: 1, undoManager: undo)
      expectEqual(document.workspace, selected)
      undo.undo()
      expectEqual(document.workspace, original)
      expectTrue(!undo.canUndo)
      undo.redo()
      expectEqual(document.workspace, selected)
    }
  }
}

extension AppUIComponentTestSuite.Shard2 {
  @Suite("Workspace snapshot writing without a represented editor", .serialized)
  @MainActor
  struct WorkspaceDocumentWritingIntegrationTestSuite {
    @Test("LUB-1047: Staging write preserves canonical output inputs")
    func stagingWritePreservesCanonicalOutputInputs() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let canonicalURL = root.appendingPathComponent("Canonical.ldtxworkspace")
      let stagedURL = root.appendingPathComponent("Staged.ldtxworkspace")
      let document = WorkspaceDocument()
      try WorkspaceBundleWriterV4().write(document.workspace, to: canonicalURL)
      let canonical = try WorkspaceBundleReaderV4(at: canonicalURL).read()
      try await document.apply(snapshot: canonical, previous: nil)
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { document.workspace },
        replaceWorkspace: { document.replaceEditingWorkspace($0, undoManager: nil) },
        url: canonicalURL)
      try persistence.adoptRuntimeWorkspace(canonical)
      document.editWorkspace(undoManager: nil) { $0.definition.displayName = "Unwritten edit" }
      let captured = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      let progress = ProgressManager(totalCount: 1)
      try await WorkspaceDocument.Writer().write(
        snapshot: captured, to: stagedURL, previous: nil,
        progress: progress.subprogress(assigningCount: 1))
      expectEqual(captured.definition.displayName, "Unwritten edit")
      try expectEqual(WorkspaceBundleReaderV4(at: stagedURL).read(), captured)
      expectEqual(document.workspace, captured)
      expectEqual(document.workspaceSnapshot, canonical)
      expectEqual(persistence.persistedWorkspace, canonical)
      expectEqual(persistence.runtimeWorkspace, canonical)
      try expectEqual(WorkspaceBundleReaderV4(at: canonicalURL).read(), canonical)
      expectEqual(document.recordingState, .idle)
      expectTrue(!document.isOutputActive)
    }

    @Test(
      "LUB-1047: Writer retains later edits and does not publish persistence",
      arguments: [false, true], [false, true])
    func writerRetainsLaterEditsAndDoesNotPublishPersistence(
      fail: Bool, hasCanonicalRead: Bool
    ) async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let document = WorkspaceDocument()
      let loaded = document.workspace
      expectTrue(document.workspaceSnapshot == nil)
      if hasCanonicalRead { try await document.apply(snapshot: loaded, previous: nil) }
      let canonicalBeforeWriting = document.workspaceSnapshot
      expectEqual(canonicalBeforeWriting, (hasCanonicalRead ? loaded : nil))
      document.editWorkspace(undoManager: nil) { $0.definition.displayName = "Captured" }
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectEqual(document.workspaceSnapshot, canonicalBeforeWriting)
      document.editWorkspace(undoManager: nil) { $0.definition.displayName = "Later edit" }
      let destination: URL
      if fail {
        let blocker = root.appendingPathComponent("File")
        try Data([1]).write(to: blocker)
        destination = blocker.appendingPathComponent("Impossible.ldtxworkspace")
      } else {
        destination = root.appendingPathComponent("Saved.ldtxworkspace")
      }
      let progress = ProgressManager(totalCount: 1)
      do {
        try await WorkspaceDocument.Writer().write(
          snapshot: snapshot, to: destination, previous: nil,
          progress: progress.subprogress(assigningCount: 1))
        expectTrue(!fail)
        try expectEqual(
          WorkspaceBundleReaderV4(at: destination).read().definition.displayName, "Captured")
      } catch {
        expectTrue(fail)
      }
      expectEqual(document.workspace.definition.displayName, "Later edit")
      expectEqual(document.workspaceSnapshot, canonicalBeforeWriting)
      expectEqual(snapshot.definition.displayName, "Captured")
    }
  }
}
