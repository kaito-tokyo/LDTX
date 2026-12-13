// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import CoreMedia
import Foundation
import LDTXAudioKit
@testable import LDTXProgramRuntime
import Testing

private final class AudioSamples: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [CMSampleBuffer] = []
  func append(_ sample: CMSampleBuffer) { lock.withLock { samples.append(sample) } }
  var values: [CMSampleBuffer] { lock.withLock { samples } }
}

@Suite(.tags(.medium))
struct ProgramAudioMonitorMixerIntegrationTestSuite {
  @Test("LUB-1055: Missing physical inputs do not claim an audio fence")
  func missingPhysicalInputDoesNotClaimAudioFence() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    engine.synchronizePhysicalInputs(["disconnected-device"])
    expectTrue(!engine.hasActivePhysicalInput(uid: "disconnected-device"))
    expectTrue(!engine.hasActivePhysicalInput(uid: "unassigned-device"))
  }

  @Test("LUB-1055: No input still emits clocked silence after deadline")
  func noInputStillEmitsClockedSilenceAfterDeadline() throws {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let bus = engine.configureBus(owner: UUID(), routes: [], master: 1)
    let samples = AudioSamples()
    let subscription = engine.subscribe(source: bus, raw: false, handler: samples.append)
    defer { subscription.cancel() }
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    LDTXAudioAdvance(engine.native, 1_199_999_999)
    expectTrue(samples.values.isEmpty)
    LDTXAudioAdvance(engine.native, 1_200_000_000)
    let first = try require(samples.values.first)
    expectEqual(first.numSamples, 1024)
    expectEqual(first.presentationTimeStamp, CMTime(value: 1, timescale: 1))
    let data = try require(first.dataBuffer)
    var pcm = [Float](repeating: 1, count: 2048)
    expectEqual(
      CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 8192, destination: &pcm), noErr)
    expectTrue(pcm.allSatisfy { $0 == 0 })
  }

  @Test("LUB-1055: Catch up is bounded and unsubscribe fences delivery")
  func catchUpIsBoundedAndUnsubscribeFencesDelivery() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let bus = engine.configureBus(owner: UUID(), routes: [], master: 1)
    let samples = AudioSamples()
    let subscription = engine.subscribe(source: bus, raw: false, handler: samples.append)
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    LDTXAudioAdvance(engine.native, 2_000_000_000)
    expectEqual(samples.values.count, 8)
    for pair in zip(samples.values, samples.values.dropFirst()) {
      expectTrue(pair.0.presentationTimeStamp < pair.1.presentationTimeStamp)
    }
    subscription.cancel()
    LDTXAudioAdvance(engine.native, 3_000_000_000)
    expectEqual(samples.values.count, 8)
  }

  @Test("LUB-1055: Stop is idempotent and waits for notifications")
  func stopIsIdempotentAndWaitsForNotifications() async {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let bus = engine.configureBus(owner: UUID(), routes: [], master: 1)
    let samples = AudioSamples()
    let subscription = engine.subscribe(source: bus, raw: false, handler: samples.append)
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    LDTXAudioAdvance(engine.native, 1_200_000_000)
    await withCheckedContinuation { continuation in engine.stop { continuation.resume() } }
    await withCheckedContinuation { continuation in engine.stop { continuation.resume() } }
    LDTXAudioAdvance(engine.native, 2_000_000_000)
    expectEqual(samples.values.count, 1)
    subscription.cancel()
  }
  @Test("LUB-1055: Concurrent cancellation both wait for active notification")
  func concurrentCancellationBothWaitForActiveNotification() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let bus = engine.configureBus(owner: UUID(), routes: [], master: 1)
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)
    let started = DispatchGroup()
    let finished = DispatchGroup()
    let rendered = DispatchGroup()
    // Dedicated threads, not a concurrent queue: GCD starts no new work on a concurrent queue
    // while its thread pool is full of blocked work, which other tests in this process can
    // cause. The render then waits for them, and the notification does not start in 30 s.
    let background = { (work: @escaping @Sendable () -> Void) in Thread(block: work).start() }
    let subscription = engine.subscribe(source: bus, raw: false) { _ in
      entered.signal()
      release.wait()
    }
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    rendered.enter()
    background {
      LDTXAudioAdvance(engine.native, 1_200_000_000)
      rendered.leave()
    }
    guard entered.wait(timeout: .now() + 30) == .success else {
      release.signal()
      Issue.record("Notification did not start")
      return
    }
    for _ in 0..<2 {
      started.enter()
      finished.enter()
      background {
        started.leave()
        subscription.cancel()
        returned.signal()
        finished.leave()
      }
    }
    expectEqual(started.wait(timeout: .now() + 30), .success)
    expectEqual(returned.wait(timeout: .now() + 0.2), .timedOut)
    release.signal()
    expectEqual(finished.wait(timeout: .now() + 30), .success)
    expectEqual(rendered.wait(timeout: .now() + 30), .success)
    LDTXAudioAdvance(engine.native, 1_400_000_000)
    expectEqual(entered.wait(timeout: .now()), .timedOut)
  }

}
