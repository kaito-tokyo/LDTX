// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Testing

extension OutputTestSuite {
  @Suite
  struct WorkspaceOutputChoicesUnitTestSuite {
    private func settings(
      youtube: Bool? = nil, twitch: Bool? = nil, recording: Bool? = nil,
      landscape: Bool? = nil, portrait: Bool? = nil
    ) -> Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 {
      var settings = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
      settings.youtubeEnabled = youtube
      settings.twitchEnabled = twitch
      settings.recordingEnabled = recording
      if landscape != nil || portrait != nil {
        var recordingSettings = Ldtx_Workspace_V4_RecordingOutputSettings()
        recordingSettings.recordsLandscape = landscape
        recordingSettings.recordsPortrait = portrait
        settings.recordingSettings = recordingSettings
      }
      return settings
    }

    @Test("LUB-1079.1: Read the streaming choice from the saved switches")
    func readStreamingChoice() {
      expectEqual(settings().streamingChoice, .off)
      expectEqual(settings(youtube: false, twitch: false).streamingChoice, .off)
      expectEqual(settings(youtube: true).streamingChoice, .youtube)
      expectEqual(settings(twitch: true).streamingChoice, .twitch)
      expectEqual(settings(youtube: true, twitch: true).streamingChoice, .youtubeAndTwitch)
      expectEqual(WorkspaceStreamingChoice.youtubeAndTwitch.title, "YouTube + Twitch")
    }

    @Test("LUB-1079.2: A streaming choice sets both switches")
    func streamingChoiceSetsBothSwitches() {
      var value = settings(youtube: true, twitch: true)
      value.twitchSettings = .with { $0.mode = .dualFormat }
      value.youtubeSettings = .with { $0.ingestMode = .portraitRtmps }

      value.setStreamingChoice(.twitch)
      expectEqual(value.youtubeEnabled, false)
      expectEqual(value.twitchEnabled, true)
      value.setStreamingChoice(.youtube)
      expectEqual(value.youtubeEnabled, true)
      expectEqual(value.twitchEnabled, false)
      value.setStreamingChoice(.youtubeAndTwitch)
      expectEqual(value.youtubeEnabled, true)
      expectEqual(value.twitchEnabled, true)
      expectEqual(value.twitchSettings?.mode, .dualFormat)
      expectEqual(value.youtubeSettings?.ingestMode, .portraitRtmps)
      value.setStreamingChoice(.off)
      expectEqual(value.youtubeEnabled, false)
      expectEqual(value.twitchEnabled, false)
      expectEqual(value.twitchSettings?.mode, .dualFormat)
      expectEqual(value.youtubeSettings?.ingestMode, .portraitRtmps)
    }

    @Test("LUB-1079.3: Read the recording toggles from the saved values")
    func readRecordingToggles() {
      for enabled in [false, true] {
        for landscape in [false, true] {
          for portrait in [false, true] {
            let value = settings(recording: enabled, landscape: landscape, portrait: portrait)
            expectEqual(value.recordsLandscape, enabled && landscape)
            expectEqual(value.recordsPortrait, enabled && portrait)
          }
        }
      }
      expectEqual(settings().recordsLandscape, false)
      expectEqual(settings().recordsPortrait, false)
    }

    @Test("LUB-1079.4: Toggle each recording Canvas independently")
    func toggleRecordingCanvases() {
      var value = settings(recording: false, landscape: true, portrait: true)
      value.recordingSettings?.customFields = ["show": "LDTX"]
      value.recordsPortrait = true
      expectEqual(value.recordingEnabled, true)
      expectEqual(value.recordingSettings?.recordsLandscape, false)
      expectEqual(value.recordsPortrait, true)
      value.recordsLandscape = true
      expectEqual(value.recordsLandscape, true)
      expectEqual(value.recordsPortrait, true)
      value.recordsPortrait = false
      expectEqual(value.recordsLandscape, true)
      expectEqual(value.recordsPortrait, false)
      value.recordsLandscape = false
      expectEqual(value.recordingEnabled, false)
      expectEqual(value.recordsLandscape, false)
      expectEqual(value.recordingSettings?.recordsLandscape, true)
      expectEqual(value.recordingSettings?.customFields, ["show": "LDTX"])
    }
  }
}
