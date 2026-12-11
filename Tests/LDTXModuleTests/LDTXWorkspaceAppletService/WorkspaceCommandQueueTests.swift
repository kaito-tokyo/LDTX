// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import Testing

@Suite(.tags(.easy))
@MainActor
struct WorkspaceCommandQueueIntegrationTestSuite {
  private let cause = NSError(domain: "command-test", code: 42)

  @Test("LUB-1051: Validates before creating a queue item without stall or retry increment")
  func validatesBeforeCreatingAQueueItemWithoutStallOrRetryIncrement() async {
    var executed = false
    var repaired = false
    var validations = 0
    let queue = WorkspaceCommandQueue(label: "test.preflight") { _, _ in }
    let outcome = await queue.submit(
      .switchProgram,
      validate: {
        validations += 1
        throw cause
      },
      reconcile: { repaired = true }, operation: { executed = true })
    guard case .rejected = outcome else {
      Issue.record("Invalid input must be rejected")
      return
    }
    expectEqual(validations, 1)
    expectTrue(!executed)
    expectTrue(!repaired)
    expectEqual(queue.pendingCommandCount, 0)
    expectTrue(!queue.isStalled)
    expectEqual(queue.retryNumber, 0)
    guard case .succeeded = await queue.submit(.switchProgram, operation: {}) else {
      Issue.record("Validation failure must not stall valid work")
      return
    }
  }

  @Test("LUB-1051: Explicit resume accepts new items without replaying invalidated work")
  func explicitResumeAcceptsNewItemsWithoutReplayingInvalidatedWork() async throws {
    let entered = TaskQueueAsyncSignal()
    let fail = TaskQueueAsyncSignal()
    var oldPendingRan = false
    var newRan = 0
    var failedExecutions = 0
    let queue = WorkspaceCommandQueue(label: "test.new-items") { _, _ in }
    let running = Task {
      await queue.submit(.switchProgram) {
        failedExecutions += 1
        entered.signal()
        await fail.wait()
        throw cause
      }
    }
    await entered.wait()
    let discarded = Task { await queue.submit(.switchProgram) { oldPendingRan = true } }
    for _ in 0..<1_000 where queue.pendingCommandCount != 2 { await Task.yield() }
    try require(queue.pendingCommandCount == 2)
    fail.signal()
    _ = await running.value
    guard case .rejected = await discarded.value else {
      Issue.record("Expected discarded item")
      return
    }
    expectEqual(queue.retryNumber, 1)
    for _ in 0..<10 { await Task.yield() }
    expectEqual(failedExecutions, 1)
    async let firstResume: Void = queue.resumeForNewRequests()
    async let secondResume: Void = queue.resumeForNewRequests()
    _ = await (firstResume, secondResume)
    expectTrue(!queue.isStalled)
    expectEqual(queue.retryNumber, 1)
    guard case .succeeded = await queue.submit(.switchProgram, operation: { newRan += 1 }) else {
      Issue.record("Expected a new successful item")
      return
    }
    expectTrue(!oldPendingRan)
    expectEqual(newRan, 1)
    expectEqual(failedExecutions, 1)
    _ = await queue.submit(.switchProgram) { throw cause }
    expectEqual(queue.retryNumber, 2)
    _ = await queue.submit(.switchProgram) { oldPendingRan = true }
    expectEqual(queue.retryNumber, 2)
    expectTrue(!oldPendingRan)
  }

  @Test(
    "LUB-1051: Normal failure repairs before stall and reports one aggregate without running successors",
    .timeLimit(.minutes(1)))
  func normalFailureRepairsBeforeStallAndReportsOneAggregateWithoutRunningSuccessors() async throws
  {
    let entered = TaskQueueAsyncSignal()
    let fail = TaskQueueAsyncSignal()
    let repairEntered = TaskQueueAsyncSignal()
    let finishRepair = TaskQueueAsyncSignal()
    var repaired: [WorkspaceTransactionalCommand] = []
    var reportCount = 0
    var notificationBatches: [[WorkspaceCommandFailureNotification]] = []
    var ranSuccessor = false
    weak var observedQueue: WorkspaceCommandQueue?
    let queue = WorkspaceCommandQueue(label: "test.normal-recovery") { notifications, _ in
      reportCount += 1
      notificationBatches.append(notifications)
      expectEqual(repaired.count, 3)
      // Only the admitted batch is reported synchronously at the Stall boundary.
      // A later unadmitted request can finish rejection after explicit Resume.
      if reportCount == 1 { expectEqual(observedQueue?.isStalled, true) }
      expectEqual(observedQueue?.isRecovering, false)
      expectEqual(observedQueue?.retryNumber, 1)
    }
    observedQueue = queue
    let running = Task {
      await queue.submit(
        .reconstructRuntime,
        reconcile: {
          repairEntered.signal()
          await finishRepair.wait()
          repaired.append(.reconstructRuntime)
        }
      ) {
        entered.signal()
        await fail.wait()
        throw cause
      }
    }
    await entered.wait()
    let second = Task {
      await queue.submit(
        .switchProgram, reconcile: { repaired.append(.switchProgram) },
        operation: { ranSuccessor = true })
    }
    let third = Task {
      await queue.submit(
        .closeWorkspace, reconcile: { repaired.append(.closeWorkspace) },
        operation: { ranSuccessor = true })
    }
    for _ in 0..<1_000 where queue.pendingCommandCount != 3 { await Task.yield() }
    try require(queue.pendingCommandCount == 3)
    fail.signal()
    await repairEntered.wait()
    expectTrue(queue.isRecovering)
    expectTrue(!queue.isStalled)
    expectEqual(queue.retryNumber, 0)
    expectEqual(reportCount, 0)
    expectTrue(!ranSuccessor)
    // This request arrives during repair and cannot be admitted or executed.
    let duringRepair = Task { await queue.submit(.startOutputSession) { ranSuccessor = true } }
    await Task.yield()
    expectEqual(queue.pendingCommandCount, 0)
    expectEqual(reportCount, 0)
    let newAdmission = Task {
      while queue.isRecovering { await Task.yield() }
      await queue.resumeForNewRequests()
    }
    finishRepair.signal()
    guard case .failed = await running.value,
      case .rejected = await second.value, case .rejected = await third.value
    else {
      Issue.record("Every accepted request must receive its terminal result")
      return
    }
    expectTrue(!queue.isRecovering)
    // The original batch is one callback; the later unadmitted request has its
    // own rejection after recovery and Stall have finished.
    guard case .rejected = await duringRepair.value else {
      Issue.record("Requests waiting through recovery must not run")
      return
    }
    expectTrue(!ranSuccessor)
    expectEqual(reportCount, 2)
    expectEqual(notificationBatches[0].count, 3)
    expectEqual(notificationBatches[1].map(\.command), [.startOutputSession])
    await newAdmission.value
    expectTrue(!queue.isStalled)
    expectEqual(queue.retryNumber, 1)
  }

  @Test(
    "LUB-1051: Late rejection reports without restalling an explicitly resumed queue",
    .timeLimit(.minutes(1)))
  func lateRejectionReportsWithoutRestallingAnExplicitlyResumedQueue() async throws {
    let rejectionEntered = TaskQueueAsyncSignal()
    let finishRejection = TaskQueueAsyncSignal()
    var reportCount = 0
    var notificationBatches: [[WorkspaceCommandFailureNotification]] = []
    var ranRejectedOperation = false
    var ranNewOperation = false
    weak var observedQueue: WorkspaceCommandQueue?
    let queue = WorkspaceCommandQueue(label: "test.late-rejection") { notifications, _ in
      reportCount += 1
      notificationBatches.append(notifications)
      expectEqual(observedQueue?.isRecovering, false)
      expectEqual(observedQueue?.retryNumber, 1)
      if reportCount == 1 {
        expectEqual(observedQueue?.isStalled, true)
      } else {
        expectEqual(observedQueue?.isStalled, false)
      }
    }
    observedQueue = queue
    guard case .failed = await queue.submit(.switchProgram, operation: { throw cause }) else {
      Issue.record("The admitted command must fail before explicit Resume")
      return
    }
    let rejected = Task {
      await queue.submit(
        .startOutputSession,
        reconcile: {
          rejectionEntered.signal()
          await finishRejection.wait()
        }, operation: { ranRejectedOperation = true })
    }
    await rejectionEntered.wait()
    expectEqual(reportCount, 1)
    await queue.resumeForNewRequests()
    expectTrue(!queue.isStalled)
    guard
      case .succeeded = await queue.submit(
        .switchProgram, operation: { ranNewOperation = true })
    else {
      Issue.record("Explicit Resume must admit new work while old rejection finishes")
      finishRejection.signal()
      _ = await rejected.value
      return
    }
    finishRejection.signal()
    guard case .rejected = await rejected.value else {
      Issue.record("Explicit Resume must never execute an already rejected request")
      return
    }
    expectTrue(!ranRejectedOperation)
    expectTrue(ranNewOperation)
    expectEqual(reportCount, 2)
    expectEqual(
      notificationBatches.map { $0.map(\.command) }, [[.switchProgram], [.startOutputSession]])
    expectTrue(!queue.isStalled)
    expectEqual(queue.retryNumber, 1)
  }

  @Test(
    "LUB-1051: Pending stop waits for repair and joins one aggregate with every result",
    .timeLimit(.minutes(1)))
  func pendingStopWaitsForRepairAndJoinsOneAggregateWithEveryResult() async throws {
    let entered = TaskQueueAsyncSignal()
    let fail = TaskQueueAsyncSignal()
    let cleanupEntered = TaskQueueAsyncSignal()
    let finishCleanup = TaskQueueAsyncSignal()
    var notifications: [WorkspaceCommandFailureNotification] = []
    var reconciled: [WorkspaceTransactionalCommand] = []
    var executedPending = false
    var reportCount = 0
    let queue = WorkspaceCommandQueue(label: "test.command-failure") { notification, error in
      notifications.append(contentsOf: notification)
      reportCount += 1
      expectEqual(reconciled.count, 7)
      expectEqual(error.code, 42)
    }
    let running = Task {
      await queue.submit(
        .reconstructRuntime,
        reconcile: {
          cleanupEntered.signal()
          await finishCleanup.wait()
          reconciled.append(.reconstructRuntime)
        }
      ) {
        entered.signal()
        await fail.wait()
        throw cause
      }
    }
    await entered.wait()
    let commands: [WorkspaceTransactionalCommand] = [
      .updateDeviceAssignment, .switchProgram, .startOutputSession, .cutRecording,
      .closeWorkspace, .stopOutputSession,
    ]
    var pending: [Task<WorkspaceCommandQueue.Outcome, Never>] = []
    for command in commands {
      pending.append(
        Task {
          await queue.submit(command, reconcile: { reconciled.append(command) }) {
            executedPending = true
          }
        })
    }
    for _ in 0..<1_000 where queue.pendingCommandCount != 7 { await Task.yield() }
    try require(queue.pendingCommandCount == 7)
    fail.signal()
    await cleanupEntered.wait()
    expectTrue(queue.isRecovering)
    expectTrue(!queue.isStalled)
    expectTrue(notifications.isEmpty)
    expectTrue(!executedPending)
    expectTrue(reconciled.isEmpty)
    finishCleanup.signal()
    guard case .failed(let error) = await running.value else {
      Issue.record("Running command must fail")
      return
    }
    expectEqual(error.code, 42)
    for task in pending {
      guard case .rejected(let error) = await task.value else {
        Issue.record("Invalidated command must be rejected")
        continue
      }
      expectEqual(error.code, 42)
    }
    expectEqual(Set(reconciled), Set(WorkspaceTransactionalCommand.allCases))
    expectEqual(reconciled.count, 7)
    expectEqual(notifications.count, 7)
    expectEqual(queue.retryNumber, 1)
    expectEqual(reportCount, 1)
    expectTrue(notifications.contains { $0.dialog == .stopFailed })
    expectTrue(notifications.contains { $0.dialog == .closeFailed })
  }

  @Test(
    "LUB-1051: Stalled queue rejects reapplication and does not block another workspace",
    .timeLimit(.minutes(1)))
  func stalledQueueRejectsReapplicationAndDoesNotBlockAnotherWorkspace() async {
    var reported: [WorkspaceCommandFailureNotification] = []
    var rejectedReconciled = false
    var ranRetry = false
    let first = WorkspaceCommandQueue(label: "test.workspace.commands") { notification, _ in
      reported.append(contentsOf: notification)
    }
    let second = WorkspaceCommandQueue(label: "test.workspace.commands") { _, _ in
      Issue.record("Independent Workspace must not fail")
    }
    _ = await first.submit(.switchProgram) { throw cause }
    let result = await first.submit(
      .switchProgram, reconcile: { rejectedReconciled = true }, operation: { ranRetry = true })
    guard case .rejected = result else {
      Issue.record("Stall must reject new work")
      return
    }
    expectTrue(rejectedReconciled)
    expectTrue(!ranRetry)
    expectEqual(reported.map(\.command), [.switchProgram, .switchProgram])
    let other = await second.submit(.switchProgram) {}
    guard case .succeeded = other else {
      Issue.record("Independent Workspace must progress")
      return
    }
  }

  @Test("LUB-1051: Success waits for operation before starting successor", .timeLimit(.minutes(1)))
  func successWaitsForOperationBeforeStartingSuccessor() async throws {
    let entered = TaskQueueAsyncSignal()
    let release = TaskQueueAsyncSignal()
    var events: [String] = []
    let queue = WorkspaceCommandQueue(label: "test.command-fifo") { _, _ in
      Issue.record("Successful work must not report an error")
    }
    let first = Task {
      await queue.submit(.switchProgram) {
        events.append("first")
        entered.signal()
        await release.wait()
        events.append("first finished")
      }
    }
    await entered.wait()
    let second = Task { await queue.submit(.switchProgram) { events.append("second") } }
    for _ in 0..<1_000 where queue.pendingCommandCount != 2 { await Task.yield() }
    try require(queue.pendingCommandCount == 2)
    expectEqual(events, ["first"])
    release.signal()
    guard case .succeeded = await first.value, case .succeeded = await second.value else {
      Issue.record("Both operations must succeed")
      return
    }
    expectEqual(events, ["first", "first finished", "second"])
  }
}
