// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXTaskQueue
import Testing

@Suite(.tags(.easy))
struct WorkspaceResourceQueueIntegrationTestSuite {
  @Test("LUB-1006: Drains preparations in FIFO order before cleanup")
  func drainsPreparationsInFIFOOrderBeforeCleanup() async {
    let log = WorkspaceResourceQueueTestLog()
    let firstStarted = WorkspaceResourceQueueTestSignal()
    let releaseFirst = WorkspaceResourceQueueTestSignal()
    let queue = WorkspaceResourceQueue(label: "test.workspace-resources")

    expectTrue(
      queue.enqueue(key: .init("first")) {
        log.append("first-start")
        firstStarted.signal()
        await releaseFirst.wait()
        log.append("first-finish")
      })
    expectTrue(queue.enqueue(key: .init("second")) { log.append("second") })
    expectTrue(queue.registerCleanup(key: .init("cleanup")) { log.append("cleanup") })

    await firstStarted.wait()
    let draining = Task { await queue.drainAndCleanup() }
    while queue.isAccepting { await Task.yield() }
    expectEqual(queue.enqueue(key: .init("late")) {}, false)
    releaseFirst.signal()
    await draining.value

    expectEqual(log.snapshot, ["first-start", "first-finish", "second", "cleanup"])
  }

  @Test("LUB-1006: Deduplicates keys for the queue lifetime")
  func deduplicatesKeysForTheQueueLifetime() async {
    let queue = WorkspaceResourceQueue(label: "test.workspace-resources.deduplicate")
    expectTrue(queue.enqueue(key: .init("model")) {})
    expectEqual(queue.enqueue(key: .init("model")) {}, false)
    expectTrue(queue.registerCleanup(key: .init("vision")) {})
    expectEqual(queue.registerCleanup(key: .init("vision")) {}, false)
    await queue.drainAndCleanup()
    expectEqual(queue.enqueue(key: .init("another")) {}, false)
  }

  @Test("LUB-1006: Concurrent drain callers wait for one cleanup")
  func concurrentDrainCallersWaitForOneCleanup() async {
    let log = WorkspaceResourceQueueTestLog()
    let queue = WorkspaceResourceQueue(label: "test.workspace-resources.concurrent-drain")
    expectTrue(queue.registerCleanup(key: .init("cleanup")) { log.append("cleanup") })

    async let first: Void = queue.drainAndCleanup()
    async let second: Void = queue.drainAndCleanup()
    _ = await (first, second)

    expectEqual(log.snapshot, ["cleanup"])
  }
}

private final class WorkspaceResourceQueueTestLog: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String] = []

  var snapshot: [String] {
    lock.withLock { values }
  }

  func append(_ value: String) {
    lock.withLock { values.append(value) }
  }
}

private final class WorkspaceResourceQueueTestSignal: @unchecked Sendable {
  private let lock = NSLock()
  private var signaled = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  func signal() {
    let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
      guard !signaled else { return [] }
      signaled = true
      let waiters = self.waiters
      self.waiters.removeAll()
      return waiters
    }
    for waiter in waiters {
      waiter.resume()
    }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let shouldResume = lock.withLock {
        if signaled { return true }
        waiters.append(continuation)
        return false
      }
      if shouldResume { continuation.resume() }
    }
  }
}
