// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import CoreMedia
import Foundation
import LDTXAudioKit
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXWebWidget
import Testing

private final class FeedSamples: @unchecked Sendable {
  private let lock = NSLock()
  private var samples: [CMSampleBuffer] = []
  func append(_ sample: CMSampleBuffer) { lock.withLock { samples.append(sample) } }
  var values: [CMSampleBuffer] { lock.withLock { samples } }
}

private func chunk(
  _ stream: String, left: Float, right: Float, frames: Int = 2048, firstFrame: Int64 = 0,
  sampleRate: Double = 48_000, hostTime: UInt64 = 1_000_000_000, isDiscontinuous: Bool = true
) -> WebWidgetAudioEvent {
  var samples: [Float] = []
  for _ in 0..<frames { samples += [left, right] }
  return .chunk(
    WebWidgetAudioChunk(
      stream: stream, sampleRate: sampleRate, firstFrame: firstFrame, samples: samples,
      hostTime: hostTime, isDiscontinuous: isDiscontinuous))
}

private func widgetChannel(_ widget: String, name: String = "widget") -> ProgramAudioChannel {
  ProgramAudioChannel(
    name: name, component: .webWidget(WebWidgetAudioChannelComponent(widgetName: widget)))
}

@Suite(.tags(.medium))
struct WebWidgetAudioFeedIntegrationTestSuite {
  @Test("A Web Widget channel routes every stream slot with the channel's gain and mute")
  func webWidgetChannelRoutesEverySlot() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let channels = [widgetChannel("v4-9")]
    var preferences = ProgramPreferences()
    preferences.audioChannelGainsByName["widget"] = 0.5
    let routes = engine.routes(channels: channels, mappings: [:], preferences: preferences)
    expectEqual(routes.count, WorkspaceAudioEngine.webWidgetSlotCount)
    expectEqual(Set(routes.map(\.input)).count, WorkspaceAudioEngine.webWidgetSlotCount)
    expectEqual(routes.map(\.input), engine.webWidgetInputs(widget: "v4-9"))
    expectTrue(routes.allSatisfy { $0.gain == 0.5 && $0.connected })

    preferences.setAudioMuted(true, inputDeviceName: "widget")
    let muted = engine.routes(channels: channels, mappings: [:], preferences: preferences)
    expectTrue(muted.allSatisfy { !$0.connected })
    expectTrue(
      engine.routes(channels: [widgetChannel("")], mappings: [:], preferences: preferences)
        .isEmpty)
  }

  @Test("Concurrent Web Widget streams are mixed at their host time")
  func concurrentStreamsAreMixed() throws {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let routes = engine.routes(
      channels: [widgetChannel("v4-9")], mappings: [:], preferences: ProgramPreferences())
    // Waits for the worker to open the inputs.
    _ = LDTXAudioGetStatistics(engine.native, routes[0].input)
    let bus = engine.configureBus(owner: UUID(), routes: routes, master: 1)
    let mixed = FeedSamples()
    let subscription = engine.subscribe(source: bus, raw: false, handler: mixed.append)
    defer { subscription.cancel() }
    LDTXAudioAdvance(engine.native, 1_000_000_000)

    let feed = WebWidgetAudioFeed(engine: engine, widget: "v4-9")
    feed.receive(chunk("a", left: 0.25, right: -0.5))
    feed.receive(chunk("b", left: 0.25, right: 0.25))
    expectEqual(feed.activeStreamCount, 2)
    LDTXAudioAdvance(engine.native, 1_200_000_001)

    let first = try require(mixed.values.first)
    expectEqual(first.presentationTimeStamp, CMTime(value: 1, timescale: 1))
    let data = try require(first.dataBuffer)
    var mix = [Float](repeating: .nan, count: 2048)
    expectEqual(
      CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 2048 * 4, destination: &mix),
      noErr)
    expectTrue(stride(from: 0, to: mix.count, by: 2).allSatisfy { mix[$0] == 0.5 })
    expectTrue(stride(from: 1, to: mix.count, by: 2).allSatisfy { mix[$0] == -0.25 })

    feed.receive(.ended(stream: "a"))
    expectEqual(feed.activeStreamCount, 1)
    feed.close()
    expectEqual(feed.activeStreamCount, 0)
  }

  @Test("A Web Widget chunk that starts a new run is spliced at its own host time")
  func newRunIsSplicedAtItsHostTime() throws {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let routes = engine.routes(
      channels: [widgetChannel("v4-9")], mappings: [:], preferences: ProgramPreferences())
    _ = LDTXAudioGetStatistics(engine.native, routes[0].input)
    let bus = engine.configureBus(owner: UUID(), routes: routes, master: 1)
    let mixed = FeedSamples()
    let subscription = engine.subscribe(source: bus, raw: false, handler: mixed.append)
    defer { subscription.cancel() }
    LDTXAudioAdvance(engine.native, 1_000_000_000)

    let feed = WebWidgetAudioFeed(engine: engine, widget: "v4-9")
    defer { feed.close() }
    feed.receive(chunk("a", left: 0.25, right: 0.25))
    // The next frames follow on the stream's clock, but its host time moved 76 frames earlier.
    // Followed as drift, the engine would place them right after the first chunk and drop a
    // frame now and then; a new run places them at their host time, over the first chunk's end.
    feed.receive(
      chunk(
        "a", left: 0.5, right: 0.5, frames: 1024, firstFrame: 2048,
        hostTime: 1_000_000_000 + 1972 * 1_000_000_000 / 48_000))
    LDTXAudioAdvance(engine.native, 1_200_000_000 + 2048 * 1_000_000_000 / 48_000 + 1)

    let second = try require(mixed.values.dropFirst().first)
    expectEqual(second.presentationTimeStamp, CMTime(value: 49_024, timescale: 48_000))
    let data = try require(second.dataBuffer)
    var mix = [Float](repeating: .nan, count: 2048)
    expectEqual(
      CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: 2048 * 4, destination: &mix),
      noErr)
    let firstOfNewRun = (1972 - 1024) * 2
    expectTrue(mix[..<firstOfNewRun].allSatisfy { $0 == 0.25 })
    expectTrue(mix[firstOfNewRun...].allSatisfy { $0 == 0.5 })
  }

  @Test("Web Widget streams beyond the slots are dropped until a slot frees")
  func streamsBeyondTheSlotsAreDropped() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let feed = WebWidgetAudioFeed(engine: engine, widget: "v4-9")
    defer { feed.close() }
    for index in 0...WorkspaceAudioEngine.webWidgetSlotCount {
      feed.receive(chunk("s\(index)", left: 0, right: 0, frames: 128))
    }
    expectEqual(feed.activeStreamCount, WorkspaceAudioEngine.webWidgetSlotCount)
    feed.receive(.ended(stream: "s0"))
    expectEqual(feed.activeStreamCount, WorkspaceAudioEngine.webWidgetSlotCount - 1)
    feed.receive(chunk("s\(WorkspaceAudioEngine.webWidgetSlotCount)", left: 0, right: 0))
    expectEqual(feed.activeStreamCount, WorkspaceAudioEngine.webWidgetSlotCount)
  }

  @Test("A Web Widget slot keeps its input ID across rates and is removed on close")
  func slotKeepsItsInputAcrossRates() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let inputs = engine.webWidgetInputs(widget: "v4-9")
    expectEqual(engine.claimWebWidgetSlot(widget: "v4-9", slot: 1, sampleRate: 44_100), inputs[1])
    // A route opened later keeps the rate the stream pushes at.
    expectEqual(engine.webWidgetInputs(widget: "v4-9"), inputs)
    _ = LDTXAudioGetStatistics(engine.native, inputs[1])
    let samples = [Float](repeating: 0, count: 2 * 441)
    expectTrue(
      engine.push(interleaved: samples, to: inputs[1], firstFrame: 0, hostTimeNanoseconds: 1))

    engine.releaseWebWidget(widget: "v4-9")
    let uid = WorkspaceAudioEngine.webWidgetSlotUID(widget: "v4-9", slot: 1)
    expectEqual(engine.existingInput(uid: uid, kind: 4), nil)
    _ = LDTXAudioGetStatistics(engine.native, inputs[1])
    expectTrue(
      !engine.push(interleaved: samples, to: inputs[1], firstFrame: 0, hostTimeNanoseconds: 1))
  }

  @Test("Web Widget audio settings survive encoding")
  func webWidgetAudioSettingsSurviveEncoding() throws {
    let channel = widgetChannel("v4-9")
    let decoded = try JSONDecoder().decode(
      ProgramAudioChannel.self, from: try JSONEncoder().encode(channel))
    expectEqual(decoded, channel)
    expectEqual(decoded.component.definition, .webWidget)

    let component = WebWidgetComponent(url: "https://example.com", capturesAudio: true)
    let widget = try JSONDecoder().decode(
      WebWidgetComponent.self, from: try JSONEncoder().encode(component))
    expectTrue(widget.capturesAudio)
    let absent = try JSONDecoder().decode(WebWidgetComponent.self, from: Data("{}".utf8))
    expectTrue(!absent.capturesAudio)
  }
}
