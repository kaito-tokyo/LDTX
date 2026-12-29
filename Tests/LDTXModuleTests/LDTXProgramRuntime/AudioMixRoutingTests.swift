// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXAudioKit
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
import Testing

@Suite(.tags(.medium))
struct AudioMixRoutingUnitTestSuite {
  @Test("LUB-1055: Unbound meters and unassigned inputs are distinct from measured silence")
  func unavailableAndSilentPeaks() throws {
    let meter = ProgramAudioPeakMeter()
    expectTrue(meter.peak(for: .landscape) == nil)
    expectTrue(meter.peak(for: "Mic") == nil)
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let mic = ProgramAudioChannel(id: "Mic")
    let silent = ProgramAudioChannel(id: "Silent", component: .silentAudio)
    meter.bind(engine: engine, channels: [mic, silent], mappings: [:])
    let start = DispatchTime.now().uptimeNanoseconds - 300_000_000
    LDTXAudioAdvance(engine.native, start)
    LDTXAudioAdvance(engine.native, start + 250_000_000)
    expectTrue(meter.peak(for: "Mic") == nil)
    expectTrue(meter.peak(for: "Unknown") == nil)
    expectEqual(try require(meter.peak(for: "Silent")).level, 0)
    expectEqual(try require(meter.peak(for: .landscape)).level, 0)
    expectEqual(meter.peak(for: .landscape), meter.peak(for: .portrait))
    meter.reset()
    expectTrue(meter.peak(for: .landscape) == nil)
    expectTrue(meter.peak(for: "Silent") == nil)
  }

  @Test("LUB-1055: A quieter Web Widget slot can have the most recent overload")
  func widgetOverloadAcrossSlots() throws {
    let meter = ProgramAudioPeakMeter()
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let widget = ProgramAudioChannel(id: "Widget", component: .webWidget(.init(widgetName: "W")))
    meter.bind(engine: engine, channels: [widget], mappings: [:])
    let inputs = engine.webWidgetInputs(widget: "W")
    let start = DispatchTime.now().uptimeNanoseconds - 500_000_000
    LDTXAudioAdvance(engine.native, start)
    for (slot, level) in [Float(1.5), 1.25].enumerated() {
      expectTrue(
        engine.push(
          interleaved: Array(repeating: level, count: 2048), to: inputs[slot], firstFrame: 0,
          hostTimeNanoseconds: start + UInt64(slot) * 250_000_000))
    }
    LDTXAudioAdvance(engine.native, start + 300_000_000)
    let reading = try require(meter.peak(for: "Widget"))
    expectEqual(reading.level, 1.5)
    let overload = try require(reading.lastOverload)
    expectTrue(abs(overload - reading.measuredAt - 0.25) < 0.000_001)
  }

  @Test("LUB-1055: Independent master volumes and monitor routing")
  func independentMasterVolumesAndMonitorRouting() {
    let channel = ProgramAudioChannel(
      id: "Mic", component: .inputAudioDevice(InputAudioDeviceComponent(inputDeviceID: "Mic")))
    var landscape = ProgramPreferences(masterVolume: 0.5, monitorVolume: 0.25)
    landscape.setAudioChannelGain(0.4, for: channel, in: [channel])
    var portrait = landscape
    portrait.masterVolume = 0.75
    expectTrue(abs(landscape.outputAudioChannelGain(for: channel, in: [channel]) - 0.2) < 0.00001)
    expectTrue(abs(portrait.outputAudioChannelGain(for: channel, in: [channel]) - 0.3) < 0.00001)
    landscape.setAudioMuted(true, inputDeviceName: "Mic")
    expectEqual(landscape.outputAudioChannelGain(for: channel, in: [channel]), 0)
    expectTrue(
      abs(landscape.monitorMixPreferences.outputAudioChannelGain(for: channel, in: [channel]) - 0.1)
        < 0.00001)
    expectEqual(portrait.masterVolume, 0.75)
  }

  @Test("LUB-1055: Audio mix settings round trip") func audioMixSettingsRoundTrip() throws {
    var source = ProgramPreferences(masterVolume: 0.5, monitorVolume: 0.25)
    source.setAudioMuted(true, inputDeviceName: "Mic")
    try expectEqual(
      JSONDecoder().decode(ProgramPreferences.self, from: JSONEncoder().encode(source)), source)
    let defaults = ProgramPreferences()
    expectEqual(defaults.masterVolume, 1)
    expectEqual(defaults.monitorVolume, 1)
  }
}

extension AudioMixRoutingUnitTestSuite {
  @Test("LUB-1055: Shared physical input and matching buses are reused")
  func sharedPhysicalInputAndMatchingBusesAreReused() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let input = engine.input(uid: "A", kind: 3)
    expectEqual(engine.input(uid: "A", kind: 3), input)
    let route = WorkspaceAudioEngine.Route(input: input, gain: 2, connected: true)
    let preview = UUID()
    let output = UUID()
    let previewBus = engine.configureBus(owner: preview, routes: [route], master: 3)
    expectEqual(engine.configureBus(owner: output, routes: [route], master: 3), previewBus)
    let changed = engine.configureBus(owner: preview, routes: [route], master: 4)
    expectTrue(changed != previewBus)
    expectEqual(engine.configureBus(owner: output, routes: [route], master: 4), changed)
    engine.releaseBus(owner: output)
    expectEqual(engine.configureBus(owner: preview, routes: [route], master: 4), changed)
  }

  @Test("LUB-1055: Monitor toggle does not restart workspace input")
  func monitorToggleDoesNotRestartWorkspaceInput() {
    let engine = WorkspaceAudioEngine(hardwareEnabled: false)
    let input = engine.input(uid: "A", kind: 3)
    let before = LDTXAudioGetStatistics(engine.native, input).generation
    for connected in [true, false, true] {
      engine.configureMonitor(
        routes: [.init(input: input, gain: 3, connected: connected)], master: 2)
      expectEqual(LDTXAudioGetStatistics(engine.native, input).generation, before)
    }
  }
}
