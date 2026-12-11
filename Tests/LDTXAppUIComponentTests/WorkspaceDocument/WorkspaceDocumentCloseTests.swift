// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletUI
import Synchronization
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Workspace asynchronous close", .serialized)
  @MainActor
  struct WorkspaceDocumentCloseIntegrationTestSuite {
    @Test("LUB-1051: Native review precedes resource drain and close", arguments: [true, false])
    func nativeReviewPrecedesResourceDrainAndClose(allowed: Bool) async throws {
      let document = CloseReviewDocument(allowed: allowed)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      document.addWindowController(NSWindowController(window: window))
      var drainCalls = 0
      var finishDrain: CheckedContinuation<Void, Never>?
      let gate = WorkspaceDocumentCloseCoordinator(closeWorkspace: {
        drainCalls += 1
        await withCheckedContinuation { finishDrain = $0 }
        return true
      })
      gate.attach(to: window)
      expectTrue(!gate.windowShouldClose(window))
      for _ in 0..<1000 where document.reviews == 0 || (allowed && finishDrain == nil) {
        await Task.yield()
      }
      expectEqual(document.reviews, 1)
      expectEqual(document.closes, 0)
      expectEqual(drainCalls, (allowed ? 1 : 0))
      if allowed {
        finishDrain?.resume()
        for _ in 0..<1000 where document.closes == 0 { await Task.yield() }
        expectEqual(document.closes, 1)
      }
      gate.detach()
      document.close()
    }

    @Test("LUB-1051: Pending activity defers and coalesces close without blocking main actor")
    func pendingActivityDefersAndCoalescesCloseWithoutBlockingMainActor() async throws {
      let document = NSDocument()
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      let controller = NSWindowController(window: window)
      document.addWindowController(controller)
      let target = CloseTarget()
      let button = try require(window.standardWindowButton(.closeButton))
      button.target = target
      button.action = #selector(CloseTarget.close(_:))
      let gate = WorkspaceDocumentCloseCoordinator()
      gate.attach(to: window)
      defer {
        gate.detach()
        document.close()
      }
      var finishActivity: (() -> Void)?
      let activityStarted = AsyncStream<Void>.makeStream()
      document.performActivity(withSynchronousWaiting: false) {
        finishActivity = $0
        activityStarted.continuation.yield(())
        activityStarted.continuation.finish()
      }
      var activity = activityStarted.stream.makeAsyncIterator()
      _ = await activity.next()
      expectTrue(finishActivity != nil)
      for _ in 0..<3 {
        NSApplication.shared.sendAction(
          try require(button.action), to: button.target, from: button)
      }
      expectEqual(target.calls, 0)
      // This MainActor work must run while closure is queued behind document activity.
      await Task.yield()
      expectEqual(target.calls, 0)
      finishActivity?()
      finishActivity = nil
      for _ in 0..<100 where target.calls == 0 { await Task.yield() }
      expectEqual(target.calls, 1)
      gate.detach()
      expectTrue(button.target === target)
      expectEqual(button.action, #selector(CloseTarget.close(_:)))
    }

    @Test("LUB-1051: Detach and reattach rejects an earlier queued close")
    func detachAndReattachRejectsAnEarlierQueuedClose() async throws {
      let document = NSDocument()
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      document.addWindowController(NSWindowController(window: window))
      let button = try require(window.standardWindowButton(.closeButton))
      let target = CloseTarget()
      button.target = target
      button.action = #selector(CloseTarget.close(_:))
      var gate: WorkspaceDocumentCloseCoordinator? = WorkspaceDocumentCloseCoordinator()
      gate?.attach(to: window)
      defer {
        gate?.detach()
        document.close()
      }
      let started = AsyncStream<Void>.makeStream()
      var finish: (() -> Void)?
      document.performActivity(withSynchronousWaiting: false) {
        finish = $0
        started.continuation.yield(())
        started.continuation.finish()
      }
      var waiting = started.stream.makeAsyncIterator()
      _ = await waiting.next()
      NSApplication.shared.sendAction(try require(button.action), to: button.target, from: button)
      gate?.detach()
      gate?.attach(to: window)
      finish?()
      finish = nil
      let drained = AsyncStream<Void>.makeStream()
      document.performActivity(withSynchronousWaiting: false) { completion in
        completion()
        drained.continuation.yield(())
        drained.continuation.finish()
      }
      var completed = drained.stream.makeAsyncIterator()
      _ = await completed.next()
      expectEqual(target.calls, 0)
      gate = nil
      expectTrue(button.target === target)
      expectEqual(button.action, #selector(CloseTarget.close(_:)))
    }

    @Test("LUB-1051: Repeated save while writing then close keeps latest content")
    func repeatedSaveWhileWritingThenCloseKeepsLatestContent() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("ldtxworkspace")
      defer { try? FileManager.default.removeItem(at: root) }
      let source = WorkspaceDocument()
      let baseline = try await source.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      try WorkspaceBundleWriterV4().write(baseline, to: root)
      source.stateService.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = "First save"
      }
      let first = try await source.snapshot(contentType: WorkspaceDocument.readableContentTypes[0])
      let document = SaveBridgeDocument(snapshot: first)
      document.fileURL = root
      document.fileType = WorkspaceDocument.readableContentTypes[0].identifier
      document.updateChangeCount(.changeDone)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      document.addWindowController(NSWindowController(window: window))
      let gate = WorkspaceDocumentCloseCoordinator()
      gate.attach(to: window)
      let actions = WorkspaceDocumentActions(stateService: source.stateService, window: window)
      let closed = AsyncStream<Void>.makeStream()
      let observer = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { _ in
        closed.continuation.yield(())
        closed.continuation.finish()
      }
      defer {
        document.release.signal()
        gate.detach()
        document.close()
        NotificationCenter.default.removeObserver(observer)
      }
      var started = document.started.stream.makeAsyncIterator()
      actions.saveDocument(nil)
      _ = await started.next()
      let termination = WorkspaceDocumentTermination(documents: { [document] })
      let reviewed = AsyncStream<Void>.makeStream()
      var reviews = 0
      termination.request {
        reviews += 1
        reviewed.continuation.yield(())
      }
      termination.request { Issue.record("A repeated pending Quit must be coalesced") }

      source.stateService.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = "Latest queued save"
      }
      let latest = try await source.snapshot(contentType: WorkspaceDocument.readableContentTypes[0])
      document.snapshot.withLock { $0 = latest }
      document.updateChangeCount(.changeDone)
      actions.saveDocument(nil)
      let button = try require(window.standardWindowButton(.closeButton))
      NSApplication.shared.sendAction(try require(button.action), to: button.target, from: button)
      document.release.signal()
      _ = await started.next()
      document.release.signal()
      var didClose = closed.stream.makeAsyncIterator()
      _ = await didClose.next()
      var review = reviewed.stream.makeAsyncIterator()
      _ = await review.next()
      reviewed.continuation.finish()
      expectEqual(reviews, 1)
      expectTrue(!document.timedOut.withLock { $0 })
      try expectEqual(WorkspaceBundleReaderV4(at: root).read(), latest)
    }

    @Test("LUB-1051: Delayed save then close persists latest captured content", arguments: [1, 3])
    func delayedSaveThenClosePersistsLatestCapturedContent(saveCount: Int) async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("ldtxworkspace")
      defer { try? FileManager.default.removeItem(at: root) }
      let source = WorkspaceDocument()
      source.stateService.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = "Latest confirmed content"
      }
      let snapshot = try await source.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      let document = SaveBridgeDocument(snapshot: snapshot)
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
        styleMask: [.titled, .closable], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      document.addWindowController(NSWindowController(window: window))
      let gate = WorkspaceDocumentCloseCoordinator(closeWorkspace: { true })
      gate.attach(to: window)
      let closed = AsyncStream<Void>.makeStream()
      let closeObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: window, queue: .main
      ) { _ in
        closed.continuation.yield(())
        closed.continuation.finish()
      }
      defer {
        NotificationCenter.default.removeObserver(closeObserver)
        document.release.signal()
        gate.detach()
        document.close()
      }
      var started = document.started.stream.makeAsyncIterator()
      for index in 0..<saveCount {
        source.stateService.editWorkspace(undoManager: nil) { workspace in
          workspace.definition.displayName = "Confirmed save \(index)"
        }
        let expected = try await source.snapshot(
          contentType: WorkspaceDocument.readableContentTypes[0])
        document.snapshot.withLock { $0 = expected }
        let completion = AsyncStream<Bool>.makeStream()
        document.performActivity(withSynchronousWaiting: false) { finishActivity in
          document.continueActivity {
            document.save(
              to: root, ofType: WorkspaceDocument.readableContentTypes[0].identifier,
              for: index == 0 ? .saveAsOperation : .saveOperation
            ) { error in
              completion.continuation.yield(error == nil)
              completion.continuation.finish()
              finishActivity()
            }
          }
        }
        _ = await started.next()
        if index == saveCount - 1 {
          let button = try require(window.standardWindowButton(.closeButton))
          NSApplication.shared.sendAction(
            try require(button.action), to: button.target, from: button)
        }
        // This main-thread continuation is intentionally required by the writer.
        DispatchQueue.main.async { document.release.signal() }
        var saved = completion.stream.makeAsyncIterator()
        await expectEqual(saved.next(), true)
        expectTrue(!document.timedOut.withLock { $0 })
        try expectEqual(WorkspaceBundleReaderV4(at: root).read(), expected)
      }
      var didClose = closed.stream.makeAsyncIterator()
      await expectTrue(didClose.next() != nil)
    }

    @Test("LUB-1051: Failed delayed save preserves disk and unsaved content")
    func failedDelayedSavePreservesDiskAndUnsavedContent() async throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("ldtxworkspace")
      defer { try? FileManager.default.removeItem(at: root) }
      let source = WorkspaceDocument()
      expectTrue(source.workspaceSnapshot == nil)
      let baseline = try await source.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      try WorkspaceBundleWriterV4().write(baseline, to: root)
      // Neither capture nor Writer IO confirms a canonical read on the source.
      expectTrue(source.workspaceSnapshot == nil)
      source.stateService.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.displayName = "Unsaved after failure"
      }
      let changed = try await source.snapshot(
        contentType: WorkspaceDocument.readableContentTypes[0])
      expectTrue(source.workspaceSnapshot == nil)
      expectTrue(changed != baseline)
      let document = SaveBridgeDocument(snapshot: changed, fail: true)
      document.fileURL = root
      document.fileType = WorkspaceDocument.readableContentTypes[0].identifier
      document.updateChangeCount(.changeDone)
      defer { document.close() }
      let completion = AsyncStream<Bool>.makeStream()
      document.save(to: root, ofType: document.fileType!, for: .saveOperation) { error in
        completion.continuation.yield(error != nil)
        completion.continuation.finish()
      }
      var started = document.started.stream.makeAsyncIterator()
      _ = await started.next()
      document.release.signal()
      var failed = completion.stream.makeAsyncIterator()
      await expectEqual(failed.next(), true)
      expectTrue(document.isDocumentEdited)
      expectTrue(!document.timedOut.withLock { $0 })
      try expectEqual(WorkspaceBundleReaderV4(at: root).read(), baseline)
      expectTrue(source.workspaceSnapshot == nil)
      expectEqual(source.workspace, changed)
      expectTrue(source.workspace != baseline)
      expectEqual(document.snapshot.withLock { $0 }, changed)
    }
  }
}

@MainActor
private final class CloseTarget: NSObject {
  var calls = 0
  @objc func close(_ sender: Any?) { calls += 1 }
}

/// Models the SwiftUI bridge's worker -> MainActor completion dependency without
/// an indefinitely hung test process. AppKit still performs the actual safe save.
@MainActor
private final class SaveBridgeDocument: NSDocument {
  override nonisolated class var writableTypes: [String] {
    [WorkspaceDocument.readableContentTypes[0].identifier]
  }
  override func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] {
    Self.writableTypes
  }
  nonisolated let snapshot: Mutex<WorkspaceV4Bundle>
  nonisolated let fail: Bool
  nonisolated let release = DispatchSemaphore(value: 0)
  nonisolated let timedOut = Mutex(false)
  nonisolated let started = AsyncStream<Void>.makeStream()

  init(snapshot: WorkspaceV4Bundle, fail: Bool = false) {
    self.snapshot = Mutex(snapshot)
    self.fail = fail
    super.init()
  }

  override nonisolated func canAsynchronouslyWrite(
    to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType
  ) -> Bool { true }

  override nonisolated func write(to url: URL, ofType typeName: String) throws {
    let captured = snapshot.withLock { $0 }
    unblockUserInteraction()
    DispatchQueue.main.async { [self] in
      started.continuation.yield(())
    }
    // The release arrives only after the start notice hops to the main actor and the test
    // resumes there, so a busy CI runner can delay it by seconds. The limit only keeps a
    // write that is never released from hanging the suite.
    if release.wait(timeout: .now() + 30) == .timedOut {
      timedOut.withLock { $0 = true }
    }
    if fail { throw CocoaError(.fileWriteNoPermission) }
    try WorkspaceBundleWriterV4().write(captured, to: url)
  }
}

@MainActor private final class CloseReviewDocument: NSDocument {
  let allowed: Bool
  var reviews = 0
  var closes = 0
  init(allowed: Bool) {
    self.allowed = allowed
    super.init()
  }
  required init?(coder: NSCoder) { fatalError("unavailable") }
  override func canClose(
    withDelegate delegate: Any, shouldClose selector: Selector?,
    contextInfo: UnsafeMutableRawPointer?
  ) {
    reviews += 1
    guard let target = delegate as? NSObject, let selector else { return }
    typealias Completion =
      @convention(c) (AnyObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
    let completion = unsafeBitCast(target.method(for: selector), to: Completion.self)
    completion(target, selector, self, allowed, contextInfo)
  }
  override func close() {
    closes += 1
  }
}
