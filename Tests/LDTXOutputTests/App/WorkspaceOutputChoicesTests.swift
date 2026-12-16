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
      expectTrue(!WorkspaceStreamingChoice.youtubeAndTwitch.isSelectable)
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
      value.setStreamingChoice(.off)
      expectEqual(value.youtubeEnabled, false)
      expectEqual(value.twitchEnabled, false)
      expectEqual(value.twitchSettings?.mode, .dualFormat)
      expectEqual(value.youtubeSettings?.ingestMode, .portraitRtmps)
    }

    @Test("LUB-1079.3: Read the recording choice from the saved values")
    func readRecordingChoice() {
      expectEqual(settings().recordingChoice, .off)
      expectEqual(settings(recording: false, landscape: true).recordingChoice, .off)
      expectEqual(settings(recording: true, landscape: true).recordingChoice, .landscape)
      expectEqual(settings(recording: true, portrait: true).recordingChoice, .portrait)
      expectEqual(
        settings(recording: true, landscape: true, portrait: true).recordingChoice,
        .landscapeAndPortrait)
      expectEqual(settings(recording: true).recordingChoice, .noCanvas)
    }

    @Test("LUB-1079.4: A recording choice sets the recording switch and its Canvases")
    func recordingChoiceSetsSwitchAndCanvases() {
      var value = settings(recording: true, landscape: true, portrait: false)
      value.recordingSettings?.customFields = ["show": "LDTX"]

      value.setRecordingChoice(.off)
      expectEqual(value.recordingEnabled, false)
      expectEqual(value.recordingSettings?.recordsLandscape, true)
      value.setRecordingChoice(.portrait)
      expectEqual(value.recordingEnabled, true)
      expectEqual(value.recordingSettings?.recordsLandscape, false)
      expectEqual(value.recordingSettings?.recordsPortrait, true)
      expectEqual(value.recordingSettings?.customFields, ["show": "LDTX"])
    }
  }
}
