// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
@testable import LDTXWorkspaceAppletUI
import Security
import SwiftUI
import Testing
import os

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

      init(recordingEnabled: Bool = true, appletData: WorkspaceAppletData = .init()) async throws {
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
          appletData: appletData, documentContext: self)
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
      let dialog = try require(document.outputDialog)
      expectEqual(dialog.command, .start)
      expectTrue(document.operationErrors.isEmpty)
      await coordinator.resolveOutputDialog(dialog, proceed: true)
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
      "LUB-1088: Confirming Stop during the saved Workspace check prevents Start and Resume",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume], [false, true])
    func stopDuringSavedWorkspaceCheck(_ command: WorkspaceOutputCommand, confirm: Bool)
      async throws
    {
      try await checkStopDuringRead(command, saving: true, confirm: confirm)
    }

    @Test(
      "LUB-1088: Stop is available while checking an unchanged Workspace",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume], [false, true])
    func stopDuringUnchangedWorkspaceCheck(_ command: WorkspaceOutputCommand, confirm: Bool)
      async throws
    {
      try await checkStopDuringRead(command, saving: false, confirm: confirm)
    }

    private func checkStopDuringRead(
      _ command: WorkspaceOutputCommand, saving: Bool, confirm: Bool
    ) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let document = workspace.document
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.state = initial
      if saving { workspace.editOutputSettings() }
      workspace.saveForOutput()
      let save = coordinator.saveDocumentForOutput
      coordinator.saveDocumentForOutput = { [unowned coordinator] in
        await coordinator.perform(.stopOutput)
        return try await save()
      }
      // Open Stop during the save or directly during the first read.
      // Answer it before Start joins the queue.
      let read = coordinator.readWorkspaceForOutput
      var answered = false
      coordinator.readWorkspaceForOutput = { [unowned coordinator] url, cache in
        if !answered {
          try require(!coordinator.transactionalCommands.contains(.startOutputSession))
          if !saving {
            expectEqual(document.recordingState, .starting)
            expectTrue(!coordinator.actionState(.startPauseOutput).isEnabled)
            expectTrue(coordinator.actionState(.stopOutput).isEnabled)
            await coordinator.perform(.stopOutput)
          }
          let dialog = try require(document.outputDialog)
          expectEqual(dialog.command, .stop)
          answered = true
          await coordinator.resolveOutputDialog(dialog, proceed: confirm)
        }
        return try await read(url, cache)
      }
      var starts = 0
      var cancelled = false
      do {
        try await coordinator.startOutput { starts += 1 }
      } catch let error as CocoaError where error.code == .userCancelled {
        cancelled = true
      }
      expectTrue(answered)
      expectEqual(workspace.saveCount, saving ? 1 : 0)
      expectEqual(try workspace.savedWorkspace().outputSettings, document.workspaceOutputSettings)
      expectEqual(cancelled, confirm)
      expectEqual(starts, confirm ? 0 : 1)
      expectEqual(document.recordingState, confirm ? .idle : initial)
      expectTrue(document.outputDialog == nil)
      expectTrue(document.operationErrors.isEmpty && document.outputFailureMessage == nil)
      expectTrue(!coordinator.transactionalCommands.isStalled)
      if confirm {
        try await coordinator.startOutput { starts += 1 }
        expectEqual(starts, 1)
        expectEqual(workspace.saveCount, saving ? 1 : 0)
      }
      await workspace.close()
    }

    @Test(
      "LUB-1088: Report a late read failure only if Start or Resume is still pending",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume], [false, true])
    func readFailureAfterStop(_ command: WorkspaceOutputCommand, confirm: Bool) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let document = workspace.document
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.state = initial
      let failure = CocoaError(.fileReadNoSuchFile)
      coordinator.readWorkspaceForOutput = { [unowned coordinator] _, _ in
        try require(!coordinator.transactionalCommands.contains(.startOutputSession))
        await coordinator.perform(.stopOutput)
        let stop = try require(document.outputDialog)
        expectEqual(stop.command, .stop)
        await coordinator.resolveOutputDialog(stop, proceed: confirm)
        throw failure
      }
      await coordinator.perform(.startPauseOutput)
      let dialog = try require(document.outputDialog)
      expectEqual(dialog.command, command)
      await coordinator.resolveOutputDialog(dialog, proceed: true)
      expectEqual(document.recordingState, confirm ? .idle : initial)
      expectEqual(document.operationErrors.count, confirm ? 0 : 1)
      expectEqual(document.outputFailureMessage, confirm ? nil : failure.localizedDescription)
      expectTrue(!coordinator.transactionalCommands.isStalled)
      await workspace.close()
    }

    @Test(
      "LUB-1088: Stop confirmation survives cleanup of the previous failed output",
      .timeLimit(.minutes(1)))
    func stopDuringOutputRetry() async throws {
      let suite = "OutputRetry.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let workspace = try await SavedWorkspace(appletData: data)
      let document = workspace.document
      let id = try require(document.externalID.flatMap(UUID.init(uuidString:)))
      // Fail the folder probe after the session starts, before creating any media.
      data.recordingFolderPaths[id] =
        FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString).path
      let coordinator = workspace.coordinator!
      let session = coordinator.recordingSession
      session.state = .failed("Previous output failed.")
      var stop: WorkspaceOutputDialog?
      let read = coordinator.readWorkspaceForOutput
      coordinator.readWorkspaceForOutput = { [unowned coordinator] url, cache in
        if stop == nil {
          await coordinator.perform(.stopOutput)
          stop = try require(document.outputDialog)
        }
        return try await read(url, cache)
      }
      let notify = session.stateDidChange
      defer { session.stateDidChange = notify }
      var stopAtStartup: WorkspaceOutputDialog?
      session.stateDidChange = { state in
        notify?(state)
        if state == .starting { stopAtStartup = document.outputDialog }
      }
      await coordinator.perform(.startPauseOutput)
      let start = try require(document.outputDialog)
      await coordinator.resolveOutputDialog(start, proceed: true)
      expectEqual(stop?.command, .stop)
      expectEqual(stopAtStartup, stop)
      expectTrue(document.outputDialog == nil)
      expectTrue(session.recordService == nil)
      expectEqual(document.operationErrors.count, 1)
      await workspace.close()
    }

    @Test(
      "LUB-1051: A failed save before output leaves its reason to AppKit", .timeLimit(.minutes(1)),
      arguments: [WorkspaceOutputCommand.start, .resume])
    func failedSaveDoesNotStart(_ command: WorkspaceOutputCommand) async throws {
      let workspace = try await SavedWorkspace()
      workspace.saveForOutput(succeeds: false)
      let document = workspace.document
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      workspace.coordinator.recordingSession.state = initial
      workspace.editOutputSettings()
      await workspace.coordinator.perform(.startPauseOutput)
      let dialog = try require(document.outputDialog)
      expectEqual(dialog.command, command)
      expectEqual(workspace.saveCount, 0)
      await workspace.coordinator.resolveOutputDialog(dialog, proceed: true)
      expectEqual(workspace.saveCount, 1)
      expectEqual(document.recordingState, initial)
      // AppKit presents the reason itself, so a second dialog would repeat it.
      expectTrue(document.operationErrors.isEmpty)
      expectEqual(
        document.outputFailureMessage, "The Workspace was not saved, so output did not start.")
      await workspace.close()
    }

    @Test(
      "LUB-1088: An output request waits for its own confirmation and Cancel keeps the state",
      .timeLimit(.minutes(1)), arguments: WorkspaceOutputCommand.allCases)
    func cancelOutputCommand(_ command: WorkspaceOutputCommand) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let state: WorkspaceRecordingState =
        switch command {
        case .start: .idle
        case .resume: .paused
        case .pause, .stop: .recording
        }
      coordinator.recordingSession.state = state
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      expectEqual(dialog.command, command)
      expectEqual(coordinator.recordingSession.state, state)
      expectTrue(WorkspaceOutputCommand.allCases.allSatisfy { !$0.isEnabled(in: coordinator) })
      await coordinator.perform(.stopOutput)
      expectEqual(workspace.document.outputDialog, dialog)
      await coordinator.resolveOutputDialog(dialog, proceed: false)
      expectTrue(workspace.document.outputDialog == nil)
      expectEqual(coordinator.recordingSession.state, state)
      expectTrue(command.isEnabled(in: coordinator))
      // A queued response to an earlier sheet cannot confirm its replacement.
      await command.perform(in: coordinator)
      let replacement = try require(workspace.document.outputDialog)
      await coordinator.resolveOutputDialog(dialog, proceed: true)
      expectEqual(workspace.document.outputDialog, replacement)
      await coordinator.resolveOutputDialog(replacement, proceed: false)
      expectTrue(workspace.document.operationErrors.isEmpty)
      await coordinator.stopOutput()
      await workspace.close()
    }

    @Test(
      "LUB-1088: A confirmation lists local recording only for enabled Canvases",
      arguments: [
        (WorkspaceOutputCommand.start, true, false, false, false),
        (.resume, true, true, false, true),
        (.start, true, false, true, true),
        (.resume, false, true, true, false),
      ])
    func recordingDestination(
      command: WorkspaceOutputCommand, enabled: Bool, landscape: Bool, portrait: Bool, listed: Bool
    ) async {
      let document = WorkspaceDocument()
      document.editWorkspace(undoManager: nil) {
        $0.outputSettings.youtubeEnabled = true
        $0.outputSettings.recordingEnabled = enabled
        $0.outputSettings.recordingSettings = .with {
          $0.recordsLandscape = landscape
          $0.recordsPortrait = portrait
        }
      }
      let view = WorkspaceOutputDialogView(
        dialog: .init(command, settings: document.workspaceOutputSettings), respond: { _, _ in })
      expectTrue(view.message.contains("YouTube"))
      expectEqual(view.message.contains("local recording"), listed)
      await document.shutdown()
    }

    @Test(
      "LUB-1088: A queued confirmation cannot approve a new destination",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume])
    func destinationChangesBeforeResponse(_ command: WorkspaceOutputCommand) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.state = initial
      workspace.saveForOutput(succeeds: false)
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      let view = WorkspaceOutputDialogView(dialog: dialog, respond: { _, _ in })
      let original = view.message
      expectTrue(original.contains("local recording"))
      // The button enqueues a Task. Edit the destinations before its response runs.
      let answer = Task { await coordinator.resolveOutputDialog(dialog, proceed: true) }
      workspace.document.editWorkspace(undoManager: nil) {
        $0.outputSettings.youtubeEnabled = true
      }
      expectEqual(view.message, original)
      await answer.value
      expectEqual(workspace.saveCount, 0)
      expectEqual(coordinator.recordingSession.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectTrue(workspace.document.outputDialog == nil)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      await workspace.close()
    }

    @Test(
      "LUB-1088: Changing the default recording folder requires a new confirmation",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume])
    func recordingFolderChangesBeforeResponse(_ command: WorkspaceOutputCommand) async throws {
      let suite = "RecordingFolderConfirmation.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let settings = ApplicationSettingsStore(userDefaults: defaults)
      let workspace = try await SavedWorkspace(appletData: .init(userDefaults: defaults))
      let coordinator = workspace.coordinator!
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.applicationSettings = settings
      coordinator.recordingSession.state = initial
      workspace.editOutputSettings()
      // Stop at the save even if the stale confirmation is accepted.
      workspace.saveForOutput(succeeds: false)
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      settings.saveApplicationOutputPreferences(.init(defaultOutputFolderPath: folder.path))
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      expectTrue(!String(reflecting: dialog).contains(folder.lastPathComponent))
      let original = try require(coordinator.outputDialogDestinations)
      expectTrue(!String(reflecting: original).contains(folder.lastPathComponent))
      settings.saveApplicationOutputPreferences(
        .init(defaultOutputFolderPath: folder.path + "-new"))
      await coordinator.resolveOutputDialog(dialog, proceed: true)
      expectEqual(workspace.saveCount, 0)
      expectEqual(coordinator.recordingSession.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectTrue(workspace.document.outputDialog == nil)
      expectTrue(coordinator.outputDialogDestinations == nil)
      expectTrue(!coordinator.transactionalCommands.isStalled)
      expectEqual(workspace.document.operationErrors.count, 1)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      // Only a new request can authorize the new folder.
      workspace.document.operationErrors.removeAll()
      await command.perform(in: coordinator)
      let retry = try require(workspace.document.outputDialog)
      expectEqual(
        coordinator.outputDialogDestinations?.recordingFolder?.url.path, folder.path + "-new")
      await coordinator.resolveOutputDialog(retry, proceed: true)
      expectEqual(workspace.saveCount, 1)
      expectTrue(workspace.document.operationErrors.isEmpty)
      await workspace.close()
    }

    enum RecordingRoute: CaseIterable {
      case portrait, workspace, sameFolder, disabled, noCanvas
    }

    @Test(
      "LUB-1088: Only a change to the effective recording folder invalidates a save",
      .timeLimit(.minutes(1)), arguments: RecordingRoute.allCases)
    func recordingFolderChangesWhileSaving(_ route: RecordingRoute) async throws {
      let suite = "RecordingFolderSave.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let settings = ApplicationSettingsStore(userDefaults: defaults)
      let data = streamKeyData(defaults, stored: .init(initialState: Data("[]".utf8)))
      let workspace = try await SavedWorkspace(appletData: data)
      let id = try require(workspace.document.externalID.flatMap(UUID.init(uuidString:)))
      let coordinator = workspace.coordinator!
      coordinator.recordingSession.applicationSettings = settings
      let folder = FileManager.default.temporaryDirectory.path
      if route == .workspace { data.recordingFolderPaths[id] = folder + "/override" }
      workspace.document.editWorkspace(undoManager: nil) {
        $0.outputSettings.youtubeEnabled = true
        $0.outputSettings.recordingEnabled = route != .disabled
        $0.outputSettings.recordingSettings = .with {
          $0.recordsLandscape = false
          $0.recordsPortrait = route != .noCanvas
        }
      }
      var saved = false
      coordinator.saveDocumentForOutput = { [unowned workspace] in
        try await saveWorkspaceDocument(workspace.document, to: workspace.fileURL!)
        saved = true
        if route == .sameFolder {
          data.recordingFolderPaths[id] = ApplicationOutputPreferences.standardMoviesDirectory.path
        }
        settings.saveApplicationOutputPreferences(.init(defaultOutputFolderPath: folder))
        return true
      }
      var started = false
      do {
        try await coordinator.startOutput { started = true }
      } catch {
        expectEqual(route, .portrait)
        expectEqual(
          error.localizedDescription,
          WorkspaceV4RecordingSession.outputSettingsChanged.localizedDescription)
      }
      expectTrue(saved)
      expectEqual(started, route != .portrait)
      expectEqual(coordinator.recordingSession.state, .idle)
      await workspace.close()
    }

    @Test(
      "LUB-1088: Recheck the recording folder after capture access",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume])
    func recordingFolderChangesDuringStartup(_ command: WorkspaceOutputCommand) async throws {
      let suite = "RecordingFolderStartup.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let data = WorkspaceAppletData(userDefaults: defaults)
      let workspace = try await SavedWorkspace(appletData: data)
      let id = try require(workspace.document.externalID.flatMap(UUID.init(uuidString:)))
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      data.recordingFolderPaths[id] = folder.path
      let coordinator = workspace.coordinator!
      let session = coordinator.recordingSession
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      session.state = initial
      let notify = session.stateDidChange
      session.stateDidChange = { state in
        notify?(state)
        // A probe of the unconfirmed folder would fail with a file error.
        if state == .starting { data.recordingFolderPaths[id] = folder.path + "/missing" }
      }
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      await coordinator.resolveOutputDialog(dialog, proceed: true)
      expectEqual(data.recordingFolderPaths[id], folder.path + "/missing")
      expectEqual(session.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectTrue(session.sessionOutputSettings == nil)
      expectTrue(session.recordService == nil)
      try expectTrue(FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
      expectEqual(workspace.document.operationErrors.count, 1)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      await workspace.close()
    }

    private func streamKeyData(
      _ defaults: UserDefaults, stored: OSAllocatedUnfairLock<Data>
    ) -> WorkspaceAppletData {
      WorkspaceAppletData(
        userDefaults: defaults,
        streamKeyKeychainOperations: .init(
          copyMatching: { _, result in
            result?.pointee = stored.withLock { $0 } as CFData
            return errSecSuccess
          },
          add: { _, _ in errSecSuccess }, update: { _, _ in errSecSuccess },
          delete: { _ in errSecItemNotFound }))
    }

    @Test(
      "LUB-1088: A Twitch confirmation cannot authorize a different stream key or a live broadcast",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume], [false, true])
    func twitchKeyChangesBeforeResponse(_ command: WorkspaceOutputCommand, reassign: Bool)
      async throws
    {
      let suite = "TwitchOutputConfirmation.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      var key = TwitchStreamKeyConfiguration(
        id: "first", name: "Channel", streamKey: "fixture?bandwidthtest=true")
      let other = TwitchStreamKeyConfiguration(id: "second", name: "Other", streamKey: "other")
      let stored = OSAllocatedUnfairLock(initialState: try JSONEncoder().encode([key, other]))
      let data = streamKeyData(defaults, stored: stored)
      let workspace = try await SavedWorkspace(appletData: data)
      let id = try require(workspace.document.externalID.flatMap(UUID.init(uuidString:)))
      data.twitchStreamKeyIDs[id] = key.id
      workspace.document.editWorkspace(undoManager: nil) { $0.outputSettings.twitchEnabled = true }
      // Never contact an ingest server, even if a stale confirmation is accepted.
      workspace.saveForOutput(succeeds: false)
      let coordinator = workspace.coordinator!
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.state = initial
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      let answer = Task { await coordinator.resolveOutputDialog(dialog, proceed: true) }
      if reassign {
        data.twitchStreamKeyIDs[id] = other.id
      } else {
        key.isBandwidthTest = false
        let updated = try JSONEncoder().encode([key, other])
        stored.withLock { $0 = updated }
      }
      await answer.value
      expectEqual(workspace.saveCount, 0)
      expectEqual(coordinator.recordingSession.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      await workspace.close()
    }

    @Test(
      "LUB-1088: Recheck Twitch settings and the selected key after capture access",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume], [false, true])
    func twitchChangesDuringSessionStartup(_ command: WorkspaceOutputCommand, disableTwitch: Bool)
      async throws
    {
      let suite = "TwitchSessionStartup.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      // An invalid endpoint prevents any network request if the guard regresses.
      var key = TwitchStreamKeyConfiguration(
        id: "test", name: "Channel", serverURL: "", streamKey: "fixture?bandwidthtest=true")
      let stored = OSAllocatedUnfairLock(initialState: try JSONEncoder().encode([key]))
      let data = streamKeyData(defaults, stored: stored)
      let workspace = try await SavedWorkspace(recordingEnabled: false, appletData: data)
      let id = try require(workspace.document.externalID.flatMap(UUID.init(uuidString:)))
      data.twitchStreamKeyIDs[id] = key.id
      workspace.document.editWorkspace(undoManager: nil) { $0.outputSettings.twitchEnabled = true }
      workspace.saveForOutput()
      let coordinator = workspace.coordinator!
      let session = coordinator.recordingSession
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      session.state = initial
      let notify = session.stateDidChange
      key.isBandwidthTest = false
      let replacement = try JSONEncoder().encode([key])
      var reachedStartup = false
      session.stateDidChange = { [weak document = workspace.document] state in
        notify?(state)
        if state == .starting {
          reachedStartup = true
          if disableTwitch {
            document?.editWorkspace(undoManager: nil) {
              $0.outputSettings.twitchEnabled = false
            }
          } else {
            stored.withLock { $0 = replacement }
          }
        }
      }
      await command.perform(in: coordinator)
      let dialog = try require(workspace.document.outputDialog)
      expectTrue(!String(reflecting: dialog).contains("fixture"))
      await coordinator.resolveOutputDialog(dialog, proceed: true)
      expectTrue(reachedStartup)
      expectEqual(session.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectTrue(session.sessionOutputSettings == nil)
      expectEqual(workspace.document.operationErrors.count, 1)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      await workspace.close()
    }

    @Test(
      "LUB-1088: Validate only active YouTube stream keys across a save",
      .timeLimit(.minutes(1)), arguments: [true, false])
    func youtubeKeyChangesWhileSaving(usesPortrait: Bool) async throws {
      let suite = "YouTubeOutputConfirmation.\(UUID())"
      let defaults = try require(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let landscape = YouTubeRTMPSStreamKeyConfiguration(
        id: "horizontal", name: "Landscape", streamURL: "rtmps://example.com/live", streamKey: "a")
      var portrait = YouTubeRTMPSStreamKeyConfiguration(
        id: "vertical", name: "Portrait", streamURL: "rtmps://example.com/live", streamKey: "b")
      let stored = OSAllocatedUnfairLock(
        initialState: try JSONEncoder().encode([landscape, portrait]))
      let data = streamKeyData(defaults, stored: stored)
      let workspace = try await SavedWorkspace(appletData: data)
      let id = try require(workspace.document.externalID.flatMap(UUID.init(uuidString:)))
      data.landscapeYouTubeLiveStreamIDs[id] = landscape.id
      data.portraitYouTubeLiveStreamIDs[id] = portrait.id
      workspace.document.editWorkspace(undoManager: nil) {
        $0.outputSettings.youtubeEnabled = true
        $0.outputSettings.youtubeSettings = .with {
          $0.ingestMode = usesPortrait ? .dualRtmps : .landscapeRtmps
        }
      }
      let coordinator = workspace.coordinator!
      portrait.streamKey = "replacement"
      let updated = try JSONEncoder().encode([landscape, portrait])
      coordinator.saveDocumentForOutput = { [unowned workspace] in
        try await saveWorkspaceDocument(workspace.document, to: workspace.fileURL!)
        stored.withLock { $0 = updated }
        return true
      }
      var started = false
      do {
        try await coordinator.startOutput { started = true }
      } catch {
        expectTrue(usesPortrait)
        expectEqual(
          error.localizedDescription,
          "Output settings changed. Review the destinations and start output again.")
      }
      expectEqual(started, !usesPortrait)
      expectEqual(coordinator.recordingSession.state, .idle)
      await workspace.close()
    }

    @Test(
      "LUB-1088: An external change cannot replace the confirmed outputs",
      .timeLimit(.minutes(1)), arguments: [WorkspaceOutputCommand.start, .resume])
    func outputChangesDuringPreparation(_ command: WorkspaceOutputCommand) async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let initial: WorkspaceRecordingState = command == .resume ? .paused : .idle
      coordinator.recordingSession.state = initial
      workspace.editOutputSettings()
      coordinator.saveDocumentForOutput = { [unowned workspace] in
        workspace.document.editWorkspace(undoManager: nil) {
          $0.outputSettings.youtubeEnabled = true
        }
        try await saveWorkspaceDocument(workspace.document, to: workspace.fileURL!)
        return true
      }
      var started = false
      await #expect(throws: (any Error).self) {
        try await coordinator.startOutput { started = true }
      }
      expectTrue(!started)
      expectEqual(coordinator.recordingSession.state, initial)
      expectEqual(workspace.document.recordingState, initial)
      expectTrue(!workspace.document.isOutputActive)
      expectEqual(
        workspace.document.operationErrors.first?.localizedFailureReason,
        "Output settings changed. Review the destinations and start output again.")
      await workspace.close()
    }

    @Test("LUB-1088: Pause and Stop commit only when confirmed", .timeLimit(.minutes(1)))
    func confirmPauseAndStop() async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      coordinator.recordingSession.state = .recording
      await coordinator.perform(.startPauseOutput)
      let pause = try require(workspace.document.outputDialog)
      expectEqual(pause.command, .pause)
      await coordinator.resolveOutputDialog(pause, proceed: true)
      expectEqual(workspace.document.recordingState, .paused)
      await coordinator.perform(.stopOutput)
      let stop = try require(workspace.document.outputDialog)
      expectEqual(stop.command, .stop)
      expectEqual(workspace.document.recordingState, .paused)
      await coordinator.resolveOutputDialog(stop, proceed: true)
      expectEqual(workspace.document.recordingState, .idle)
      expectTrue(workspace.document.operationErrors.isEmpty)
      await workspace.close()
    }

    @Test("LUB-1088: A failed session invalidates a pending Pause", .timeLimit(.minutes(1)))
    func stalePauseCannotStart() async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      coordinator.recordingSession.state = .recording
      await coordinator.perform(.startPauseOutput)
      let pause = try require(workspace.document.outputDialog)
      coordinator.recordingSession.state = .failed("Session ended")
      await coordinator.resolveOutputDialog(pause, proceed: true)
      expectEqual(workspace.document.recordingState, .failed("Session ended"))
      expectTrue(workspace.document.outputDialog == nil)
      expectTrue(workspace.document.operationErrors.isEmpty)
      await workspace.close()
    }

    @Test("LUB-1088: Cancelling the Pause sheet keeps output active", .timeLimit(.minutes(1)))
    func cancelPauseSheet() async throws {
      let workspace = try await SavedWorkspace()
      let coordinator = workspace.coordinator!
      let window = NSWindow(
        contentRect: .init(x: 0, y: 0, width: 600, height: 320),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = NSHostingView(
        rootView: Color.clear.frame(width: 600, height: 320)
          .workspaceOutputStartSheet(document: workspace.document) { dialog, proceed in
            Task { await coordinator.resolveOutputDialog(dialog, proceed: proceed) }
          })
      window.orderFront(nil)
      await settleWorkspaceToolbar(window)
      func buttons() async throws -> [String: NSObject] {
        for _ in 0..<100 {
          try await Task.sleep(for: .milliseconds(30))
          guard let content = window.attachedSheet?.contentView else { continue }
          var buttons: [String: NSObject] = [:]
          for element in workspaceAXElements(in: content, role: .button) {
            if let id = workspaceAXObject(element, "accessibilityIdentifier") as? String {
              buttons[id] = element
            }
          }
          if buttons["workspace.output.cancel"] != nil { return buttons }
        }
        return [:]
      }
      try await coordinator.startOutput { coordinator.recordingSession.state = .recording }
      await coordinator.perform(.startPauseOutput)
      let pause = try await buttons()
      expectEqual(Set(pause.keys), ["workspace.output.cancel", "workspace.output.confirm"])
      let cancel: AnyObject = try require(pause["workspace.output.cancel"])
      expectTrue(cancel.accessibilityPerformPress?() == true)
      await drainWorkspaceTestTasks()
      expectTrue(workspace.document.outputDialog == nil)
      expectEqual(workspace.document.recordingState, .recording)
      await coordinator.stopOutput()
      await workspace.close()
    }
  }
}
