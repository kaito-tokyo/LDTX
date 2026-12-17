// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXMessages
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite("Audio mix membership")
struct AudioMixMembershipUnitTestSuite {
  @Test("A source without an entry joins every mix")
  func defaultJoinsEveryMix() {
    let preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    for mix in WorkspaceAudioMix.allCases {
      #expect(preferences.audioChannel(7, joins: mix))
      #expect(!preferences.isAudioChannelSilent(7, in: mix))
    }
  }

  @Test("Leaving one mix keeps the others, and rejoining every mix removes the entry")
  func membershipEdits() throws {
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.setAudioChannel(7, joins: false, mix: .vod)
    preferences.setAudioChannel(7, joins: false, mix: .portrait)
    #expect(preferences.audioChannel(7, joins: .landscape))
    #expect(!preferences.audioChannel(7, joins: .portrait))
    #expect(!preferences.audioChannel(7, joins: .vod))
    let decoded = try Ldtx_Workspace_V4_WorkspacePreferencesV4(
      serializedBytes: preferences.serializedData())
    #expect(decoded == preferences)
    preferences.setAudioChannel(7, joins: true, mix: .vod)
    preferences.setAudioChannel(7, joins: true, mix: .portrait)
    #expect(preferences.audioMixMembership.isEmpty)
  }

  @Test("Mute silences a source in every mix without changing membership")
  func muteSilencesEveryMix() {
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelMuted[7] = true
    for mix in WorkspaceAudioMix.allCases {
      #expect(preferences.audioChannel(7, joins: mix))
      #expect(preferences.isAudioChannelSilent(7, in: mix))
    }
  }

  @Test("Two mixes differ only when some source joins one but not the other")
  func mixesDifferByMembership() {
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelMuted[7] = true
    #expect(!preferences.audioMix(.vod, differsFrom: .landscape))
    preferences.setAudioChannel(7, joins: false, mix: .portrait)
    #expect(!preferences.audioMix(.vod, differsFrom: .landscape))
    #expect(preferences.audioMix(.portrait, differsFrom: .landscape))
    preferences.setAudioChannel(8, joins: false, mix: .vod)
    #expect(preferences.audioMix(.vod, differsFrom: .landscape))
  }
}
