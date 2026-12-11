// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletInterface

// @unchecked Sendable: All mutable state is read and written only inside `lock`, a recursive lock
// so that `configure()` can be reached from locked entry points; `owners` is an immutable `let`.
public final class ProgramAudioPeakMeter: ProgramAudioPeakMeterPresenting, @unchecked Sendable {
  public typealias Master = WorkspaceAudioMaster
  private let lock = NSRecursiveLock()
  private var engine: WorkspaceAudioEngine?
  private var channels: [ProgramAudioChannel] = []
  private var masterChannels = [[ProgramAudioChannel](), [ProgramAudioChannel]()]
  private var mappings: [String: String] = [:]
  private var preferences = [ProgramPreferences(), ProgramPreferences()]
  private let owners = [UUID(), UUID()]
  private var buses: [UInt64] = []
  private var peakCache: [String: (UInt64, Float)] = [:]
  private var inputIDs: [String: [UInt64]] = [:]
  public init() {}
  public func updateMasterGains(
    landscapeChannels: [ProgramAudioChannel], portraitChannels: [ProgramAudioChannel],
    landscape: ProgramPreferences, portrait: ProgramPreferences
  ) {
    lock.withLock {
      masterChannels = [landscapeChannels, portraitChannels]
      self.channels = landscapeChannels + portraitChannels
      preferences = [landscape, portrait]
      configure()
    }
  }
  func bind(
    engine: WorkspaceAudioEngine, channels: [ProgramAudioChannel], mappings: [String: String]
  ) {
    lock.withLock {
      self.engine = engine
      self.channels = channels
      self.mappings = mappings
      configure()
    }
  }
  private func configure() {
    guard let engine else { return }
    buses = preferences.enumerated().map { index, preference in
      engine.configureBus(
        owner: owners[index],
        routes: engine.routes(
          channels: masterChannels[index], mappings: mappings, preferences: preference),
        master: Float(preference.masterVolume))
    }
    var inputEntries: [(String, [UInt64])] = []
    var seenKeys = Set<String>()
    for channel in channels {
      let key = channels.audioChannelKey(for: channel)
      guard seenKeys.insert(key).inserted else { continue }
      if case .inputAudioDevice = channel.component {
        guard let uid = mappings[channels.inputAudioDeviceMappingKey(for: channel)] else {
          continue
        }
        inputEntries.append((key, [engine.input(uid: uid)]))
      } else {
        inputEntries.append((key, engine.unmappedInputs(for: channel, key: key)))
      }
    }
    inputIDs = Dictionary(uniqueKeysWithValues: inputEntries)
  }
  public func peak(for master: Master) -> Float {
    lock.withLock {
      guard let engine, buses.indices.contains(master.rawValue) else { return 0 }
      // A shared bus has two UI readers; cache one observation per display tick.
      return cachedPeak(engine: engine, source: buses[master.rawValue], raw: false)
    }
  }
  public func peak(for channelKey: String) -> Float {
    lock.withLock {
      guard let engine, let inputs = inputIDs[channelKey] else { return 0 }
      // A Web Widget channel has one input per stream slot; its level is the loudest.
      return inputs.map { cachedPeak(engine: engine, source: $0, raw: true) }.max() ?? 0
    }
  }
  private func cachedPeak(engine: WorkspaceAudioEngine, source: UInt64, raw: Bool) -> Float {
    let tick = DispatchTime.now().uptimeNanoseconds / 33_333_333
    let key = "\(raw):\(source)"
    if let (previous, value) = peakCache[key], previous == tick { return value }
    let value = engine.peak(source: source, raw: raw)
    peakCache[key] = (tick, value)
    return value
  }
  public func reset() {
    lock.withLock {
      if let engine { for owner in owners { engine.releaseBus(owner: owner) } }
      engine = nil
      buses = []
      inputIDs = [:]
      peakCache = [:]
    }
  }
}
