// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXTaskQueue
import Testing

@Suite(.tags(.easy))
struct BackgroundTaskQueueCancellationIntegrationTestSuite {
  @Test("LUB-1006: Accepts one pending periodic task per key")
  func acceptsOnePendingPeriodicTaskPerKey() {
    let queue = BackgroundTaskQueue(label: "test.background.periodic")
    let runningStarted = DispatchSemaphore(value: 0)
    let releaseRunning = DispatchSemaphore(value: 0)

    expectTrue(
      queue.submit(key: .init("first"), source: .periodic) { finish in
        { _ in
          runningStarted.signal()
          releaseRunning.wait()
          finish()
        }
      })
    expectEqual(runningStarted.wait(timeout: .now() + 1), .success)
    expectTrue(
      queue.submit(key: .init("second"), source: .periodic) { finish in
        { _ in finish() }
      })
    expectTrue(
      !queue.submit(key: .init("second"), source: .periodic) { finish in
        { _ in finish() }
      })
    releaseRunning.signal()
  }

  @Test("LUB-1006: Stop cancels running and discards pending tasks")
  func stopCancelsRunningAndDiscardsPendingTasks() async {
    let queue = BackgroundTaskQueue(label: "test.background.stop")
    let runningStarted = TaskQueueAsyncSignal()
    let pendingStarted = TaskQueueAsyncSignal()

    expectTrue(
      queue.submit(key: .init("running"), source: .manual) { finish in
        { stopToken in
          runningStarted.signal()
          while !stopToken.isStopRequested {
            Thread.sleep(forTimeInterval: 0.001)
          }
          finish()
        }
      })
    expectTrue(
      queue.submit(key: .init("pending"), source: .manual) { finish in
        { _ in
          pendingStarted.signal()
          finish()
        }
      })
    await runningStarted.wait()

    await withCheckedContinuation { continuation in
      queue.stop { continuation.resume() }
    }

    expectTrue(queue.stopToken.isStopRequested)
    expectTrue(!pendingStarted.isSignaled)
  }

  @Test("LUB-1006: Rejects submission before stop returns")
  func rejectsSubmissionBeforeStopReturns() async {
    let queue = BackgroundTaskQueue(label: "test.background.stop-rejects")

    queue.stop()

    expectTrue(
      !queue.submit(key: .init("late"), source: .manual) { finish in
        { _ in finish() }
      })
    await withCheckedContinuation { continuation in
      queue.stop { continuation.resume() }
    }
  }
}
