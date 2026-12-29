// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import CoreMedia
import Foundation
import LDTXAudioKit
@testable import LDTXProgramRuntime
import Testing

private final class PushedSamples: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [CMSampleBuffer] = []
  func append(_ sample: CMSampleBuffer) { lock.withLock { samples.append(sample) } }
  var values: [CMSampleBuffer] { lock.withLock { samples } }
}

private func pcm(_ sample: CMSampleBuffer) throws -> [Float] {
  let data = try require(sample.dataBuffer)
  let length = CMBlockBufferGetDataLength(data)
  var values = [Float](repeating: .nan, count: length / MemoryLayout<Float>.size)
  expectEqual(
    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: &values), noErr)
  return values
}

@Suite(.tags(.medium))
struct WorkspaceAudioEnginePushIntegrationTestSuite {
  @Test("LUB-1055: An unconsumed overload expires even if the meter was closed")
  func expiredPeak() throws {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let input = engine.pushedInput(uid: "widget/peak", sampleRate: 48_000)
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    expectTrue(engine.peak(source: input, raw: true, now: 1) == nil)
    for (second, level) in [(1, Float(1.5)), (4, Float(0))] {
      let time = UInt64(second) * 1_000_000_000
      expectTrue(
        engine.push(
          interleaved: Array(repeating: level, count: 2048), to: input,
          firstFrame: Int64(second - 1) * 48_000, hostTimeNanoseconds: time))
      LDTXAudioAdvance(engine.native, time)
    }
    let reading = try require(engine.peak(source: input, raw: true, now: 4))
    expectEqual(reading.level, 0)
    expectEqual(reading.measuredAt, 4)
    expectEqual(reading.lastOverload, 1)
    expectTrue(engine.peak(source: input, raw: true, now: 6) == nil)
  }

  @Test("Pushed PCM reaches raw and mixed subscribers at its host time")
  func pushedPCMReachesSubscribers() throws {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let input = engine.pushedInput(uid: "widget/a", sampleRate: 48_000)
    expectEqual(engine.pushedInput(uid: "widget/a", sampleRate: 48_000), input)
    // Waits for the worker to open the input.
    _ = LDTXAudioGetStatistics(engine.native, input)
    let raw = PushedSamples()
    let rawSubscription = engine.subscribe(source: input, raw: true, handler: raw.append)
    let bus = engine.configureBus(
      owner: UUID(), routes: [.init(input: input, gain: 1, connected: true)], master: 1)
    let mixed = PushedSamples()
    let mixedSubscription = engine.subscribe(source: bus, raw: false, handler: mixed.append)
    defer {
      rawSubscription.cancel()
      mixedSubscription.cancel()
    }
    LDTXAudioAdvance(engine.native, 1_000_000_000)
    var samples: [Float] = []
    for _ in 0..<2048 { samples += [0.25, -0.5] }
    expectTrue(
      engine.push(
        interleaved: samples, to: input, firstFrame: 0, hostTimeNanoseconds: 1_000_000_000))
    LDTXAudioAdvance(engine.native, 1_200_000_001)

    let rawFirst = try require(raw.values.first)
    expectEqual(rawFirst.numSamples, 2048)
    expectTrue(abs(rawFirst.presentationTimeStamp.seconds - 1) < 1e-6)
    expectEqual(Array(try pcm(rawFirst).prefix(4)), [0.25, -0.5, 0.25, -0.5])

    let mixedFirst = try require(mixed.values.first)
    expectEqual(mixedFirst.presentationTimeStamp, CMTime(value: 1, timescale: 1))
    let mix = try pcm(mixedFirst)
    expectEqual(mix.count, 2048)
    expectTrue(stride(from: 0, to: mix.count, by: 2).allSatisfy { mix[$0] == 0.25 })
    expectTrue(stride(from: 1, to: mix.count, by: 2).allSatisfy { mix[$0] == -0.5 })
  }

  @Test("Pushes are dropped for removed and oversized input")
  func pushesAreDroppedForRemovedAndOversizedInput() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let input = engine.pushedInput(uid: "widget/a", sampleRate: 44_100)
    _ = LDTXAudioGetStatistics(engine.native, input)
    let chunk = [Float](repeating: 0, count: 2048)
    expectTrue(engine.push(interleaved: chunk, to: input, firstFrame: 0, hostTimeNanoseconds: 1))
    let oversized = [Float](repeating: 0, count: 2 * Int(LDTX_AUDIO_PUSH_MAXIMUM_FRAMES) + 2)
    expectTrue(
      !engine.push(interleaved: oversized, to: input, firstFrame: 0, hostTimeNanoseconds: 1))
    expectTrue(!engine.push(interleaved: [], to: input, firstFrame: 0, hostTimeNanoseconds: 1))
    engine.removePushedInput(uid: "widget/a")
    _ = LDTXAudioGetStatistics(engine.native, input)
    expectTrue(!engine.push(interleaved: chunk, to: input, firstFrame: 0, hostTimeNanoseconds: 1))
  }

  @Test("Host nanoseconds convert to mach ticks")
  func hostNanosecondsConvertToMachTicks() {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    for nanoseconds: UInt64 in [0, 1_000_000_000, 86_400_000_000_000 * 400] {
      let ticks = WorkspaceAudioEngine.hostTicks(nanoseconds: nanoseconds)
      let back = Double(ticks) * Double(timebase.numer) / Double(timebase.denom)
      expectTrue(abs(back - Double(nanoseconds)) <= Double(timebase.numer) / Double(timebase.denom))
    }
  }
}
