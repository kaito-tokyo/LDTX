// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs

/// Identifies the fields to read and update for one Program canvas.
public struct WorkspaceCanvasTarget {
  public let layerIDs: WritableKeyPath<Ldtx_Workspace_V4_ProgramPreferences, [Int64]>
  public let preferences:
    WritableKeyPath<
      Ldtx_Workspace_V4_WorkspacePreferencesV4, [Int64: Ldtx_Workspace_V4_ProgramPreferences]
    >
  public let profileID: KeyPath<Ldtx_Workspace_V4_CanvasConfiguration, String?>
  public let videoBitRate: KeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?>
  public let defaultProfile: ProgramOutputProfile
  public let expectedProfileID: String
  public let audioMix: WorkspaceAudioMix

  public static var landscape: Self {
    Self(
      layerIDs: \.videoLayerInternalIds, preferences: \.landscapeProgramPreferences,
      profileID: \.landscapeProfileID, videoBitRate: \.landscapeVideoBitRate,
      defaultProfile: .sdr1080p60, expectedProfileID: "sdr-landscape-1080p60",
      audioMix: .landscape)
  }

  public static var portrait: Self {
    Self(
      layerIDs: \.videoLayerInternalIds, preferences: \.portraitProgramPreferences,
      profileID: \.portraitProfileID, videoBitRate: \.portraitVideoBitRate,
      defaultProfile: .sdrPortrait1080p60, expectedProfileID: "sdr-portrait-1080p60",
      audioMix: .portrait)
  }

  /// The configured video bit rate, or the default profile's when none is configured.
  public func resolvedVideoBitRate(in configuration: Ldtx_Workspace_V4_CanvasConfiguration) -> Int {
    let bitRate = configuration[keyPath: videoBitRate] ?? 0
    return bitRate == 0 ? defaultProfile.videoBitRate : Int(bitRate)
  }
}

/// A read-only projection of the current persisted values for one canvas.
public struct WorkspaceProgramCanvasSnapshot: Sendable {
  public let audioChannelGainsDecibels: [Int64: Ldtx_Workspace_V4_Rational32]
  /// The audio sources that are muted or do not join this canvas's mix.
  public let silentAudioChannelIDs: Set<Int64>
  public let programInternalID: Int64
  public let layerIDs: [Int64]
  public let preferences: Ldtx_Workspace_V4_ProgramPreferences
  public let outputProfile: ProgramOutputProfile
  public let frameRate: Int

  public init(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    programInternalID: Int64, target: WorkspaceCanvasTarget
  ) throws {
    guard definition.programs.contains(where: { $0.internalID == programInternalID })
    else {
      throw WorkspaceCanvasSnapshotError.missingProgram(programInternalID)
    }
    let config = definition.canvasConfiguration ?? .init()
    let profileID = config[keyPath: target.profileID] ?? ""
    guard profileID.isEmpty || profileID == target.expectedProfileID else {
      throw WorkspaceCanvasSnapshotError.unsupportedOutputProfile(profileID)
    }
    audioChannelGainsDecibels = preferences.audioChannelGainsDecibels
    silentAudioChannelIDs = Set(
      Set(preferences.audioChannelMuted.keys).union(preferences.audioMixMembership.keys)
        .filter { preferences.isAudioChannelSilent($0, in: target.audioMix) })
    self.programInternalID = programInternalID
    self.preferences = preferences[keyPath: target.preferences][programInternalID] ?? .init()
    layerIDs = self.preferences[keyPath: target.layerIDs]
    outputProfile = target.defaultProfile.withVideoBitRate(target.resolvedVideoBitRate(in: config))
    let configuredRate = config.frameRate ?? 0
    frameRate = configuredRate == 0 ? outputProfile.frameRate : Int(configuredRate)
  }
}

public enum WorkspaceCanvasSnapshotError: Error, Equatable {
  case missingProgram(Int64)
  case unsupportedOutputProfile(String)
}
