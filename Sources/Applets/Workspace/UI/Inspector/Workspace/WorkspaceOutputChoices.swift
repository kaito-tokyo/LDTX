// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletModel

/// Where the Output inspector streams. The output settings keep YouTube and Twitch as
/// independent switches; the inspector offers only the combinations LDTX supports.
enum WorkspaceStreamingChoice: Hashable, CaseIterable {
  case off
  case youtube
  case twitch
  case youtubeAndTwitch
}

extension Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 {
  /// The streaming choice the saved switches describe.
  var streamingChoice: WorkspaceStreamingChoice {
    switch (youtubeEnabled == true, twitchEnabled == true) {
    case (false, false): .off
    case (true, false): .youtube
    case (false, true): .twitch
    case (true, true): .youtubeAndTwitch
    }
  }

  /// Sets both streaming switches for a choice, leaving each service's own settings as they are.
  mutating func setStreamingChoice(_ choice: WorkspaceStreamingChoice) {
    switch choice {
    case .off:
      youtubeEnabled = false
      twitchEnabled = false
    case .youtube:
      youtubeEnabled = true
      twitchEnabled = false
    case .twitch:
      youtubeEnabled = false
      twitchEnabled = true
    case .youtubeAndTwitch:
      youtubeEnabled = true
      twitchEnabled = true
    }
  }

  var recordsLandscape: Bool {
    get { recordingEnabled == true && recordingSettings?.recordsLandscape == true }
    set { setRecording(landscape: newValue, portrait: recordsPortrait) }
  }

  var recordsPortrait: Bool {
    get { recordingEnabled == true && recordingSettings?.recordsPortrait == true }
    set { setRecording(landscape: recordsLandscape, portrait: newValue) }
  }

  private mutating func setRecording(landscape: Bool, portrait: Bool) {
    recordingEnabled = landscape || portrait
    // Preserve the last selection when off, but only re-enable explicitly selected Canvases.
    guard landscape || portrait else { return }
    var settings = recordingSettings ?? .init()
    settings.recordsLandscape = landscape
    settings.recordsPortrait = portrait
    recordingSettings = settings
  }
}

extension WorkspaceStreamingChoice {
  var title: String {
    switch self {
    case .off: "Off"
    case .youtube: "YouTube"
    case .twitch: "Twitch"
    case .youtubeAndTwitch: "YouTube + Twitch"
    }
  }
}
