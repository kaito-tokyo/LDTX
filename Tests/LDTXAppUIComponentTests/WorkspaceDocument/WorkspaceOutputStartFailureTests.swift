// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletUI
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
  }
}
