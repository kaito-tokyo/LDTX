// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// The audio mixes an audio source can join.
public enum WorkspaceAudioMix: CaseIterable, Sendable {
  /// The mix of every Landscape Program.
  case landscape
  /// The mix of every Portrait Program.
  case portrait
  /// The mix of the Twitch VOD audio track.
  case vod

  var excluded: WritableKeyPath<Ldtx_Workspace_V4_AudioMixMembership, Bool?> {
    switch self {
    case .landscape: \.landscapeExcluded
    case .portrait: \.portraitExcluded
    case .vod: \.vodExcluded
    }
  }
}

extension Ldtx_Workspace_V4_WorkspacePreferencesV4 {
  /// Whether the audio source joins the mix. A source without a membership entry joins every
  /// mix. Mute does not change membership.
  public func audioChannel(_ id: Int64, joins mix: WorkspaceAudioMix) -> Bool {
    audioMixMembership[id]?[keyPath: mix.excluded] != true
  }

  /// Records whether the audio source joins the mix, removing an entry that joins every mix.
  public mutating func setAudioChannel(_ id: Int64, joins: Bool, mix: WorkspaceAudioMix) {
    var membership = audioMixMembership[id] ?? .init()
    membership[keyPath: mix.excluded] = joins ? nil : true
    let joinsEverything = WorkspaceAudioMix.allCases.allSatisfy {
      membership[keyPath: $0.excluded] != true
    }
    audioMixMembership[id] = joinsEverything ? nil : membership
  }

  /// Whether some audio source joins one mix but not the other. Mute and gain apply to every
  /// mix alike, so membership alone tells whether two mixes can differ.
  public func audioMix(_ mix: WorkspaceAudioMix, differsFrom other: WorkspaceAudioMix) -> Bool {
    audioMixMembership.keys.contains {
      audioChannel($0, joins: mix) != audioChannel($0, joins: other)
    }
  }

  /// Whether the audio source is silent in the mix: muted, or not a member of it.
  public func isAudioChannelSilent(_ id: Int64, in mix: WorkspaceAudioMix) -> Bool {
    audioChannelMuted[id] == true || !audioChannel(id, joins: mix)
  }
}
