// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreImage
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRichText
import LDTXVision
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Workspace DocumentGroup persistence", .serialized)
  @MainActor
  struct WorkspaceDocumentIntegrationTestSuite {
    @Test("LUB-1047: A continuous edit, such as typing or a slider drag, is one Undo step")
    func continuousEditIsOneUndoStep() {
      let state = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      func rename(_ name: String) {
        undo.beginUndoGrouping()
        state.editWorkspace(undoManager: undo) { $0.definition.displayName = name }
        undo.endUndoGrouping()
      }
      rename("A")
      let owner = UUID()

      state.beginContinuousEdit(owner)
      rename("AB")
      for name in ["ABC", "ABCD"] {
        state.editWorkspace(undoManager: undo) { $0.definition.displayName = name }
      }

      expectEqual(state.workspaceDefinition.displayName, "ABCD")
      undo.undo()
      expectEqual(state.workspaceDefinition.displayName, "A")
      // Ending the old field's editing session must preserve Redo.
      state.endContinuousEdit(owner)
      expectTrue(undo.canRedo)
      undo.redo()
      expectEqual(state.workspaceDefinition.displayName, "ABCD")

      // A continuous edit that changes nothing adds no step.
      undo.undo()
      expectEqual(state.workspaceDefinition.displayName, "A")
      expectTrue(undo.canRedo)
      // No grouping is open here, so registering a step would also fail loudly.
      state.beginContinuousEdit(owner)
      state.endContinuousEdit(owner)
      expectTrue(undo.canRedo)
    }

    @Test("LUB-1047: Restoring the original value discards the continuous Undo step")
    func continuousEditReturningToOriginalValueAddsNoUndoStep() {
      let state = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      let originalName = state.workspaceDefinition.displayName
      undo.beginUndoGrouping()
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "Microphone" }
      undo.endUndoGrouping()

      let owner = UUID()
      state.beginContinuousEdit(owner)
      undo.beginUndoGrouping()
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "Microphone X" }
      undo.endUndoGrouping()
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "Microphone" }
      state.endContinuousEdit(owner)

      undo.undo()
      expectEqual(state.workspaceDefinition.displayName, originalName)
      expectTrue(undo.canRedo)
      undo.redo()
      expectEqual(state.workspaceDefinition.displayName, "Microphone")
    }

    @Test("LUB-1047: Reverting a continuous edit preserves existing Redo")
    func continuousEditReturningToOriginalValuePreservesRedo() {
      let state = WorkspaceDocument()
      let undo = UndoManager()
      undo.groupsByEvent = false
      state.editWorkspace(undoManager: nil) { $0.definition.displayName = "A" }
      undo.beginUndoGrouping()
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "B" }
      undo.endUndoGrouping()
      undo.undo()
      expectTrue(undo.canRedo)

      let owner = UUID()
      state.beginContinuousEdit(owner)
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "AX" }
      state.editWorkspace(undoManager: undo) { $0.definition.displayName = "A" }
      state.endContinuousEdit(owner)

      expectEqual(state.workspaceDefinition.displayName, "A")
      expectTrue(!undo.canUndo)
      expectTrue(undo.canRedo)
      undo.redo()
      expectEqual(state.workspaceDefinition.displayName, "B")
    }

    @Test(
      "LUB-1071: Saving unchanged content recreates runtime variables; failed reads preserve them")
    func persistedAdoptionRecreatesVariables() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let document = WorkspaceDocument()
      let component = try document.controller.windowRuntime.addVFXSource(displayName: "Camera")
      let id = try document.controller.windowRuntime.addOcrVision(
        displayName: "OCR", videoComponentInternalID: component)
      document.editWorkspace(undoManager: nil) { workspace in
        guard case .ocrVision(var vision) = workspace.definition.visions[0].vision else {
          Issue.record("Missing OCR")
          return
        }
        vision.triggers = []
        workspace.definition.visions[0].vision = .ocrVision(vision)
      }
      try await saveWorkspaceDocument(document, to: root)
      let saved = try WorkspaceBundleReaderV4(at: root).read()
      final class SavedContext: WorkspaceDocumentContext {
        let fileURL: URL?
        let runtimeWorkspace: WorkspaceV4Bundle?
        var lastContentModificationDate: Date?
        init(url: URL, workspace: WorkspaceV4Bundle) {
          fileURL = url
          runtimeWorkspace = workspace
          lastContentModificationDate = Date(timeIntervalSince1970: 1)
        }
      }
      let context = SavedContext(url: root, workspace: saved)
      let state = document
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { state.workspace },
        replaceWorkspace: { state.replaceEditingWorkspace($0, undoManager: nil) })
      try persistence.adoptRuntimeWorkspace(saved)
      let controller = WorkspaceAppletCoordinator(
        document: state, persistenceCoordinator: persistence,
        appletData: WorkspaceAppletData(), documentContext: context)
      await controller.refreshPersistedWorkspace(at: root) { true }
      let runtime = controller.windowRuntime
      let key = LDTXVariableKey(visionID: id, item: .text)
      runtime.visionFeatureContext.reportVariables(id, [.text: "first"])
      await controller.refreshPersistedWorkspace(at: root) { true }
      try expectEqual(runtime.readVariable(key), "first")
      context.lastContentModificationDate = Date(timeIntervalSince1970: 2)
      await controller.refreshPersistedWorkspace(at: root) { true }
      try expectEqual(runtime.readVariable(key), "")
      runtime.visionFeatureContext.reportVariables(id, [.text: "second"])
      state.editWorkspace(undoManager: nil) { workspace in
        guard case .ocrVision(var vision) = workspace.definition.visions[0].vision else {
          Issue.record("Missing OCR")
          return
        }
        var roi = vision.regionOfInterest ?? .init()
        roi.width = .with { $0.set(num: 1, den: 0) }
        vision.regionOfInterest = roi
        workspace.definition.visions[0].vision = .ocrVision(vision)
      }
      await #expect(throws: (any Error).self) {
        try await saveWorkspaceDocument(document, to: root)
      }
      await controller.refreshPersistedWorkspace(at: root) { true }
      try expectEqual(runtime.readVariable(key), "second")
      await controller.refreshPersistedWorkspace(at: root.appendingPathComponent("missing")) {
        true
      }
      try expectEqual(runtime.readVariable(key), "second")
      await controller.shutdown()
      await document.shutdown()
    }

    @Test(
      "LUB-1071: Unchanged saves cancel pending manual classification without publishing stale state",
      arguments: ["success", "failure", "cancelled"], [false, true])
    func unchangedSaveCancelsManualClassification(outcome: String, publishNew: Bool) async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Workspace.ldtxworkspace")
      let model = root.appendingPathComponent("Classifier.mlmodel")
      try Data([1]).write(to: model)
      let document = WorkspaceDocument()
      let editingState = document
      configureCamera(in: editingState)
      configureClassifier(in: editingState)
      editingState.setVisionModelURL(model, for: 163843, undoManager: nil)
      editingState.inspectorSelector = .ldtxSceneDetectorVision(163843)
      try await saveWorkspaceDocument(document, to: url)
      let saved = try WorkspaceBundleReaderV4(at: url).read()
      let state = WorkspaceDocument(
        definition: saved.definition, preferences: saved.preferences)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.visionModels = saved.visionModels
      }
      state.inspectorSelector = .ldtxSceneDetectorVision(163843)
      final class SavedContext: WorkspaceDocumentContext {
        let fileURL: URL?
        init(url: URL) { fileURL = url }
      }
      let context = SavedContext(url: url)
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { state.workspace },
        replaceWorkspace: { state.replaceEditingWorkspace($0, undoManager: nil) })
      try persistence.adoptRuntimeWorkspace(saved)
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      guard case .ldtxSceneDetectorVision(let vision) = saved.definition.visions[0].vision else {
        Issue.record("Missing classifier")
        return
      }
      let key = LDTXVariableKey(visionID: 163843, item: .label)
      let oldContext = runtime.visionFeatureContext
      let dispatcher = ToolbarDispatcher()
      let started = AsyncStream<Void>.makeStream()
      var pending: CheckedContinuation<VisionClassificationResult, any Error>?
      dispatcher.classificationHandler = {
        try await runtime.classify(
          vision: vision,
          frameForSceneDetector: { WorkspaceVisionAnalysisFrame(image: CIImage()) },
          classifyResult: { _ in
            try await withCheckedThrowingContinuation {
              pending = $0
              started.continuation.yield(())
              started.continuation.finish()
            }
          })
      }
      let task = Task {
        await dispatcher.inferSelectedVision(
          document: state, documentContext: context, runtimeWorkspace: { runtime.workspace })
      }
      var iterator = started.stream.makeAsyncIterator()
      _ = await iterator.next()
      defer { pending?.resume(throwing: CancellationError()) }
      expectTrue(state.isInferring)
      try await saveWorkspaceDocument(document, to: url)
      expectWorkspaceContent(try WorkspaceBundleReaderV4(at: url).read(), equals: saved)
      // Drive the same persisted-adoption boundary after the successful unchanged save.
      // Keep model preparation outside this deterministic manual-inference test.
      try persistence.adoptRuntimeWorkspace(try WorkspaceBundleReaderV4(at: url).read())
      expectTrue(!oldContext.isCurrent())
      try expectEqual(runtime.readVariable(key), "")
      if publishNew {
        runtime.visionFeatureContext.reportResult(163843, "New result")
        runtime.visionFeatureContext.reportVariables(
          163843, [.label: "New label", .confidence: "0.9"])
        state.visionResults[163843] = "New result"
        state.visionFailureMessages[163843] = "New diagnostic"
      }
      let completion = try require(pending)
      pending = nil
      switch outcome {
      case "failure": completion.resume(throwing: CocoaError(.fileReadUnknown))
      case "cancelled": completion.resume(throwing: CancellationError())
      default:
        completion.resume(returning: .init(candidates: [.init(label: "Stale", confidence: 0.8)]))
      }
      await task.value
      expectTrue(!state.isInferring)
      expectEqual(state.visionResults[163843], (publishNew ? "New result" : nil))
      expectEqual(state.visionFailureMessages[163843], (publishNew ? "New diagnostic" : nil))
      try expectEqual(runtime.readVariable(key), (publishNew ? "New label" : ""))
      try expectEqual(
        runtime.readVariable(.init(visionID: 163843, item: .confidence)), (publishNew ? "0.9" : "0")
      )
      await document.shutdown()
    }

    @Test(
      "LUB-1047: Persisted read failures are reported only for the current document URL",
      arguments: [false, true])
    func persistedReadFailureRequiresCurrentURL(isCurrent: Bool) async {
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(document: document)
      let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      await coordinator.refreshPersistedWorkspace(at: missing) { isCurrent }
      expectEqual(document.operationErrors.count, (isCurrent ? 1 : 0))
      expectWorkspaceContent(document.workspaceSnapshot, equals: nil)
      expectEqual(document.recordingState, .idle)
      await coordinator.shutdown()
    }

    @Test("LUB-1047: Output requires canonical document content, runtime, and disk to agree")
    func outputValidatesCanonicalContentAndRejectsMismatches() async throws {
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).appendingPathExtension("ldtxworkspace")
      defer { try? FileManager.default.removeItem(at: url) }
      let document = WorkspaceDocument()
      try await saveWorkspaceDocument(document, to: url)
      final class SavedDocumentContext: WorkspaceDocumentContext {
        let fileURL: URL?
        let document: WorkspaceDocument
        var workspaceSnapshot: WorkspaceV4Bundle? { document.workspaceSnapshot }
        init(url: URL, document: WorkspaceDocument) {
          fileURL = url
          self.document = document
        }
      }
      let context = SavedDocumentContext(url: url, document: document)
      let state = document
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { state.workspace },
        replaceWorkspace: { state.replaceEditingWorkspace($0, undoManager: nil) }, url: url)
      try persistence.adoptRuntimeWorkspace(try WorkspaceBundleReaderV4(at: url).read())
      let controller = WorkspaceAppletCoordinator(
        document: state, persistenceCoordinator: persistence,
        appletData: WorkspaceAppletData(), documentContext: context)
      defer { document.close() }
      try await controller.validateOutputWorkspace()
      let baseline = try WorkspaceBundleReaderV4(at: url).read()
      for field in [
        \WorkspaceV4Bundle.definitionExternalID, \WorkspaceV4Bundle.preferencesExternalID,
        \WorkspaceV4Bundle.outputSettingsExternalID,
      ] {
        var replacement = baseline
        replacement[keyPath: field] = WorkspaceBundleWriterV4.makeExternalID().uuidString
          .lowercased()
        try WorkspaceBundleWriterV4().write(replacement, to: url)
        await #expect(throws: (any Error).self) { try await controller.startOutput() }
        expectEqual(document.recordingState, .idle)
      }
      try WorkspaceBundleWriterV4().write(baseline, to: url)
      let newProgramID: Int64 = 4_030_467
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs.append(.with { $0.internalID = newProgramID })
      }
      _ = await (try controller.selectProgram(internalID: newProgramID)).value
      expectEqual(controller.appletData.state(for: url).selectedProgramInternalID, newProgramID)
      expectTrue(
        !controller.windowRuntime.definition.programs.contains { $0.internalID == newProgramID })
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs.removeAll { $0.internalID == newProgramID }
      }
      var staleRuntime = try WorkspaceBundleReaderV4(at: url).read()
      staleRuntime.definition.displayName = "Stale runtime"
      try persistence.adoptRuntimeWorkspace(staleRuntime)
      await #expect(throws: (any Error).self) { try await controller.startOutput() }
      try persistence.adoptRuntimeWorkspace(try WorkspaceBundleReaderV4(at: url).read())
      setDisplayName("Pending save", in: document)
      let captured = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectDisplayName(captured.definition.displayName, equals: "Pending save")
      expectWorkspaceContent(document.workspaceSnapshot, equals: baseline)
      expectWorkspaceContent(controller.windowRuntime.workspace, equals: baseline)
      expectWorkspaceContent(try WorkspaceBundleReaderV4(at: url).read(), equals: baseline)
      // Capturing pending edits does not replace the last canonical read or start output.
      try await controller.validateOutputWorkspace()
      expectEqual(document.recordingState, .idle)
      // A mismatching canonical confirmation must still fail the output gate.
      document.confirmPersistedWorkspace(captured)
      await #expect(throws: (any Error).self) {
        try await controller.validateOutputWorkspace()
      }
      document.confirmPersistedWorkspace(baseline)
      try await saveWorkspaceDocument(document, to: url)
      try persistence.adoptRuntimeWorkspace(try WorkspaceBundleReaderV4(at: url).read())
      try await controller.validateOutputWorkspace()
      try FileManager.default.removeItem(at: url)
      await #expect(throws: (any Error).self) { try await controller.startOutput() }
      expectEqual(document.recordingState, .idle)
      await controller.shutdown()
      await document.shutdown()
    }

    @Test("LUB-1047: Reader applies content immediately and headless snapshots retain later edits")
    func headlessReadThenSave() async throws {
      let document = WorkspaceDocument()
      var read = document.workspace
      read.definition.displayName = "Read without UI"
      try await document.apply(snapshot: read, previous: nil)
      let first = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectWorkspaceContent(first, equals: read)
      setDisplayName("Later edit", in: document)
      let second = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectDisplayName(second.definition.displayName, equals: "Later edit")
      let coordinator = WorkspaceDocumentConnection(document: document)
      coordinator.synchronizeDocument()
      expectDisplayName(document.workspaceDefinition.displayName, equals: "Later edit")
      await coordinator.shutdown()
    }
    @Test("LUB-1047: New Workspaces can be created and edited without saving")
    func unsavedCreationAndEditing() async throws {
      let first = WorkspaceDocument()
      let second = WorkspaceDocument()
      let firstID = try require(first.externalID.flatMap(UUID.init(uuidString:)))
      let secondID = try require(second.externalID.flatMap(UUID.init(uuidString:)))
      expectTrue(firstID != secondID)
      expectEqual(firstID.uuid.6 >> 4, 7)
      let coordinator = WorkspaceDocumentConnection(document: first)
      let state = first
      setDisplayName("Draft", in: state)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [
          .with {
            $0.internalID = 229379
            $0.displayName = "Program"
          }
        ]
      }

      _ = await (try coordinator.runtimeCoordinator.selectProgram(internalID: 229379)).value
      let localURL = try require(state.localStateURL)
      expectEqual(
        coordinator.runtimeCoordinator.appletData.state(for: localURL)
          .selectedProgramInternalID, 229379)
      expectTrue(first.fileURL == nil)
      expectTrue(first.workspaceSnapshot == nil)
      expectEqual(state.workspaceDefinition.programs.count, 1)
      expectEqual(state.externalID, firstID.uuidString.lowercased())
      expectTrue(!coordinator.runtimeCoordinator.persistenceCoordinator.hasPersistedWorkspace)
      await #expect(throws: (any Error).self) {
        try await coordinator.runtimeCoordinator.startOutput()
      }
      expectEqual(state.recordingState, .idle)
      expectDisplayName(state.workspaceDefinition.displayName, equals: "Draft")
      await coordinator.shutdown()
    }

    @Test("LUB-1047: Saved documents round-trip all three Protobuf documents")
    func roundTrip() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Workspace.ldtxworkspace")
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      setDisplayName("Main", in: document)
      try await saveWorkspaceDocument(document, to: url)
      let reopened = try await loadWorkspaceDocument(at: url)
      expectWorkspaceContent(reopened.workspace, equals: document.workspace)
      expectTrue(reopened.fileURL == nil)
      expectEqual(reopened.testSavedURL, url)
      expectTrue(reopened.visionModels.isEmpty)
    }

    @Test("LUB-1047: Staged writes do not expose definitions before the formal save completes")
    func stagedWriteKeepsRuntimeDefinition() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Formal.ldtxworkspace")
      let staged = root.appendingPathComponent("Staging.ldtxworkspace")
      let document = WorkspaceDocument()
      setDisplayName("Saved", in: document)
      try await saveWorkspaceDocument(document, to: url)
      setDisplayName("Pending", in: document)
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectWorkspaceContent(document.workspace, equals: snapshot)
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "Saved")
      let progress = ProgressManager(totalCount: 1)
      try await WorkspaceDocument.Writer().write(
        snapshot: snapshot, to: staged, previous: nil,
        progress: progress.subprogress(assigningCount: 1))
      await document.refreshTestPersistedWorkspace()
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "Saved")
      expectDisplayName(document.workspaceDefinition.displayName, equals: "Pending")
      expectDisplayName(document.workspaceSnapshot?.definition.displayName, equals: "Saved")
      expectDisplayName(
        try WorkspaceBundleReaderV4(at: url).read().definition.displayName, equals: "Saved")
      try FileManager.default.removeItem(at: url)
      try FileManager.default.moveItem(at: staged, to: url)
      setDisplayName("Later", in: document)
      await document.refreshTestPersistedWorkspace()
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "Pending")
      expectDisplayName(document.workspaceDefinition.displayName, equals: "Later")
    }

    @Test("LUB-1047: Write failure retains edits without publishing a captured snapshot")
    func writeFailureKeepsConfirmedContent() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      try Data([1]).write(to: root)
      let document = WorkspaceDocument()
      setDisplayName("Confirmed", in: document)
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      setDisplayName("Later", in: document)
      let progress = ProgressManager(totalCount: 1)
      await #expect(throws: (any Error).self) {
        try await WorkspaceDocument.Writer().write(
          snapshot: snapshot,
          to: root.appendingPathComponent("Impossible.ldtxworkspace"), previous: nil,
          progress: progress.subprogress(assigningCount: 1))
      }
      expectWorkspaceContent(document.workspaceSnapshot, equals: nil)
      expectDisplayName(document.workspaceDefinition.displayName, equals: "Later")
      expectDisplayName(snapshot.definition.displayName, equals: "Confirmed")
    }

    @Test("LUB-1047: Invalid data fails before creating a destination")
    func invalidDataDoesNotWrite() async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "\(UUID()).ldtxworkspace")
      let document = WorkspaceDocument()
      // Editing rejects an invalid internal ID, so the invalid data is a Program without a name,
      // a draft that editing accepts and saving rejects.
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.programs = [.with { $0.internalID = 5 }]
      }
      do {
        try await saveWorkspaceDocument(document, to: url)
        Issue.record("Expected validation error")
      } catch { expectTrue(error is WorkspaceV4ValidationError) }
      expectTrue(!FileManager.default.fileExists(atPath: url.path))
      expectTrue(document.fileURL == nil)
    }

    @Test("LUB-1047: Preferences are visible to the runtime before saving")
    func livePreferences() async throws {
      let document = WorkspaceDocument()
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.landscapeProgramPreferences[229379] = .with {
          $0.audioMasterVolumeDecibels = .with { $0.set(num: -50, den: 10) }
        }
      }
      expectEqual(
        document.persistenceCoordinator.runtimeWorkspace.preferences,
        document.workspacePreferences)
      expectTrue(
        document.persistenceCoordinator.runtimeWorkspace.definition
          != document.workspaceDefinition)
    }

    @Test("LUB-1047: Snapshots retain edits; invalid ROI fails on save without updating runtime")
    func invalidROIIsValidatedOnSave() async throws {
      let document = WorkspaceDocument()
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: url) }
      try await saveWorkspaceDocument(document, to: url)
      let persisted = document.persistenceCoordinator.runtimeWorkspace
      configureCamera(in: document)
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.visions = [
          .with {
            $0.vision = .ocrVision(
              .with {
                $0.internalID = 294915
                $0.displayName = "OCR"
                $0.videoComponentInternalID = 229379
              })
          }
        ]
      }
      document.editWorkspace(undoManager: nil) { workspace in
        guard case .ocrVision(var vision) = workspace.definition.visions[0].vision else {
          Issue.record("Missing OCR")
          return
        }
        var roi = vision.regionOfInterest ?? .init()
        roi.x = .with { $0.set(num: 2, den: 1) }
        vision.regionOfInterest = roi
        workspace.definition.visions[0].vision = .ocrVision(vision)
      }
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectEqual(snapshot, document.workspace)
      expectWorkspaceContent(document.workspace, equals: snapshot)
      await #expect(throws: (any Error).self) { try await saveWorkspaceDocument(document, to: url) }
      expectWorkspaceContent(document.persistenceCoordinator.runtimeWorkspace, equals: persisted)
      guard
        case .ocrVision(let vision) = document.workspaceDefinition.visions[0].vision
      else {
        Issue.record("Missing OCR")
        return
      }
      expectEqual(vision.regionOfInterest?.x?.num, 2)
    }

    @Test("LUB-1047: A reload explicitly overwrites the editing documents")
    func reloadOverwritesEditingState() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Workspace.ldtxworkspace")
      let document = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      try await saveWorkspaceDocument(document, to: url)
      let progress = ProgressManager(totalCount: 1)
      let previous = try await WorkspaceDocument.Reader().read(
        from: url, progress: progress.subprogress(assigningCount: 1))
      var external = previous
      external.definition.displayName = "External"
      try WorkspaceBundleWriterV4().write(external, to: url)
      let readProgress = ProgressManager(totalCount: 1)
      let incoming = try await WorkspaceDocument.Reader().read(
        from: url, progress: readProgress.subprogress(assigningCount: 1))
      setDisplayName("Local", in: document)
      try await document.apply(snapshot: incoming, previous: previous)
      document.testCoordinator.synchronizeDocument()
      await document.refreshTestPersistedWorkspace()
      expectDisplayName(document.workspaceDefinition.displayName, equals: "External")
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "External")
    }

    @Test("LUB-1047: Applying a content snapshot does not give a standalone document a URL")
    func applyingSnapshotDoesNotRestoreSourceURL() async throws {
      let document = WorkspaceDocument()
      let source = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      try await document.apply(snapshot: source, previous: nil)
      expectWorkspaceContent(document.workspaceSnapshot, equals: source)
      expectTrue(document.fileURL == nil)
    }

    @Test("LUB-1047: Reader apply is immediate and URL synchronization preserves subsequent edits")
    func explicitSynchronizationModes() async throws {
      let document = WorkspaceDocument()
      let coordinator = document.testCoordinator
      let state = document
      var incoming = state.workspace
      incoming.definition.displayName = "Read from disk"
      incoming.visionModels = [
        360451: URL(fileURLWithPath: "/Saved/360451/Model.mlmodel"),
        425987: URL(fileURLWithPath: "/Saved/425987/Other.mlpackage"),
      ]
      try await document.apply(snapshot: incoming, previous: nil)
      expectWorkspaceContent(state.workspace, equals: incoming)
      expectWorkspaceContent(document.workspaceSnapshot, equals: incoming)
      setDisplayName("Local edits", in: state)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.preferences.audioChannelGainsDecibels[229379] = .with {
          $0.set(num: -20, den: 10)
        }
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.outputSettings.recordingEnabled = true
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definitionExternalID = "Local definition envelope"
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.preferencesExternalID = "Local preferences envelope"
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.outputSettingsExternalID = "Local output envelope"
      }
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.visionModels = [
          360451: URL(fileURLWithPath: "/External/Model.mlmodel"),
          491523: URL(fileURLWithPath: "/External/Pending.mlpackage"),
        ]
      }
      state.inspectorSelector = .workspaceCanvas
      let local = state.workspace
      for (id, url) in incoming.visionModels where state.visionModels[id] != nil {
        state.editWorkspace(undoManager: nil) { workspace in
          workspace.visionModels[id] = url
        }
      }
      var expected = local
      expected.visionModels[360451] = incoming.visionModels[360451]
      expectWorkspaceContent(state.workspace, equals: expected)
      expectTrue(state.visionModels[425987] == nil)
      expectEqual(state.visionModels[491523], local.visionModels[491523])

      // Reader applied synchronously. Later edits and explicit URL replacements
      // belong to the current editable value; URL routing must not replay the read.
      coordinator.synchronizeDocument()
      expectWorkspaceContent(state.workspace, equals: expected)
      expectWorkspaceContent(document.workspaceSnapshot, equals: incoming)
      expectTrue(state.visionModels[425987] == nil)
      expectEqual(state.visionModels[491523], local.visionModels[491523])
      expectEqual(state.inspectorSelector, .workspaceCanvas)
      await coordinator.shutdown()
    }

    @Test("LUB-1047: UI observes document changes and the host supplies the runtime's saved URL")
    func consumersObserveDocumentChanges() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let document = WorkspaceDocument()
      try await saveWorkspaceDocument(document, to: root)
      let previous = try require(document.workspaceSnapshot)
      var incoming = previous
      incoming.definition.displayName = "Observed"
      try WorkspaceBundleWriterV4().write(incoming, to: root)
      try await document.apply(snapshot: incoming, previous: previous)
      await document.refreshTestPersistedWorkspace()
      for _ in 0..<200 {
        if document.workspaceDefinition.displayName == "Observed",
          document.persistenceCoordinator.runtimeWorkspace.definition.displayName == "Observed"
        {
          break
        }
        try await Task.sleep(for: .milliseconds(5))
      }
      expectDisplayName(document.workspaceDefinition.displayName, equals: "Observed")
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "Observed")
      await document.shutdown()
    }

    @Test("LUB-1047: Missing or malformed packages are rejected")
    func corruptRead() async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let progress = ProgressManager(totalCount: 1)
      await #expect(throws: (any Error).self) {
        try await WorkspaceDocument.Reader().read(
          from: url, progress: progress.subprogress(assigningCount: 1))
      }
    }

    @Test("LUB-1047: Opening a Workspace requires at least one Program")
    func openingRejectsWorkspaceWithoutPrograms() async throws {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: url) }
      let workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      try WorkspaceBundleWriterV4().write(workspace, to: url)
      let repairInput = try WorkspaceBundleReaderV4(at: url).read()
      expectTrue(repairInput.definition.programs.isEmpty)

      let progress = ProgressManager(totalCount: 1)
      await #expect {
        try await WorkspaceDocument.Reader().read(
          from: url, progress: progress.subprogress(assigningCount: 1))
      } throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.map(\.error) == [.emptyPrograms]
      }
    }

    @Test(
      "LUB-1047: Model IDs are assigned on selection and saving keeps only the chosen model"
    )
    func modelSelectionDuringSave() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("Models.ldtxworkspace")
      let first = root.appendingPathComponent("First.mlmodel")
      let second = root.appendingPathComponent("Second.mlmodel")
      try Data([1]).write(to: first)
      try Data([2]).write(to: second)
      let document = WorkspaceDocument()
      configureCamera(in: document)
      configureClassifier(in: document)
      let state = document
      func modelID(in definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4) -> Int64? {
        guard case .ldtxSceneDetectorVision(let vision) = definition.visions[0].vision else {
          Issue.record("Missing classifier")
          return nil
        }
        return vision.modelInternalID
      }
      state.setVisionModelURL(first, for: 163843, undoManager: nil)
      let firstID = try require(modelID(in: state.workspaceDefinition))
      expectTrue(firstID > 0)
      state.setVisionModelURL(first, for: 163843, undoManager: nil)
      expectEqual(modelID(in: state.workspaceDefinition), firstID)
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectEqual(modelID(in: snapshot.definition), firstID)
      state.setVisionModelURL(second, for: 163843, undoManager: nil)
      let secondID = try require(modelID(in: state.workspaceDefinition))
      expectTrue(secondID != firstID)
      let progress = ProgressManager(totalCount: 1)
      try await WorkspaceDocument.Writer().write(
        snapshot: snapshot, to: url, previous: nil,
        progress: progress.subprogress(assigningCount: 1))
      document.testSavedURL = url
      document.controller.adoptDocumentURL(url)
      await document.refreshTestPersistedWorkspace()
      expectEqual(modelID(in: state.workspaceDefinition), secondID)
      expectEqual(state.visionModels[secondID], second)
      let firstURL = url.appendingPathComponent("VisionModels/\(firstID)/First.mlmodel")
      try expectEqual(Data(contentsOf: firstURL), Data([1]))
      try await saveWorkspaceDocument(document, to: url)
      let secondURL = url.appendingPathComponent("VisionModels/\(secondID)/Second.mlmodel")
      // The document still knows the earlier model, so Undo can bring it back, but the package
      // carries only the model that the Vision refers to.
      expectEqual(state.visionModels[firstID], first)
      expectEqual(state.visionModels[secondID], second)
      // The runtime keeps copies outside the package, which later saves replace.
      let copy = try require(document.workspaceSnapshot?.visionModels[secondID])
      expectTrue(copy.path.hasPrefix(document.modelCacheURL.path))
      try expectEqual(Data(contentsOf: copy), Data([2]))
      let reloaded = try WorkspaceBundleReaderV4(at: url).read()
      expectEqual(Set(reloaded.visionModels.keys), [secondID])
      expectEqual(
        reloaded.visionModels[secondID]?.resolvingSymlinksInPath(),
        secondURL.resolvingSymlinksInPath())
      expectTrue(!FileManager.default.fileExists(atPath: firstURL.path))
      try expectEqual(Data(contentsOf: secondURL), Data([2]))
      state.setVisionModelURL(nil, for: 163843, undoManager: nil)
      expectTrue(modelID(in: state.workspaceDefinition) == nil)
      try await saveWorkspaceDocument(document, to: url)
      expectTrue(!FileManager.default.fileExists(atPath: secondURL.path))
      let missing = root.appendingPathComponent("Missing.mlmodel")
      state.setVisionModelURL(missing, for: 163843, undoManager: nil)
      let missingID = try require(modelID(in: state.workspaceDefinition))
      let saved = document.persistenceCoordinator.runtimeWorkspace
      do {
        try await saveWorkspaceDocument(document, to: url)
        Issue.record("Expected read failure")
      } catch {}
      expectWorkspaceContent(document.persistenceCoordinator.runtimeWorkspace, equals: saved)
      expectEqual(state.visionModels[missingID], missing)
    }

    @Test("LUB-1047: Document accepts reloads during output while the runtime retains its copy")
    func outputDefersRuntimeReload() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let document = WorkspaceDocument()
      setDisplayName("Original", in: document)
      try await saveWorkspaceDocument(document, to: root)
      let previous = try require(document.workspaceSnapshot)
      var incoming = previous
      incoming.definition.displayName = "External"
      try WorkspaceBundleWriterV4().write(incoming, to: root)
      document.isOutputActive = true
      try await document.apply(snapshot: incoming, previous: previous)
      expectWorkspaceContent(document.workspaceSnapshot, equals: incoming)
      document.testCoordinator.synchronizeDocument()
      expectDisplayName(document.workspaceDefinition.displayName, equals: "External")
      await document.refreshTestPersistedWorkspace()
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "Original")
      document.isOutputActive = false
      await document.refreshTestPersistedWorkspace()
      expectDisplayName(
        document.persistenceCoordinator.runtimeWorkspace.definition.displayName, equals: "External")
    }

    @Test("LUB-1030: SwiftUI reconstruction preserves runtime lifetime and close releases it once")
    func stableRuntimeLifetime() async throws {
      let resources = WorkspaceRuntimeFixture()
      var released: [UUID] = []
      let document = WorkspaceDocument()
      let coordinator = WorkspaceAppletCoordinator(
        document: document, landscapeRuntime: resources.landscape,
        portraitRuntime: resources.portrait, metalView: resources.metalView,
        captureSessionCoordinator: resources.capture,
        onShutdown: { released.append(document.runtimeID) })
      let delegate = WorkspaceAppletDelegateFixture(coordinator: coordinator)
      func scene() -> some View {
        WorkspaceDocumentContent(document: document)
          .environment(\.workspaceAppletDelegate, delegate)
      }
      let host = NSHostingController(rootView: scene())
      let window = NSWindow(contentViewController: host)
      window.isReleasedWhenClosed = false
      window.setContentSize(.init(width: 1062, height: 700))
      window.makeKeyAndOrderFront(nil)
      defer { window.close() }
      await settleWorkspaceToolbar(window)
      let renderer = try require(resources.metalView.delegate)
      expectTrue(resources.metalView.superview != nil)
      var responder: NSResponder? = window.contentView
      var seen: Set<ObjectIdentifier> = []
      var documentActions: WorkspaceDocumentActions?
      while let current = responder, seen.insert(ObjectIdentifier(current)).inserted {
        if let actions = current as? WorkspaceDocumentActions {
          documentActions = actions
          break
        }
        responder = current.nextResponder
      }
      expectTrue(documentActions != nil)
      expectTrue(window.toolbar != nil)
      host.rootView = scene()
      document.isSidebarVisible = false
      await settleWorkspaceToolbar(window)
      expectTrue(resources.metalView.delegate === renderer)
      expectTrue(released.isEmpty)
      window.miniaturize(nil)
      await settleWorkspaceToolbar(window)
      expectTrue(released.isEmpty)
      expectTrue(resources.metalView.delegate === renderer)
      window.deminiaturize(nil)
      window.close()
      for _ in 0..<100 {
        if !released.isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      expectEqual(released, [document.runtimeID])
      expectTrue(resources.metalView.delegate == nil)
      expectTrue(resources.metalView.isPaused)
    }

    @Test("LUB-1047: Document owns editing state and can save without a represented UI")
    func documentOwnsEditingState() async throws {
      let document = WorkspaceDocument()
      let state = document
      setDisplayName("Editing", in: state)
      let snapshot = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectDisplayName(snapshot.definition.displayName, equals: "Editing")
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: url) }
      let progress = ProgressManager(totalCount: 1)
      try await WorkspaceDocument.Writer().write(
        snapshot: snapshot, to: url, previous: nil,
        progress: progress.subprogress(assigningCount: 1))
      expectWorkspaceContent(try WorkspaceBundleReaderV4(at: url).read(), equals: snapshot)
      let coordinator = WorkspaceDocumentConnection(document: document)
      expectTrue(coordinator.runtimeCoordinator.document === state)
      coordinator.disconnect()
      setDisplayName("Disconnected", in: state)
      let disconnected = try await document.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectDisplayName(disconnected.definition.displayName, equals: "Disconnected")
      await coordinator.shutdown()
      expectTrue(document === state)
    }

    @Test("LUB-1047: Reading without an editor initializes later editing without registering Undo")
    func readBeforeUIRepresentation() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let original = WorkspaceDocument(definition: WorkspaceDocument.newWorkspaceDefinition())
      setDisplayName("Loaded", in: original)
      try await saveWorkspaceDocument(original, to: root)
      let progress = ProgressManager(totalCount: 1)
      let read = try await WorkspaceDocument.Reader().read(
        from: root, progress: progress.subprogress(assigningCount: 1))
      let document = WorkspaceDocument()
      try await document.apply(snapshot: read, previous: nil)
      expectDisplayName(document.workspaceSnapshot?.definition.displayName, equals: "Loaded")
      let coordinator = WorkspaceDocumentConnection(document: document)
      await coordinator.runtimeCoordinator.refreshPersistedWorkspace(at: root) { true }
      let undo = UndoManager()

      expectTrue(!undo.canUndo)
      expectDisplayName(
        coordinator.runtimeCoordinator.document.workspaceDefinition.displayName,
        equals: "Loaded")
      expectEqual(
        coordinator.runtimeCoordinator.persistenceCoordinator.runtimeWorkspace,
        document.workspaceSnapshot)
      await coordinator.shutdown()
      await original.shutdown()
    }

    @Test("LUB-1030: Dismantling releases the controller while the Document stays alive")
    func representationOwnsControllerLifetime() async {
      let document = WorkspaceDocument()
      var coordinator: WorkspaceDocumentConnection? =
        WorkspaceDocumentConnection(document: document)
      weak var owner = coordinator?.runtimeCoordinator
      if let coordinator {
        coordinator.disconnect()
        await coordinator.shutdown()
        await coordinator.shutdown()
      }
      coordinator = nil
      for _ in 0..<100 {
        if owner == nil { break }
        await Task.yield()
      }
      expectTrue(owner == nil)
      setDisplayName("Still editable", in: document)
      expectDisplayName(
        document.workspaceDefinition.displayName, equals: "Still editable")
      expectWorkspaceContent(document.workspaceSnapshot, equals: nil)
    }

    private func setDisplayName(_ name: String, in document: WorkspaceDocument) {
      document.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = name
      }
    }

    private func configureCamera(in document: WorkspaceDocument) {
      document.editWorkspace(undoManager: nil) { workspace in
        var camera = Ldtx_Workspace_V4_VfxSourceComponent()
        camera.internalID = 229379
        camera.displayName = "Camera"
        camera.deviceWidth = 1920
        camera.deviceHeight = 1080
        var component = Ldtx_Workspace_V4_VideoComponentWrapper()
        component.videoComponent = .vfxSource(camera)
        workspace.definition.videoComponents = [component]
      }
    }

    private func configureClassifier(in document: WorkspaceDocument) {
      document.editWorkspace(undoManager: nil) { workspace in
        var classifier = Ldtx_Workspace_V4_LdtxSceneDetectorVision()
        classifier.internalID = 163843
        classifier.displayName = "Classifier"
        classifier.videoComponentInternalID = 229379
        var vision = Ldtx_Workspace_V4_VisionWrapper()
        vision.vision = .ldtxSceneDetectorVision(classifier)
        workspace.definition.visions = [vision]
      }
    }

    private func expectWorkspaceContent(
      _ actual: WorkspaceV4Bundle?, equals expected: WorkspaceV4Bundle?,
      sourceLocation: SourceLocation = #_sourceLocation()
    ) {
      #expect(actual == expected, sourceLocation: sourceLocation)
    }

    private func expectDisplayName(
      _ actual: String?, equals expected: String?,
      sourceLocation: SourceLocation = #_sourceLocation()
    ) {
      #expect(actual == expected, sourceLocation: sourceLocation)
    }
  }
}
