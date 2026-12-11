// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import Foundation
import LDTXCorelibs

/// Preview adapter; Workspace owns the native engine independently of panes.
// @unchecked Sendable: `engine` is an immutable `let`, and `mappings` is written by `restart` and
// read by `updateGains` only from `WorkspaceAudioCoordinator`, which runs each restart after the
// previous one finished, so these accesses never overlap.
public final class ProgramAudioMonitor: @unchecked Sendable {
  private let engine: WorkspaceAudioEngine
  private var mappings: [String: String] = [:]
  public init(engine: WorkspaceAudioEngine) { self.engine = engine }
  public func restart(
    audioChannels: [ProgramAudioChannel], inputAudioDeviceMappings: [String: String],
    programPreferences: ProgramPreferences, inputPassthroughChannelKeys: Set<String>,
    peakMeter: ProgramAudioPeakMeter,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    mappings = inputAudioDeviceMappings
    peakMeter.bind(engine: engine, channels: audioChannels, mappings: mappings)
    updateGains(
      audioChannels: audioChannels, preferences: programPreferences,
      inputPassthroughChannelKeys: inputPassthroughChannelKeys)
    completionHandler(.success(()))
  }
  public func updateGains(
    audioChannels: [ProgramAudioChannel], preferences: ProgramPreferences,
    inputPassthroughChannelKeys: Set<String>
  ) {
    let routes = audioChannels.flatMap { channel -> [WorkspaceAudioEngine.Route] in
      let key = audioChannels.audioChannelKey(for: channel)
      let inputs: [UInt64]
      let connected: Bool
      switch channel.component {
      case .inputAudioDevice:
        guard let uid = mappings[audioChannels.inputAudioDeviceMappingKey(for: channel)] else {
          return []
        }
        inputs = [engine.input(uid: uid)]
        connected = inputPassthroughChannelKeys.contains(key)
      case .webWidget:
        // Like an Audio Input Device, a Web Widget is heard only when selected for the Monitor.
        inputs = engine.unmappedInputs(for: channel, key: key)
        connected = inputPassthroughChannelKeys.contains(key)
      case .silentAudio, .testPatternAudio:
        inputs = engine.unmappedInputs(for: channel, key: key)
        connected = true
      }
      let gain = Float(preferences.audioChannelGain(for: channel, in: audioChannels))
      return inputs.map {
        WorkspaceAudioEngine.Route(channelKey: key, input: $0, gain: gain, connected: connected)
      }
    }
    engine.configureMonitor(
      routes: routes,
      master: Float(ProgramPreferences.clampedAudioChannelGain(preferences.masterVolume)))
  }
  public func stop(completionHandler: @escaping @Sendable () -> Void = {}) {
    engine.configureMonitor(routes: [], master: 1)
    completionHandler()
  }

  /// Applies values to the already configured topology. It never creates an
  /// input, changes monitor membership, or cancels a resource operation.
  public func updateValues(audioChannels: [ProgramAudioChannel], preferences: ProgramPreferences) {
    var gains: [String: Float] = [:]
    for channel in audioChannels {
      let key = audioChannels.audioChannelKey(for: channel)
      gains[key] = Float(preferences.audioChannelGain(for: channel, in: audioChannels))
    }
    engine.updateMonitorValues(
      gains: gains,
      master: Float(ProgramPreferences.clampedAudioChannelGain(preferences.masterVolume)))
  }
}
