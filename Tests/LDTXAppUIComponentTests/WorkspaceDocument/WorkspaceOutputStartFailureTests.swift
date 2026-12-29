// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite @MainActor
  struct WorkspaceOutputStartFailureTestSuite {
    /// A saved Workspace whose document, runtime and package agree, so only the settings and
    /// the injected start decide whether output starts.
    private final class SavedWorkspace: WorkspaceDocumentContext {
      let fileURL: URL?
      let document = WorkspaceDocument()
      var workspaceSnapshot: WorkspaceV4Bundle? { document.workspaceSnapshot }
      private(set) var coordinator: WorkspaceAppletCoordinator!

      init(recordingEnabled: Bool = true) async throws {
        let url = FileManager.default.temporaryDirectory
          .appendingPathComponent(UUID().uuidString).appendingPathExtension("ldtxworkspace")
        fileURL = url
        document.editWorkspace(undoManager: nil) {
          $0.definition.programs = [
            .with {
              $0.internalID = 229379
              $0.displayName = "Program"
            }
          ]
          $0.outputSettings.recordingEnabled = recordingEnabled
          $0.outputSettings.recordingSettings = .with { $0.recordsLandscape = true }
        }
        try await saveWorkspaceDocument(document, to: url)
        let document = document
        let persistence = WorkspaceV4PersistenceCoordinator(
          workspaceSnapshot: { document.workspace },
          replaceWorkspace: { document.replaceEditingWorkspace($0, undoManager: nil) }, url: url)
        try persistence.adoptRuntimeWorkspace(try WorkspaceBundleReaderV4(at: url).read())
        coordinator = WorkspaceAppletCoordinator(
          document: document, persistenceCoordinator: persistence,
          appletData: WorkspaceAppletData(), documentContext: self)
        _ = await (try coordinator.selectProgram(internalID: 229379)).value
        document.operationErrors.removeAll()
      }

      /// Makes the save that an output start performs write the package, as AppKit does.
      private(set) var saveCount = 0
      func saveForOutput(succeeds: Bool = true) {
        coordinator.saveDocumentForOutput = { [unowned self] in
          saveCount += 1
          guard succeeds else { return false }
          try await saveWorkspaceDocument(document, to: fileURL!)
          return true
        }
      }

      func editOutputSettings() {
        document.editWorkspace(undoManager: nil) {
          $0.outputSettings.recordingSettings?.recordsPortrait = true
        }
      }

      func savedWorkspace() throws -> WorkspaceV4Bundle {
        try WorkspaceBundleReaderV4(at: fileURL!).read()
      }

      func close() async {
        await coordinator.shutdown()
        await document.shutdown()
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
      }
    }

    @Test(
      "LUB-1051: A start rejected before it is queued is reported once",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func rejectedStartIsReportedOnce(usesStreamDeck: Bool) async throws {
      let workspace = try await SavedWorkspace(recordingEnabled: false)
      let coordinator = workspace.coordinator!
      let document = workspace.document
      if usesStreamDeck {
        let deck = WorkspaceStreamDeck(
          target: { coordinator }, generationValidator: { _ in true },
          performAction: { coordinator, action in _ = await coordinator.perform(action) })
        deck.refresh()
        await deck.pressed(1, frame: deck.published, generation: 1)
      } else {
        await coordinator.perform(.startPauseOutput)
      }
      let reason = "Enable recording or streaming before starting output."
      expectEqual(document.operationErrors.count, 1)
      let error = try require(document.operationErrors.first)
      expectEqual(error.localizedDescription, "Output could not be started.")
      expectEqual(error.localizedFailureReason, reason)
      expectEqual(document.outputFailureMessage, reason)
      expectEqual(document.outputStatusDescription, "Output idle. Start failed. Check Issues.")
      expectTrue(!coordinator.transactionalCommands.isStalled)
      await workspace.close()
    }

    @Test(
      "LUB-1051: A start that fails while it runs is reported once", .timeLimit(.minutes(1)))
    func failedStartIsReportedOnce() async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      await #expect(throws: (any Error).self) {
        try await coordinator.startOutput {
          throw NSError(
            domain: "start-fixture", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The folder is unavailable."])
        }
      }
      expectEqual(workspace.document.operationErrors.count, 1)
      let error = try require(workspace.document.operationErrors.first)
      expectEqual(error.localizedDescription, "Output could not be started.")
      expectEqual(error.localizedFailureReason, "The folder is unavailable.")
      await workspace.close()
    }

    @Test(
      "LUB-1051: A cancelled start is not reported and output can start again",
      .timeLimit(.minutes(1)), arguments: [false, true])
    func cancelledStartIsNotReported(byStopping: Bool) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let document = workspace.document
      let plan = OutputStartPlan(
        title: "Start", warning: nil, streams: [], twitchAudioBitRate: 0)
      let starting = Task {
        try await coordinator.startOutput {
          guard await document.confirmOutputStart(plan) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
          }
        }
      }
      while document.pendingOutputStart == nil { await Task.yield() }
      if byStopping {
        await coordinator.stopOutput()
      } else {
        document.resolveOutputStart(proceed: false)
      }
      let result = await starting.result
      #expect(throws: CocoaError(.userCancelled)) { try result.get() }
      expectTrue(document.operationErrors.isEmpty)
      expectTrue(document.outputFailureMessage == nil)
      expectEqual(document.recordingState, .idle)
      expectTrue(!coordinator.transactionalCommands.isStalled)

      var restarted = false
      try await coordinator.startOutput { restarted = true }
      expectTrue(restarted)
      expectTrue(document.operationErrors.isEmpty)
      await workspace.close()
    }

    /// Stands in for the NSDocument, which saves its changes whenever a coordinated read of its
    /// package asks it to.
    private final class SaveRequestCounter: NSObject, NSFilePresenter, @unchecked Sendable {
      let presentedItemURL: URL?
      let presentedItemOperationQueue = OperationQueue()
      private let lock = NSLock()
      private var requests = 0
      var count: Int { lock.withLock { requests } }

      init(url: URL) {
        presentedItemURL = url
        super.init()
        NSFileCoordinator.addFilePresenter(self)
      }

      func savePresentedItemChanges(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        lock.withLock { requests += 1 }
        completionHandler(nil)
      }
    }

    @Test(
      "LUB-1051: An output start saves unsaved changes first", .timeLimit(.minutes(1)))
    func unsavedChangesAreSavedFirst() async throws {
      let workspace = try await SavedWorkspace()
      workspace.saveForOutput()
      let document = workspace.document
      let presenter = SaveRequestCounter(url: workspace.fileURL!)
      defer { NSFileCoordinator.removeFilePresenter(presenter) }
      workspace.editOutputSettings()
      var startedWith: WorkspaceV4Bundle?
      try await workspace.coordinator.startOutput { startedWith = try workspace.savedWorkspace() }
      expectEqual(startedWith?.outputSettings, document.workspaceOutputSettings)
      expectEqual(startedWith?.outputSettings.recordingSettings?.recordsPortrait, true)
      expectEqual(workspace.saveCount, 1)
      // Reading the package never makes AppKit save as a side effect.
      expectEqual(presenter.count, 0)
      expectTrue(document.operationErrors.isEmpty)

      // Nothing is unsaved now, so the next start does not save.
      var restarted = false
      try await workspace.coordinator.startOutput { restarted = true }
      expectTrue(restarted)
      expectEqual(workspace.saveCount, 1)
      await workspace.close()
    }

    @Test(
      "LUB-1051: Ending a start while it saves prevents the start", .timeLimit(.minutes(1)),
      arguments: [false, true])
    func endingDuringTheSavePreventsTheStart(byClosing: Bool) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let document = workspace.document
      coordinator.saveDocumentForOutput = {
        expectEqual(document.recordingState, .starting)
        // A second start while the first one saves does nothing.
        await #expect(throws: CocoaError(.userCancelled)) { try await coordinator.startOutput {} }
        expectEqual(document.recordingState, .starting)
        if byClosing {
          _ = await coordinator.closeWorkspace()
        } else {
          await coordinator.stopOutput()
        }
        return true
      }
      workspace.editOutputSettings()
      var started = false
      await #expect(throws: CocoaError(.userCancelled)) {
        try await coordinator.startOutput { started = true }
      }
      expectTrue(!started)
      expectEqual(document.recordingState, .idle)
      expectTrue(document.operationErrors.isEmpty)
      await workspace.close()
    }

    @Test(
      "LUB-1051: A failed save before output leaves its reason to AppKit", .timeLimit(.minutes(1)))
    func failedSaveDoesNotStart() async throws {
      let workspace = try await SavedWorkspace()
      workspace.saveForOutput(succeeds: false)
      let document = workspace.document
      workspace.editOutputSettings()
      await workspace.coordinator.perform(.startPauseOutput)
      expectEqual(workspace.saveCount, 1)
      expectEqual(document.recordingState, .idle)
      // AppKit presents the reason itself, so a second dialog would repeat it.
      expectTrue(document.operationErrors.isEmpty)
      expectEqual(
        document.outputFailureMessage, "The Workspace was not saved, so output did not start.")
      await workspace.close()
    }
  }
}
