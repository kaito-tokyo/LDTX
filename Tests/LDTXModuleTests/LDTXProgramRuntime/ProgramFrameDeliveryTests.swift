// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
@testable import LDTXProgramRuntime
import Synchronization
import Testing

@Suite(.tags(.hard))
struct ProgramFrameDeliveryIntegrationTestSuite {
  @Test("LUB-1058: Shared executor gives each mailbox a queue turn")
  func sharedExecutorGivesEachMailboxAQueueTurn() async throws {
    let firstDeliveryStarted = DispatchSemaphore(value: 0)
    let releaseFirstDelivery = DispatchSemaphore(value: 0)
    let deliveredLock = NSLock()
    var delivered: [String] = []
    let executor = ProgramFrameDeliveryExecutor(
      label: "ProgramFrameDeliveryIntegrationTestSuite.fairness")
    let firstMailbox = ProgramFrameMailbox(executor: executor) { frame in
      deliveredLock.withLock { delivered.append("first-\(frame.frameID)") }
      if frame.frameID == 1 {
        firstDeliveryStarted.signal()
        releaseFirstDelivery.wait()
      }
    }
    let secondMailbox = ProgramFrameMailbox(executor: executor) { frame in
      deliveredLock.withLock { delivered.append("second-\(frame.frameID)") }
    }

    firstMailbox.submit(try frame(id: 1))
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(firstDeliveryStarted, timeout: .now() + 1)
      }.value, .success)
    firstMailbox.submit(try frame(id: 2))
    secondMailbox.submit(try frame(id: 1))
    releaseFirstDelivery.signal()
    await firstMailbox.drained()
    await secondMailbox.drained()
    firstMailbox.close()
    secondMailbox.close()

    expectEqual(deliveredLock.withLock { delivered }, ["first-1", "second-1", "first-2"])
  }

  @Test("LUB-1058: Discarded subscription cancels and releases handler capture")
  func discardedSubscriptionCancelsAndReleasesHandlerCapture() {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    weak var weakCapture: ProgramFrameHandlerCapture?

    do {
      let capture = ProgramFrameHandlerCapture()
      weakCapture = capture
      runtime.subscribeFrames(replayLatestFrame: false) { [capture] _ in
        capture.consume()
      }
    }

    expectTrue(weakCapture == nil)
  }

  @Test("LUB-1058: Concurrent subscription cancellation is idempotent")
  func concurrentSubscriptionCancellationIsIdempotent() async {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let subscription = runtime.subscribeFrames(replayLatestFrame: false) { _ in }

    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<32 {
        group.addTask { subscription.cancel() }
      }
    }
    await withCheckedContinuation { continuation in
      subscription.cancel { continuation.resume() }
    }
  }

  @Test("LUB-1058: Cancellation closes mailbox after runtime is released")
  func cancellationClosesMailboxAfterRuntimeIsReleased() async throws {
    let executor = ProgramFrameDeliveryExecutor(
      label: "ProgramFrameDeliveryIntegrationTestSuite.released-runtime")
    let blockerStarted = DispatchSemaphore(value: 0)
    let releaseBlocker = DispatchSemaphore(value: 0)
    executor.queue.async {
      blockerStarted.signal()
      releaseBlocker.wait()
    }
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(blockerStarted, timeout: .now() + 1)
      }.value, .success)

    let mailbox = ProgramFrameMailbox(executor: executor) { _ in
      Issue.record("Cancelled mailbox unexpectedly delivered a queued frame")
    }
    var runtime: ProgramRuntime? = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let subscription = ProgramFrameSubscription(
      id: UUID(), mailbox: mailbox, runtime: runtime!)
    mailbox.submit(try frame(id: 1))
    runtime = nil

    subscription.cancel()
    releaseBlocker.signal()
    await withCheckedContinuation { continuation in
      subscription.cancel { continuation.resume() }
    }
  }

  @Test("LUB-1058: Slow consumer coalesces pending frames to latest")
  func slowConsumerCoalescesPendingFramesToLatest() async throws {
    let firstDeliveryStarted = DispatchSemaphore(value: 0)
    let releaseFirstDelivery = DispatchSemaphore(value: 0)
    let deliveredLock = NSLock()
    var deliveredFrameIDs: [UInt64] = []
    let mailbox = ProgramFrameMailbox(
      executor: ProgramFrameDeliveryExecutor(
        label: "ProgramFrameDeliveryIntegrationTestSuite.latest")
    ) { frame in
      deliveredLock.withLock { deliveredFrameIDs.append(frame.frameID) }
      if frame.frameID == 1 {
        firstDeliveryStarted.signal()
        releaseFirstDelivery.wait()
      }
    }

    mailbox.submit(try frame(id: 1))
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(firstDeliveryStarted, timeout: .now() + 1)
      }.value, .success)
    mailbox.submit(try frame(id: 2))
    mailbox.submit(try frame(id: 3))
    releaseFirstDelivery.signal()
    await mailbox.drained()
    mailbox.close()

    expectEqual(deliveredLock.withLock { deliveredFrameIDs }, [1, 3])
  }

  @Test("LUB-1058: An output subscriber briefly behind receives every frame in order")
  func everyFrameSubscriberBrieflyBehindReceivesEveryFrame() async throws {
    let firstDeliveryStarted = DispatchSemaphore(value: 0)
    let releaseFirstDelivery = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var deliveredFrameIDs: [UInt64] = []
    let failures = Mutex<[ProgramFrameDeliveryFailure]>([])
    let mailbox = ProgramFrameMailbox(
      executor: ProgramFrameDeliveryExecutor(
        label: "ProgramFrameDeliveryIntegrationTestSuite.every-frame-lag"),
      policy: .everyFrame { failure in failures.withLock { $0.append(failure) } }
    ) { frame in
      lock.withLock { deliveredFrameIDs.append(frame.frameID) }
      if frame.frameID == 1 {
        firstDeliveryStarted.signal()
        releaseFirstDelivery.wait()
      }
    }
    // Frames without a clock tick count at 60 frames per second.
    let limit = ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 60)

    mailbox.submit(try frame(id: 1))
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(firstDeliveryStarted, timeout: .now() + 1)
      }.value, .success)
    for id in 2...UInt64(limit + 1) { mailbox.submit(try frame(id: id)) }
    releaseFirstDelivery.signal()
    await mailbox.drained()
    mailbox.close()

    expectEqual(lock.withLock { deliveredFrameIDs }, Array(1...UInt64(limit + 1)))
    expectEqual(failures.withLock { $0 }, [])
  }

  @Test("LUB-1058: An output subscriber that falls behind fails once instead of skipping")
  func everyFrameSubscriberThatFallsBehindFailsOnce() async throws {
    let firstDeliveryStarted = DispatchSemaphore(value: 0)
    let releaseFirstDelivery = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var deliveredFrameIDs: [UInt64] = []
    let failures = Mutex<[ProgramFrameDeliveryFailure]>([])
    let mailbox = ProgramFrameMailbox(
      executor: ProgramFrameDeliveryExecutor(
        label: "ProgramFrameDeliveryIntegrationTestSuite.every-frame"),
      policy: .everyFrame { failure in failures.withLock { $0.append(failure) } }
    ) { frame in
      lock.withLock { deliveredFrameIDs.append(frame.frameID) }
      if frame.frameID == 1 {
        firstDeliveryStarted.signal()
        releaseFirstDelivery.wait()
      }
    }

    mailbox.submit(try frame(id: 1))
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(firstDeliveryStarted, timeout: .now() + 1)
      }.value, .success)
    let limit = ProgramFrameDeliveryPolicy.maximumOutputLagFrames(frameRate: 60)
    for id in 2...UInt64(limit + 3) { mailbox.submit(try frame(id: id)) }
    mailbox.fail(.renderFellBehind)
    releaseFirstDelivery.signal()
    await mailbox.drained()

    expectEqual(lock.withLock { deliveredFrameIDs }, [1])
    expectEqual(failures.withLock { $0 }, [.subscriberFellBehind])
  }

  @Test("LUB-1058: A preview subscriber ignores delivery failures")
  func latestFrameSubscriberIgnoresFailures() async throws {
    let lock = NSLock()
    var deliveredFrameIDs: [UInt64] = []
    let mailbox = ProgramFrameMailbox(
      executor: ProgramFrameDeliveryExecutor(
        label: "ProgramFrameDeliveryIntegrationTestSuite.latest-ignores-failure")
    ) { frame in
      lock.withLock { deliveredFrameIDs.append(frame.frameID) }
    }

    mailbox.fail(.renderFailed(message: "test"))
    mailbox.submit(try frame(id: 1))
    await mailbox.drained()
    mailbox.close()

    expectEqual(lock.withLock { deliveredFrameIDs }, [1])
  }

  @Test("LUB-1058: Close drops pending frame and drain waits for in flight delivery")
  func closeDropsPendingFrameAndDrainWaitsForInFlightDelivery() async throws {
    let deliveryStarted = DispatchSemaphore(value: 0)
    let releaseDelivery = DispatchSemaphore(value: 0)
    let deliveryFinished = DispatchSemaphore(value: 0)
    let mailbox = ProgramFrameMailbox(
      executor: ProgramFrameDeliveryExecutor(
        label: "ProgramFrameDeliveryIntegrationTestSuite.drain")
    ) { frame in
      guard frame.frameID == 1 else { return }
      deliveryStarted.signal()
      releaseDelivery.wait()
      deliveryFinished.signal()
    }

    mailbox.submit(try frame(id: 1))
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(deliveryStarted, timeout: .now() + 1)
      }.value, .success)
    mailbox.submit(try frame(id: 2))
    mailbox.close()
    let drain = Task { await mailbox.drained() }
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(deliveryFinished, timeout: .now() + 0.02)
      }.value, .timedOut)
    releaseDelivery.signal()
    await drain.value
    await expectEqual(
      Task.detached {
        waitForFrameSemaphore(deliveryFinished, timeout: .now() + 1)
      }.value, .success)
  }

  private func frame(id: UInt64) throws -> ProgramFrame {
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      2,
      2,
      kCVPixelFormatType_32BGRA,
      nil,
      &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
      throw ProgramFrameDeliveryTestError.pixelBufferCreationFailed(status)
    }
    return ProgramFrame(frameID: id, pixelBuffer: pixelBuffer, presentationTime: nil)
  }
}

private final class ProgramFrameHandlerCapture: @unchecked Sendable {
  func consume() {}
}

private func waitForFrameSemaphore(
  _ semaphore: DispatchSemaphore,
  timeout: DispatchTime
) -> DispatchTimeoutResult {
  semaphore.wait(timeout: timeout)
}

private enum ProgramFrameDeliveryTestError: Error {
  case pixelBufferCreationFailed(CVReturn)
}

extension ProgramFrameMailbox {
  /// Awaits ``drain(completionHandler:)``.
  fileprivate func drained() async {
    await withCheckedContinuation { continuation in
      drain { continuation.resume() }
    }
  }
}
