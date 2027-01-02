// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXCapture
import LDTXCorelibs
@testable import LDTXProgramRuntime
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite @MainActor
  struct WorkspaceActionIntegrationTestSuite {
    @Test("LUB-1085: Named output commands cannot turn into a different operation")
    func outputMenuCommands() async {
      final class SavedWorkspace: WorkspaceDocumentContext {
        let fileURL: URL? = URL(fileURLWithPath: "/tmp/OutputMenu.ldtxworkspace")
      }
      let document = WorkspaceDocument()
      let workspace = WorkspaceAppletCoordinator(document: document)
      let saved = SavedWorkspace()
      let commands = WorkspaceOutputCommand.allCases
      expectEqual(
        commands.map(\.rawValue), ["Start Output", "Pause Output", "Resume Output", "Stop Output"])
      expectTrue(commands.allSatisfy { !$0.isEnabled(in: nil) })
      expectTrue(commands.allSatisfy { !$0.isEnabled(in: workspace) })
      workspace.workspaceDocument = saved
      let cases: [(WorkspaceRecordingState, [WorkspaceOutputCommand])] = [
        (.idle, [.start]), (.starting, [.stop]), (.recording, [.pause, .stop]),
        (.pausing, []), (.paused, [.resume, .stop]), (.stopping, []), (.failed("test"), [.start]),
      ]
      withExtendedLifetime(saved) {
        for (state, enabled) in cases {
          document.recordingState = state
          expectEqual(commands.filter { $0.isEnabled(in: workspace) }, enabled)
        }
      }
      document.recordingState = .idle
      document.isInspectorVisible = false
      document.inspectorSelector = .workspaceCanvas
      workspace.showOutputStatus()
      expectTrue(document.isInspectorVisible)
      expectTrue(document.requestsOutputStatus)
      expectEqual(document.inspectorSelector, .workspaceOutput)
      expectEqual(document.recordingState, .idle)
      await workspace.shutdown()
      expectTrue(!workspace.canShowOutputStatus)
      expectTrue(commands.allSatisfy { !$0.isEnabled(in: workspace) })
    }

    @Test(.timeLimit(.minutes(1)))
    func explicitCutRetryRecoversStalledCommandQueue() async {
      let coordinator = WorkspaceAppletCoordinator(document: WorkspaceDocument())
      let initial = await coordinator.transactionalCommands.submit(.cutRecording) {
        throw NSError(domain: "cut-fixture", code: 1)
      }
      guard case .failed = initial else {
        Issue.record("The first Cut should stall after an operation failure")
        return
      }
      expectTrue(coordinator.transactionalCommands.isStalled)

      var retried = false
      let retry = await coordinator.cutRecording(using: { retried = true })
      guard case .succeeded = retry else {
        Issue.record("An explicit Cut retry should reopen the stalled command queue")
        return
      }
      expectTrue(retried)
      expectTrue(!coordinator.transactionalCommands.isStalled)
      await coordinator.shutdown()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func stopOrCloseSupersedesCutWaitingBehindAnotherCommand(closing: Bool) async {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      var release: CheckedContinuation<Void, Never>?
      var cutExecuted = false
      let preceding = Task {
        await coordinator.transactionalCommands.submit(.switchProgram) {
          await withCheckedContinuation { release = $0 }
        }
      }
      while release == nil { await Task.yield() }
      let cut = Task {
        await coordinator.cutRecording { cutExecuted = true }
      }
      while !coordinator.transactionalCommands.contains(.cutRecording) { await Task.yield() }
      let finish = Task {
        if closing {
          _ = await coordinator.closeWorkspace()
        } else {
          await coordinator.stopOutput()
        }
      }
      while closing
        ? !coordinator.isClosing
        : !coordinator.transactionalCommands.contains(.stopOutputSession)
      { await Task.yield() }
      release?.resume()
      _ = await preceding.value
      guard case .succeeded = await cut.value else {
        Issue.record("Superseded Cut must not stall the following Stop/Close")
        return
      }
      await finish.value
      expectTrue(!cutExecuted)
      expectTrue(!coordinator.transactionalCommands.isStalled)
      if !closing { await coordinator.shutdown() }
      expectTrue(document.isClosed)
    }

    @MainActor
    private final class Screen: ScreenVideoTarget, ScreenVideoStream {
      let id: Int64
      let failsOnStop: Bool
      var stops = 0
      var receive: (@Sendable (ScreenVideoEvent) -> Void)?
      init(_ id: Int64, failsOnStop: Bool = false) {
        self.id = id
        self.failsOnStop = failsOnStop
      }
      func makeStream(
        settings: ScreenVideoSettings, receive: @escaping @Sendable (ScreenVideoEvent) -> Void
      ) throws -> any ScreenVideoStream {
        self.receive = receive
        return self
      }
      func start() async throws {}
      func stop() async throws {
        stops += 1
        if failsOnStop {
          throw NSError(
            domain: "ScreenStop", code: Int(id),
            userInfo: [NSLocalizedDescriptionKey: "Failed to stop screen \(id)"])
        }
      }
    }

    @Test(
      "LUB-1087: Removing a screen through history retires only that input immediately",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func screenRemovalThroughHistory(redoDelete: Bool) async throws {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let history = UndoManager()
      history.groupsByEvent = false
      let type = Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self
      let kept = Screen(
        try require(document.addScreenCapture(type, name: "Kept", undoManager: nil)))
      history.beginUndoGrouping()
      let id = try require(document.addScreenCapture(type, name: "Remove", undoManager: history))
      history.endUndoGrouping()
      let removed = Screen(id)
      let pool = coordinator.windowRuntime.screenCaptures
      pool.synchronize(document.workspaceDefinition)
      if redoDelete {
        history.beginUndoGrouping()
        expectTrue(
          WorkspaceResourceDeletion.delete(
            id, kind: .videoComponent, from: document, undoManager: history))
        history.endUndoGrouping()
        history.undo()
      }
      for screen in [kept, removed] {
        pool.start(screen, for: screen.id)
        while pool.state(for: screen.id) == .starting { await Task.yield() }
        expectEqual(pool.state(for: screen.id), .capturing)
      }
      if redoDelete { history.redo() } else { history.undo() }
      expectEqual(pool.state(for: id), .unselected)
      expectEqual(pool.state(for: kept.id), .capturing)
      // Restore the definition in the same turn, before queued callbacks can run.
      if redoDelete { history.undo() } else { history.redo() }
      expectEqual(pool.state(for: id), .unselected)
      expectEqual(pool.state(for: kept.id), .capturing)
      expectEqual(kept.stops, 0)
      await coordinator.shutdown()
      expectEqual(removed.stops, 1)
    }

    @Test(
      "LUB-1047: Defer external screen removal until output ends",
      .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func screenRemovalDuringOutput(restored: Bool, reusesID: Bool) async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      let program = try require(document.workspaceDefinition.programs.first?.internalID)
      let other = WorkspaceInternalIDGenerator.shared.next(in: document.workspace)
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs.append(
          .with {
            $0.internalID = other
            $0.displayName = "Other"
          })
        for key in [program, other] {
          workspace.preferences.landscapeProgramPreferences[key] = .with {
            $0.videoLayerInternalIds = [id]
          }
          workspace.preferences.portraitProgramPreferences[key] = .with {
            $0.videoLayerInternalIds = [id]
            $0.videoLayerHidden[id] = true
          }
        }
      }
      try await saveWorkspaceDocument(document, to: url)
      let original = try require(document.workspaceSnapshot)
      let pool = document.controller.windowRuntime.screenCaptures
      let screen = Screen(id)
      pool.start(screen, for: id)
      while pool.state(for: id) == .starting {
        try Task.checkCancellation()
        await Task.yield()
      }
      expectEqual(pool.state(for: id), .capturing)

      document.controller.recordingSession.state = .recording
      // Live edits after Start must survive even if the external writer never saw them.
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[program]?.videoLayerHidden[id] = true
        workspace.preferences.portraitProgramPreferences[program]?.videoLayerHidden[id] = nil
        workspace.preferences.portraitProgramPreferences[program]?.videoLayerTransforms[id] = .with
        {
          $0.leftInset = .with { $0.set(num: 1, den: 4) }
          $0.scaleY = .with { $0.set(num: 1, den: 2) }
        }
        workspace.preferences.landscapeProgramPreferences[other]?.videoLayerTransforms[id] = .with {
          $0.topInset = .with { $0.set(num: 1, den: 8) }
          $0.translationX = .with { $0.set(num: 1, den: 5) }
        }
      }
      let runtime = document.controller.windowRuntime
      runtime.updateRuntimes()
      let live = document.workspacePreferences
      expectEqual(runtime.preferences, live)
      var removed = original
      if reusesID {
        // The replacement keeps the same layer lists, but has none of the live edits.
        removed.definition.videoComponents = [
          .with {
            $0.videoComponent = .solidColorFill(
              .with {
                $0.internalID = id
                $0.displayName = "Replacement"
                $0.extendedSrgbColor = .with { $0.alpha = 1 }
              })
          }
        ]
      } else {
        try removed.removeResource(id, kind: .videoComponent)
      }
      try WorkspaceBundleWriterV4().write(removed, to: url)
      try await document.apply(snapshot: removed, previous: original)
      await document.refreshTestPersistedWorkspace()
      expectEqual(document.workspaceDefinition.videoComponents, removed.definition.videoComponents)
      expectEqual(document.workspacePreferences, removed.preferences)
      expectEqual(runtime.preferences, live)
      expectEqual(pool.state(for: id), .capturing)
      if restored {
        try WorkspaceBundleWriterV4().write(original, to: url)
        try await document.apply(snapshot: original, previous: removed)
        expectEqual(runtime.preferences, original.preferences)
      }
      expectEqual(screen.stops, 0)

      document.controller.recordingSession.state = .idle
      expectEqual(pool.state(for: id), restored ? .capturing : .unselected)
      await document.refreshTestPersistedWorkspace()
      expectEqual(pool.state(for: id), restored ? .capturing : .unselected)
      expectEqual(pool.savedSettings(for: id) != nil, restored)
      expectEqual(runtime.preferences, restored ? original.preferences : removed.preferences)
      await document.shutdown()
      expectEqual(screen.stops, 1)
    }

    @Test("LUB-1087: A reloaded Custom screen scales from its live pixels", .timeLimit(.minutes(1)))
    func screenFrameAfterSizeReload() async throws {
      let fixture = VideoLayersTestFixture(ids: [2])
      let document = fixture.state
      var screen = Ldtx_Workspace_V4_ScreenCaptureVideoComponent.with {
        $0.internalID = 2
        $0.width = 960
        $0.height = 540
      }
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents[0].videoComponent = .screenCaptureVideo(screen)
      }
      let original = document.workspace
      document.confirmPersistedWorkspace(original)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let editor = VideoLayersEditorState(
        document: document, appletData: fixture.data, target: .landscape,
        screenResolution: { coordinator.screenCaptureStatus($0)?.resolution })
      editor.selectedLayerID = 2
      let pool = coordinator.windowRuntime.screenCaptures
      let source = Screen(2)
      pool.start(source, for: 2)
      while pool.state(for: 2) == .starting {
        try Task.checkCancellation()
        await Task.yield()
      }
      var pixelBuffer: CVPixelBuffer?
      let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
      ]
      CVPixelBufferCreate(
        nil, 960, 540, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        attributes as CFDictionary, &pixelBuffer)
      let image = try require(pixelBuffer)
      for (key, value) in [
        (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
        (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
        (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
      ] {
        CVBufferSetAttachment(image, key, value, .shouldPropagate)
      }
      try require(source.receive)(.frame(image, .zero))
      while pool.state(for: 2) == .capturing && pool.resolution(for: 2) == nil {
        try Task.checkCancellation()
        await Task.yield()
      }
      coordinator.recordingSession.state = .recording
      var updated = original
      screen.width = 1920
      screen.height = 1080
      updated.definition.videoComponents[0].videoComponent = .screenCaptureVideo(screen)
      try await document.apply(snapshot: updated, previous: original)
      expectEqual(pool.resolution(for: 2), CGSize(width: 960, height: 540))
      let live = try require(editor.selectedFrame)
      expectEqual(live.rect.size, CGSize(width: 0.5, height: 0.5))
      editor.commitSelectedFrame(
        live.resized(corner: .bottomRight, to: CGPoint(x: 0.375, y: 0.375), keepsAspectRatio: false)
      )
      let applied = coordinator.windowRuntime.preferences.landscapeProgramPreferences[100]?
        .videoLayerTransforms[2]
      expectEqual(applied?.scaleX?.double, 0.75)
      expectEqual(applied?.scaleY?.double, 0.75)

      pool.stop(2)
      expectEqual(editor.selectedFrame?.rect.size, CGSize(width: 0.75, height: 0.75))
      coordinator.recordingSession.state = .idle
      await coordinator.shutdown()
    }

    @Test("LUB-1047: Layer moves reach output after a reload reuses a screen ID")
    func reorderAfterScreenReplacement() async throws {
      let fixture = VideoLayersTestFixture()
      let document = fixture.state
      let replacement = document.workspace
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.videoComponents[0].videoComponent = .screenCaptureVideo(
          .with { $0.internalID = 1 })
        workspace.preferences.landscapeProgramPreferences[100]?.videoLayerHidden[1] = true
      }
      let original = document.workspace
      document.confirmPersistedWorkspace(original)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let runtime = coordinator.windowRuntime
      coordinator.recordingSession.state = .recording
      try await document.apply(snapshot: replacement, previous: original)
      let editor = fixture.editor
      editor.selectedLayerID = 2
      editor.moveSelectedLayer(.forward)
      expectEqual(editor.layerIDs, [1, 3, 2])
      let active = runtime.preferences.landscapeProgramPreferences[100]
      expectEqual(active?.videoLayerInternalIds, [1, 3, 2])
      expectEqual(active?.videoLayerHidden[1], true)

      editor.selectedLayerID = 1
      editor.moveSelectedLayer(.toFront)
      expectEqual(editor.layerIDs, [3, 2, 1])
      expectEqual(runtime.preferences.landscapeProgramPreferences[100], active)
      coordinator.recordingSession.state = .idle
      expectEqual(runtime.preferences, document.workspacePreferences)
      await coordinator.shutdown()
    }

    @Test(
      "LUB-1047: A failed Stop or Pause retires removed screens even when reconstruction stalls",
      .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func screenRemovalOnFailedStop(restored: Bool, pausing: Bool) async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let type = Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self
      let screen = Screen(
        try require(document.addScreenCapture(type, name: "Game", undoManager: nil)))
      let kept = Screen(
        try require(document.addScreenCapture(type, name: "Kept", undoManager: nil)))
      let original = document.workspace
      document.confirmPersistedWorkspace(original)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pool = coordinator.windowRuntime.screenCaptures
      for target in [screen, kept] {
        pool.start(target, for: target.id)
        while pool.state(for: target.id) == .starting {
          try Task.checkCancellation()
          await Task.yield()
        }
        expectEqual(pool.state(for: target.id), .capturing)
      }
      coordinator.recordingSession.state = .recording
      var removed = original
      try removed.removeResource(screen.id, kind: .videoComponent)
      try await document.apply(snapshot: removed, previous: original)
      if restored { try await document.apply(snapshot: original, previous: removed) }
      expectEqual(pool.state(for: screen.id), .capturing)
      let failure = NSError(
        domain: "Finalization", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Recording failed to finalize."])
      coordinator.recordingSession.recordFailure(failure, phase: .recordingFinalization)
      if pausing {
        await coordinator.pauseOutput()
      } else {
        await coordinator.stopOutput()
      }
      expectTrue(coordinator.transactionalCommands.isStalled)
      expectEqual(document.outputFailureMessage, failure.localizedDescription)
      expectEqual(pool.state(for: screen.id), restored ? .capturing : .unselected)
      expectEqual(pool.state(for: kept.id), .capturing)
      if !restored && pool.state(for: screen.id) == .unselected {
        while screen.stops == 0 {
          try Task.checkCancellation()
          await Task.yield()
        }
      }
      expectEqual(screen.stops, restored ? 0 : 1)
      expectEqual(kept.stops, 0)
      await coordinator.shutdown()
      expectEqual(screen.stops, 1)
      expectEqual(kept.stops, 1)
    }

    @Test(
      "LUB-1087: Picker errors never add or remove a screen issue during a retry",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func screenSelectionError(previousFailure: Bool) async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Game", undoManager: nil))
      document.confirmPersistedWorkspace(document.workspace)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pane = WorkspaceContentPane(
        document: document, appletData: coordinator.appletData, peakMeter: coordinator.peakMeter,
        reportError: { Issue.record($0) }, pairedPreview: coordinator.pairedPreview,
        runtimeActions: { coordinator })
      let pool = coordinator.windowRuntime.screenCaptures
      let message = "Screen stream ended."
      let issue = WorkspaceIssue(
        id: "screen-\(id)", severity: .error, subject: "Game", message: message,
        selector: .screenCaptureVideoComponent(id))
      let expected = previousFailure ? [issue] : []
      if previousFailure {
        let screen = Screen(id)
        pool.start(screen, for: id)
        while pool.state(for: id) == .starting {
          try Task.checkCancellation()
          await Task.yield()
        }
        try require(screen.receive)(.ended(message))
        while pool.state(for: id) != .failed(message) {
          try Task.checkCancellation()
          await Task.yield()
        }
      }
      expectEqual(pane.issues, expected)
      let error = NSError(domain: "ScreenPicker", code: 1)
      var errors: [NSError] = []
      let first = try require(pool.beginSelection(id) { errors.append($0 as NSError) })
      expectEqual(pane.issues, expected)
      first(.failure(error))
      first(.failure(error))
      expectEqual(errors, [error])
      expectEqual(
        coordinator.screenCaptureStatus(id)?.state, previousFailure ? .failed(message) : .unselected
      )
      expectEqual(coordinator.screenCaptureStatus(id)?.selectionError, error.localizedDescription)
      expectEqual(pane.issues, expected)
      let retry = try require(pool.beginSelection(id) { errors.append($0 as NSError) })
      expectEqual(coordinator.screenCaptureStatus(id)?.state, .selecting)
      expectEqual(pane.issues, expected)
      retry(.success(nil))
      expectEqual(errors, [error])
      expectEqual(
        coordinator.screenCaptureStatus(id)?.state, previousFailure ? .failed(message) : .unselected
      )
      expectTrue(coordinator.screenCaptureStatus(id)?.selectionError == nil)
      expectEqual(pane.issues, expected)
      let recover = try require(pool.beginSelection(id) { errors.append($0 as NSError) })
      recover(.success(Screen(id)))
      expectEqual(coordinator.screenCaptureStatus(id)?.state, .starting)
      expectEqual(pane.issues, expected)
      while pool.state(for: id) == .starting {
        try Task.checkCancellation()
        await Task.yield()
      }
      expectEqual(coordinator.screenCaptureStatus(id)?.state, .capturing)
      expectTrue(pane.issues.isEmpty)
      await coordinator.shutdown()
    }

    @Test(
      "LUB-1087: Close admission discards picker replies before waiting for inference",
      .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func screenSelectionAtClose(changing: Bool, failure: Bool) async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      document.confirmPersistedWorkspace(document.workspace)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pool = coordinator.windowRuntime.screenCaptures
      let original = Screen(id)
      if changing {
        pool.start(original, for: id)
        while pool.state(for: id) == .starting { await Task.yield() }
      }
      let previous = pool.state(for: id)
      let reply = try require(pool.beginSelection(id) { _ in Issue.record("Late picker error") })
      var resume: CheckedContinuation<Void, Never>?
      coordinator.inferenceTask = Task { await withCheckedContinuation { resume = $0 } }
      while resume == nil { await Task.yield() }
      let closing = Task { await coordinator.closeWorkspace() }
      while !coordinator.isClosing { await Task.yield() }
      expectTrue(!pool.isSelecting(id))
      let late = Screen(id)
      if failure {
        reply(.failure(CocoaError(.fileReadNoPermission)))
      } else {
        reply(.success(late))
      }
      expectEqual(pool.state(for: id), previous)
      expectTrue(pool.selectionErrors[id] == nil)
      expectEqual(original.stops, 0)
      resume?.resume()
      guard case .succeeded = await closing.value else {
        Issue.record("Close failed")
        return
      }
      expectTrue(late.receive == nil)
      expectEqual(original.stops, changing ? 1 : 0)
    }

    @Test("LUB-1087: Rejecting Close leaves the pending screen selection active")
    func rejectedCloseKeepsSelection() async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      document.confirmPersistedWorkspace(document.workspace)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pool = coordinator.windowRuntime.screenCaptures
      let reply = try require(pool.beginSelection(id) { _ in Issue.record("Unexpected failure") })
      coordinator.recordingSession.state = .recording
      guard case .rejected = await coordinator.closeWorkspace() else {
        Issue.record("Close should have been rejected")
        return
      }
      expectTrue(pool.isSelecting(id))
      reply(.success(nil))
      expectTrue(!pool.isSelecting(id))
      coordinator.recordingSession.state = .idle
      await coordinator.shutdown()
    }

    @Test(
      "LUB-1087: An external removal invalidates only the outstanding picker response",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func screenSelectionDuringReload(changing: Bool) async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      let original = document.workspace
      document.confirmPersistedWorkspace(original)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pool = coordinator.windowRuntime.screenCaptures
      let screen = Screen(id)
      if changing {
        pool.start(screen, for: id)
        while pool.state(for: id) == .starting {
          try Task.checkCancellation()
          await Task.yield()
        }
      }
      let previous = pool.state(for: id)
      expectEqual(previous, changing ? .capturing : .unselected)
      coordinator.recordingSession.state = .recording
      let answer = try require(pool.beginSelection(id) { _ in Issue.record("Obsolete failure") })
      expectTrue(pool.isSelecting(id))
      var removed = original
      try removed.removeResource(id, kind: .videoComponent)
      try await document.apply(snapshot: removed, previous: original)
      expectTrue(!pool.isSelecting(id))
      expectEqual(pool.state(for: id), previous)
      expectTrue(!coordinator.selectScreenContent(id))
      try await document.apply(snapshot: original, previous: removed)
      answer(.success(Screen(id)))
      expectEqual(pool.state(for: id), previous)
      let retry = try require(pool.beginSelection(id) { _ in Issue.record("Unexpected failure") })
      try await document.apply(snapshot: removed, previous: original)
      retry(.failure(CocoaError(.fileReadNoPermission)))
      expectTrue(pool.selectionErrors[id] == nil)
      expectEqual(pool.state(for: id), previous)
      expectEqual(screen.stops, 0)
      coordinator.recordingSession.state = .idle
      await coordinator.shutdown()
      expectEqual(screen.stops, changing ? 1 : 0)
    }

    @Test(
      "LUB-1087: A failed screen retained only for output remains in Content issues",
      .timeLimit(.minutes(1)))
    func screenFailureDuringReload() async throws {
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Game", undoManager: nil))
      let original = document.workspace
      document.confirmPersistedWorkspace(original)
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let pane = WorkspaceContentPane(
        document: document, appletData: coordinator.appletData, peakMeter: coordinator.peakMeter,
        reportError: { Issue.record($0) }, pairedPreview: coordinator.pairedPreview,
        runtimeActions: { coordinator })
      let pool = coordinator.windowRuntime.screenCaptures
      let screen = Screen(id)
      pool.start(screen, for: id)
      while pool.state(for: id) == .starting {
        try Task.checkCancellation()
        await Task.yield()
      }
      coordinator.recordingSession.state = .recording
      var removed = original
      try removed.removeResource(id, kind: .videoComponent)
      try await document.apply(snapshot: removed, previous: original)
      expectTrue(pane.issues.isEmpty)
      let message = "Screen stream ended."
      try require(screen.receive)(.ended(message))
      while pool.state(for: id) != .failed(message) {
        try Task.checkCancellation()
        await Task.yield()
      }
      let issue = WorkspaceIssue(
        id: "screen-\(id)", severity: .error, subject: "Game", message: message, selector: nil)
      expectEqual(pane.issues, [issue])
      try await document.apply(snapshot: original, previous: removed)
      expectEqual(pane.issues.map(\.id), [issue.id])
      expectEqual(pane.issues.first?.selector, .screenCaptureVideoComponent(id))
      try await document.apply(snapshot: removed, previous: original)
      expectEqual(pane.issues, [issue])
      coordinator.recordingSession.state = .idle
      expectTrue(pane.issues.isEmpty)
      await coordinator.shutdown()
    }

    @Test(
      "LUB-1087: A removed screen reports a stop failure once without failing a new capture",
      .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func removedScreenStopError(saved: Bool, restored: Bool) async throws {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let history = UndoManager()
      history.groupsByEvent = false
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: nil))
      let pool = coordinator.windowRuntime.screenCaptures
      pool.synchronize(document.workspaceDefinition)
      let removed = Screen(id, failsOnStop: true)
      pool.start(removed, for: id)
      while pool.state(for: id) == .starting { await Task.yield() }
      expectEqual(pool.state(for: id), .capturing)
      history.beginUndoGrouping()
      expectTrue(
        WorkspaceResourceDeletion.delete(
          id, kind: .videoComponent, from: document, undoManager: history))
      history.endUndoGrouping()
      // Save or restore before the queued stop can finish.
      if saved { pool.synchronize(document.workspaceDefinition) }
      if restored {
        history.undo()
        pool.synchronize(document.workspaceDefinition)
        pool.start(Screen(id), for: id)
      }
      while removed.stops == 0 || pool.state(for: id) == .starting {
        try Task.checkCancellation()
        await Task.yield()
      }
      expectEqual(pool.state(for: id), restored ? .capturing : .unselected)
      let alerts = document.operationErrors.filter { $0.domain == "ScreenStop" }
      expectEqual(alerts.map(\.code), [Int(id)])
      expectEqual(removed.stops, 1)
      await coordinator.shutdown()
      expectTrue(document.isClosed)
      expectTrue(coordinator.takeShutdownFailureForPresentation() == nil)
    }

    @Test(
      "LUB-1087: Restoring a screen cannot revive a pending selection",
      .timeLimit(.minutes(1)))
    func obsoleteScreenSelectionAfterUndo() async throws {
      var finish: ScreenVideoPicker.Completion?
      let pool = WorkspaceScreenCaptures { completion in
        finish = completion
        return true
      }
      let document = WorkspaceDocument()
      document.onScreenCaptureRemoved = { pool.stop($0) }
      let history = UndoManager()
      history.groupsByEvent = false
      history.beginUndoGrouping()
      let id = try require(
        document.addScreenCapture(
          Ldtx_Workspace_V4_ScreenCaptureVideoComponent.self, name: "Screen", undoManager: history))
      history.endUndoGrouping()
      pool.synchronize(document.workspaceDefinition)
      expectTrue(pool.select(id))
      let answer = try require(finish)
      history.undo()
      expectTrue(!pool.isSelecting(id))
      history.redo()
      let stale = Screen(id)
      answer(.success(stale))
      expectEqual(pool.state(for: id), .unselected)
      expectTrue(pool.select(id))
      expectTrue(await pool.shutdownAndWait().isEmpty)
      expectEqual(stale.stops, 0)
      await document.shutdown()
    }

    @Test(
      "LUB-1051: Screen stop errors fail Close after cleanup and reach the owner once",
      .timeLimit(.minutes(1)))
    func failedScreenStopsPreventClose() async throws {
      let document = WorkspaceDocument()
      var releases = 0
      let coordinator = WorkspaceAppletCoordinator(
        document: document, onShutdown: { releases += 1 })
      let pool = coordinator.windowRuntime.screenCaptures
      let screens = [Screen(1, failsOnStop: true), Screen(2, failsOnStop: true)]
      pool.synchronize(
        .with {
          $0.videoComponents = screens.map { screen in
            .with { $0.videoComponent = .screenCaptureVideo(.with { $0.internalID = screen.id }) }
          }
        })
      for screen in screens { pool.start(screen, for: screen.id) }
      while screens.contains(where: { pool.state(for: $0.id) == .starting }) { await Task.yield() }
      for screen in screens { expectEqual(pool.state(for: screen.id), .capturing) }

      guard case .failed(let error) = await coordinator.closeWorkspace() else {
        Issue.record("Close succeeded despite screen stop errors")
        return
      }
      expectEqual(error.domain, "ScreenStop")
      expectTrue(!document.isClosed)
      expectEqual(releases, 0)
      expectTrue(coordinator.windowRuntime.captureSessionCoordinator.isFullyStopped())
      expectTrue(coordinator.audioCoordinator.isFullyStopped())
      // The empty Workspace may already have device assignment errors.
      let alerts = document.operationErrors.filter { $0.domain == "ScreenStop" }
      expectEqual(alerts.count, 1)
      let reason = try require(alerts.first?.localizedFailureReason)
      for screen in screens { expectTrue(reason.contains("Failed to stop screen \(screen.id)")) }
      expectTrue(coordinator.takeShutdownFailureForPresentation() == nil)

      guard case .succeeded = await coordinator.closeWorkspace() else {
        Issue.record("Explicit retry should finish closing the drained Workspace")
        return
      }
      expectTrue(document.isClosed)
      expectEqual(releases, 1)
      for screen in screens { expectEqual(screen.stops, 1) }
    }

    @Test(
      "LUB-1046: Failed close presents capture and cleanup errors without retry replay",
      .timeLimit(.minutes(1)))
    func failedClosePresentsCaptureAndCleanupErrorsWithoutRetryReplay() async throws {
      let document = WorkspaceDocument()
      var releasedError: String?
      var released = false
      var coordinator: WorkspaceAppletCoordinator!
      coordinator = WorkspaceAppletCoordinator(
        document: document,
        onShutdown: {
          released = true
          releasedError = coordinator.takeShutdownFailureForPresentation()
        })
      var resume: CheckedContinuation<Void, Never>?
      let capture = Task {
        _ = try? await coordinator.captureScreenshots {
          await withCheckedContinuation { resume = $0 }
          throw NSError(
            domain: "Capture", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Screenshot write failed"])
        }
      }
      while resume == nil { await Task.yield() }
      let close = Task {
        await coordinator.closeWorkspace(afterCleanup: {
          throw NSError(
            domain: "Cleanup", code: 2,
            userInfo: [
              NSLocalizedDescriptionKey: "Cleanup failed",
              NSLocalizedRecoverySuggestionErrorKey: "Retry cleanup",
            ])
        })
      }
      while !coordinator.isClosing { await Task.yield() }
      resume?.resume()
      await capture.value
      guard case .failed(let error) = await close.value else {
        Issue.record("Expected failed close")
        return
      }
      expectEqual(error.localizedDescription, "Cleanup failed")
      expectEqual(error.localizedFailureReason?.contains("Screenshot write failed"), true)
      expectEqual(error.localizedRecoverySuggestion, "Retry cleanup")
      let displayed = try require(document.operationErrors.last)
      expectEqual(displayed.localizedFailureReason?.contains("Screenshot write failed"), true)
      expectTrue(!released)
      expectTrue(coordinator.takeShutdownFailureForPresentation() == nil)
      guard case .succeeded = await coordinator.closeWorkspace() else {
        Issue.record("Retry should close")
        return
      }
      expectTrue(released)
      expectTrue(releasedError == nil)
    }

    @Test(
      "LUB-1046: Stream deck captures belong to their workspace across focus changes",
      .timeLimit(.minutes(1)))
    func streamDeckCapturesBelongToTheirWorkspaceAcrossFocusChanges() async {
      let first = WorkspaceAppletCoordinator(document: WorkspaceDocument())
      let second = WorkspaceAppletCoordinator(document: WorkspaceDocument())
      let firstID = first.document.runtimeID
      let secondID = second.document.runtimeID
      var target = first
      var resumes: [UUID: CheckedContinuation<Void, Never>] = [:]
      let deck = WorkspaceStreamDeck(
        target: { target }, generationValidator: { $0 == 1 },
        performAction: { coordinator, _ in
          await withCheckedContinuation { resumes[coordinator.document.runtimeID] = $0 }
        })
      deck.refresh()
      let firstFrame = deck.published
      let firstCapture = Task { await deck.pressed(2, frame: firstFrame, generation: 1) }
      while resumes[firstID] == nil { await Task.yield() }
      target = second
      deck.refresh()
      expectTrue(deck.published.enabled[2])
      let secondFrame = deck.published
      var started = false
      let secondCapture = Task {
        started = true
        await deck.pressed(2, frame: secondFrame, generation: 1)
      }
      while !started { await Task.yield() }
      expectEqual(resumes.count, 2)
      target = first
      deck.refresh()
      expectTrue(!deck.published.enabled[2])
      target = second
      deck.refresh()
      expectTrue(!deck.published.enabled[2])
      resumes[firstID]?.resume()
      await firstCapture.value
      deck.refresh()
      expectTrue(!deck.published.enabled[2])
      target = first
      deck.refresh()
      expectTrue(deck.published.enabled[2])
      resumes[secondID]?.resume()
      await secondCapture.value
      target = second
      deck.refresh()
      expectTrue(deck.published.enabled[2])
      await first.shutdown()
      await second.shutdown()
    }

    @Test(
      "LUB-1046: Closing capture failures reach application owner once", .timeLimit(.minutes(1)),
      arguments: [false, true], [false, true])
    func closingCaptureFailuresReachApplicationOwnerOnce(
      distinctErrors: Bool, reverseCompletion: Bool
    ) async throws {
      let document = WorkspaceDocument()
      var releasedError: String?
      var coordinator: WorkspaceAppletCoordinator!
      coordinator = WorkspaceAppletCoordinator(
        document: document,
        onShutdown: {
          releasedError = coordinator.takeShutdownFailureForPresentation()
        })
      // A failure observed before closing belongs to the window, not a later close.
      do {
        _ = try await coordinator.captureScreenshots { throw CocoaError(.fileReadUnknown) }
      } catch { coordinator.reportError(error) }
      expectEqual(document.operationErrors.count, 1)
      expectTrue(coordinator.takeShutdownFailureForPresentation() == nil)
      var notifications = 0
      coordinator.screenshotsDidSave = { _ in notifications += 1 }
      let messages = [
        "First screenshot failed",
        distinctErrors ? "Second screenshot failed" : "First screenshot failed",
      ]
      var resumes: [CheckedContinuation<Void, Never>] = []
      var captures: [Task<Void, Never>] = []
      for message in messages {
        let capture = Task {
          do {
            _ = try await coordinator.captureScreenshots {
              await withCheckedContinuation { resumes.append($0) }
              throw NSError(
                domain: "ScreenshotTest", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
            }
          } catch {
            // Same policy as perform: closing failures go to the application owner.
            if !coordinator.isClosing { coordinator.reportError(error) }
          }
        }
        captures.append(capture)
        // Establish admission order independently of task scheduling.
        while resumes.count != captures.count { await Task.yield() }
      }
      let close = Task { await coordinator.closeWorkspace() }
      while !coordinator.isClosing { await Task.yield() }
      let completionOrder = reverseCompletion ? [1, 0] : [0, 1]
      for index in completionOrder {
        resumes[index].resume()
        await captures[index].value
      }
      guard case .succeeded = await close.value else {
        Issue.record("Cleanup should succeed")
        return
      }
      // Failures are presented in arrival order, with duplicate messages removed.
      let expectedMessages = distinctErrors ? completionOrder.map { messages[$0] } : [messages[0]]
      expectEqual(releasedError, expectedMessages.joined(separator: "\n\n"))
      expectTrue(document.operationErrors.isEmpty)
      expectTrue(coordinator.takeShutdownFailureForPresentation() == nil)
      expectEqual(notifications, 0)
      let next = WorkspaceAppletCoordinator(document: WorkspaceDocument())
      await next.shutdown()
      expectTrue(next.takeShutdownFailureForPresentation() == nil)
    }

    @Test(
      "LUB-1046: Idle shutdown waits for accepted capture", .timeLimit(.minutes(1)),
      arguments: [false, true])
    func idleShutdownWaitsForAcceptedCapture(fails: Bool) async throws {
      let document = WorkspaceDocument()
      var released = false
      let coordinator = WorkspaceAppletCoordinator(
        document: document, onShutdown: { released = true })
      var notifications = 0
      coordinator.screenshotsDidSave = { _ in notifications += 1 }
      var resume: CheckedContinuation<Void, Never>?
      let capture = Task {
        try await coordinator.captureScreenshots {
          await withCheckedContinuation { resume = $0 }
          if fails { throw CocoaError(.fileWriteUnknown) }
          return [
            WorkspaceScreenshot(
              url: URL(fileURLWithPath: "/tmp/accepted.jpg"),
              programCanvas: .landscape, capturedAt: Date())
          ]
        }
      }
      while resume == nil { await Task.yield() }
      var secondResume: CheckedContinuation<Void, Never>?
      let second = Task {
        try await coordinator.captureScreenshots {
          await withCheckedContinuation { secondResume = $0 }
          return [
            WorkspaceScreenshot(
              url: URL(fileURLWithPath: "/tmp/second.jpg"),
              programCanvas: .portrait, capturedAt: Date())
          ]
        }
      }
      while secondResume == nil { await Task.yield() }
      let shutdown = Task { await coordinator.shutdown() }
      while !coordinator.isClosing && !released { await Task.yield() }
      // Let unrelated shutdown stages finish; the accepted save remains blocked.
      try await Task.sleep(for: .seconds(1))
      expectTrue(!released)
      expectTrue(!document.isClosed)
      expectEqual(notifications, 0)
      var lateCaptureStarted = false
      do {
        _ = try await coordinator.captureScreenshots {
          lateCaptureStarted = true
          return []
        }
        Issue.record("Closing must reject new captures")
      } catch {}
      expectTrue(!lateCaptureStarted)
      resume?.resume()
      _ = await capture.result
      expectTrue(!released)
      expectEqual(notifications, (fails ? 0 : 1))
      secondResume?.resume()
      _ = await second.result
      await shutdown.value
      expectTrue(released)
      expectTrue(document.isClosed)
      expectEqual(notifications, (fails ? 1 : 2))
    }

    @Test(
      "LUB-1046: Stream deck output controls remain available during capture",
      .timeLimit(.minutes(1)), arguments: [0, 1])
    func streamDeckOutputControlsRemainAvailableDuringCapture(outputKey: Int) async {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      document.recordingState = .recording
      var actions: [WorkspaceAction] = []
      var outputResume: CheckedContinuation<Void, Never>?
      var resume: CheckedContinuation<Void, Never>?
      let deck = WorkspaceStreamDeck(
        target: { coordinator }, generationValidator: { $0 == 1 },
        performAction: {
          _, action in
          actions.append(action)
          if action == .captureScreenshots {
            await withCheckedContinuation { resume = $0 }
          } else {
            await withCheckedContinuation { outputResume = $0 }
          }
        })
      deck.refresh()
      let captureFrame = deck.published
      let capture = Task { await deck.pressed(2, frame: captureFrame, generation: 1) }
      while resume == nil { await Task.yield() }
      deck.refresh()
      let savingFrame = deck.published
      expectTrue(savingFrame.enabled[0])
      expectTrue(savingFrame.enabled[1])
      expectTrue(!savingFrame.enabled[2])
      await deck.pressed(2, frame: savingFrame, generation: 1)
      await deck.pressed(outputKey, frame: savingFrame, generation: 2)
      var wrongTarget = savingFrame
      wrongTarget.target = UUID()
      await deck.pressed(outputKey, frame: wrongTarget, generation: 1)
      expectEqual(actions, [.captureScreenshots])
      let output = Task { await deck.pressed(outputKey, frame: savingFrame, generation: 1) }
      while outputResume == nil { await Task.yield() }
      expectEqual(actions, [.captureScreenshots, outputKey == 0 ? .stopOutput : .startPauseOutput])
      resume?.resume()
      await capture.value
      deck.refresh()
      // A completed capture must not clear the overlapping output command's lock.
      expectTrue(deck.published.enabled.allSatisfy { !$0 })
      outputResume?.resume()
      await output.value
      deck.refresh()
      expectTrue(deck.published.enabled[2])
      await coordinator.shutdown()
    }

    @Test(
      "The Stream Deck reloads Web Widgets while an output action runs",
      .timeLimit(.minutes(1)))
    func streamDeckReloadsWebWidgetsWhileOutputRuns() async {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      document.recordingState = .recording
      let key = WorkspaceStreamDeck.reloadWebWidgetsKey
      var hasWebWidgets = false
      var reloads = 0
      var outputResume: CheckedContinuation<Void, Never>?
      let deck = WorkspaceStreamDeck(
        target: { coordinator }, generationValidator: { $0 == 1 },
        performAction: { _, _ in await withCheckedContinuation { outputResume = $0 } },
        hasWebWidgets: { _ in hasWebWidgets }, reloadWebWidgets: { _ in reloads += 1 })
      // Without a Web Widget the key is disabled and does nothing.
      deck.refresh()
      expectTrue(!deck.published.enabled[key])
      var forced = deck.published
      forced.enabled[key] = true
      await deck.pressed(key, frame: forced, generation: 1)
      expectEqual(reloads, 0)

      hasWebWidgets = true
      deck.refresh()
      let frame = deck.published
      let output = Task { await deck.pressed(0, frame: frame, generation: 1) }
      while outputResume == nil { await Task.yield() }
      deck.refresh()
      // Output keys wait for the running action, but reloading does not.
      expectTrue(Array(deck.published.enabled.prefix(4)).allSatisfy { !$0 })
      expectTrue(deck.published.enabled[key])
      await deck.pressed(key, frame: deck.published, generation: 1)
      expectEqual(reloads, 1)
      outputResume?.resume()
      await output.value
      await coordinator.shutdown()
    }

    @Test("LUB-1046: Success is published only after capture completes")
    func successIsPublishedOnlyAfterCaptureCompletes() async throws {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      defer { coordinator.screenshotsDidSave = nil }
      let screenshot = WorkspaceScreenshot(
        url: URL(fileURLWithPath: "/tmp/test.jpg"),
        programCanvas: .landscape, capturedAt: Date())
      var notifications: [[WorkspaceScreenshot]] = []
      coordinator.screenshotsDidSave = { notifications.append($0) }
      var resume: CheckedContinuation<Void, Never>?
      let task = Task {
        try await coordinator.captureScreenshots {
          await withCheckedContinuation { resume = $0 }
          return [screenshot]
        }
      }
      while resume == nil { await Task.yield() }
      expectTrue(notifications.isEmpty)
      resume?.resume()
      let result = try await task.value
      expectEqual(result.map(\.url), [screenshot.url])
      expectEqual(notifications.count, 1)
      expectEqual(notifications.first?.map(\.url), [screenshot.url])
      do {
        _ = try await coordinator.captureScreenshots {
          await Task.yield()
          throw CocoaError(.fileWriteUnknown)
        }
        Issue.record("A failed save must propagate its error")
      } catch { expectEqual(notifications.count, 1) }
      await coordinator.shutdown()
    }

    @Test("LUB-1046: Failed and closed capture do not publish success")
    func failedAndClosedCaptureDoNotPublishSuccess() async {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      var notifications = 0
      coordinator.screenshotsDidSave = { _ in notifications += 1 }
      document.outputFailureMessage = "Existing output failure"
      expectTrue(coordinator.actionState(.captureScreenshots).isEnabled)
      let failed = await coordinator.perform(.captureScreenshots)
      expectTrue(failed == nil)
      expectEqual(notifications, 0)
      expectEqual(document.outputFailureMessage, "Existing output failure")
      await coordinator.shutdown()
      let errorCount = document.operationErrors.count
      for action in WorkspaceAction.allCases {
        expectTrue(!coordinator.actionState(action).isEnabled)
        let result = await coordinator.perform(action)
        expectTrue(result == nil)
      }
      expectEqual(document.operationErrors.count, errorCount)
      expectEqual(notifications, 0)
    }
  }

  @Suite @MainActor
  struct WorkspaceOutputControlsUnitTestSuite {
    @Test("LUB-1085: Read sender state and local recording independently of output settings")
    func outputStatus() {
      let document = WorkspaceDocument()
      expectEqual(document.outputStatusDescription, "Output idle")
      document.recordingState = .starting
      document.streamStatus[.twitch, default: .init()].receive(.connecting)
      expectEqual(document.outputStatusDescription, "Starting output. Twitch connecting")
      document.recordingState = .recording
      document.streamStatus[.twitch]?.receive(.firstVideoKeyFrameSent)
      expectEqual(document.outputStatusDescription, "Output active. Twitch sending")
      document.isLocalRecording = true
      document.streamStatus[.youtubePortrait, default: .init()].receive(.firstVideoKeyFrameSent)
      document.streamStatus[.youtubeLandscape, default: .init()].receive(.firstVideoKeyFrameSent)
      document.streamStatus[.youtubePortrait]?.receive(.reconnecting(attempt: 1))
      expectEqual(
        document.outputStatusDescription,
        "Recording locally. YouTube Landscape sending. YouTube Portrait reconnecting, attempt 1. Twitch sending"
      )
      document.streamStatus[.youtubePortrait]?.receive(.resumed(droppedSampleCount: 12))
      document.streamStatus[.youtubePortrait]?.receive(.firstVideoKeyFrameSent)
      expectEqual(
        document.outputStatusDescription,
        "Recording locally. YouTube Landscape sending. YouTube Portrait sending. 1 reconnect attempt. 12 media samples dropped during reconnects. Twitch sending"
      )
      document.streamStatus[.twitch]?.receive(.stopped)
      expectTrue(document.outputStatusDescription.hasSuffix("Twitch stopped"))
      document.recordingState = .pausing
      expectEqual(document.outputStatusDescription, "Pausing output")
      document.recordingState = .paused
      expectEqual(document.outputStatusDescription, "Output paused")
      document.recordingState = .stopping
      expectEqual(document.outputStatusDescription, "Stopping output")
      document.recordingState = .idle
      expectEqual(document.outputStatusDescription, "Output idle")
      document.recordingState = .failed("Private diagnostics")
      expectEqual(document.outputStatusDescription, "Output failed. Check Issues.")
    }

    @Test("LUB-1085: Report a rejected start or resume without reading private diagnostics")
    func rejectedOutputStatus() {
      let document = WorkspaceDocument()
      document.outputFailureMessage = "Private diagnostics"
      expectEqual(document.outputStatusDescription, "Output idle. Start failed. Check Issues.")
      document.recordingState = .paused
      expectEqual(document.outputStatusDescription, "Output paused. Resume failed. Check Issues.")
      document.outputFailureMessage = nil
      expectEqual(document.outputStatusDescription, "Output paused")
      document.recordingState = .idle
      expectEqual(document.outputStatusDescription, "Output idle")
    }

    @Test("LUB-1046: Saved unsaved transition and closed admission")
    func savedUnsavedTransitionAndClosedAdmission() {
      let document = WorkspaceDocument()
      let states: [WorkspaceRecordingState] = [
        .idle, .starting, .recording, .pausing, .paused, .stopping, .failed("failure"),
      ]
      for state in states {
        document.recordingState = state
        let saved = WorkspaceOutputControls(document: document, hasSavedURL: true)
        let unsaved = WorkspaceOutputControls(document: document, hasSavedURL: false)
        expectEqual(saved.showsPause, (state == .recording))
        expectEqual(saved.stopEnabled, state.canStop)
        expectEqual(saved.startPauseEnabled, (state.canStart || state == .recording))
        expectEqual(unsaved.startPauseEnabled, (state == .recording))
        expectTrue(saved.screenshotEnabled)
        expectEqual(saved.state(for: .stopOutput, hasRecording: true).isEnabled, state.canStop)
        expectEqual(
          saved.state(for: .startPauseOutput, hasRecording: true).isEnabled,
          (state.canStart || state == .recording))
        expectTrue(saved.state(for: .captureScreenshots, hasRecording: false).isEnabled)
        expectTrue(saved.state(for: .showRecordingInFinder, hasRecording: true).isEnabled)
        expectTrue(!saved.state(for: .showRecordingInFinder, hasRecording: false).isEnabled)
        let closing = WorkspaceOutputControls(
          document: document, hasSavedURL: true, isClosing: true)
        expectTrue(!document.isClosed)
        expectTrue(!closing.stopEnabled && !closing.startPauseEnabled && !closing.screenshotEnabled)
        for action in WorkspaceAction.allCases {
          expectTrue(!closing.state(for: action, hasRecording: true).isEnabled)
        }
      }
      document.isClosed = true
      let closed = WorkspaceOutputControls(document: document, hasSavedURL: true)
      expectTrue(!closed.stopEnabled && !closed.startPauseEnabled && !closed.screenshotEnabled)
      for action in WorkspaceAction.allCases {
        expectTrue(!closed.state(for: action, hasRecording: true).isEnabled)
      }
    }
  }
}
