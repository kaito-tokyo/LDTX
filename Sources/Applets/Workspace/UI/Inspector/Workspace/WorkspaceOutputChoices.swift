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
  /// Both services at once. The inspector lists it disabled until YouTube can share Twitch's
  /// encodes; only a saved Workspace can hold it.
  case youtubeAndTwitch

  /// Whether the inspector lets the user pick this choice.
  var isSelectable: Bool { self != .youtubeAndTwitch }
}

/// Which Canvases the Output inspector records. The output settings keep the recording switch
/// and each Canvas as independent values; the inspector offers only the combinations that record.
enum WorkspaceRecordingChoice: Hashable, CaseIterable {
  case off
  case landscape
  case portrait
  case landscapeAndPortrait
  /// Recording on with no Canvas, which records nothing. Only a saved Workspace can hold it.
  case noCanvas

  /// The choices the inspector offers.
  static let offered: [WorkspaceRecordingChoice] = [
    .off, .landscape, .portrait, .landscapeAndPortrait,
  ]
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

  /// The recording choice the saved values describe. Recording off hides the Canvas switches.
  var recordingChoice: WorkspaceRecordingChoice {
    guard recordingEnabled == true else { return .off }
    switch (recordingSettings?.recordsLandscape == true, recordingSettings?.recordsPortrait == true)
    {
    case (false, false): return .noCanvas
    case (true, false): return .landscape
    case (false, true): return .portrait
    case (true, true): return .landscapeAndPortrait
    }
  }

  /// Sets the recording switch and the Canvas switches for a choice. Turning recording off keeps
  /// the Canvas switches, so turning it back on elsewhere restores them.
  mutating func setRecordingChoice(_ choice: WorkspaceRecordingChoice) {
    let canvases: (landscape: Bool, portrait: Bool)
    switch choice {
    case .off:
      recordingEnabled = false
      return
    case .landscape: canvases = (true, false)
    case .portrait: canvases = (false, true)
    case .landscapeAndPortrait: canvases = (true, true)
    case .noCanvas: canvases = (false, false)
    }
    recordingEnabled = true
    var settings = recordingSettings ?? .init()
    settings.recordsLandscape = canvases.landscape
    settings.recordsPortrait = canvases.portrait
    recordingSettings = settings
  }
}

extension WorkspaceStreamingChoice {
  var title: String {
    switch self {
    case .off: "Off"
    case .youtube: "YouTube"
    case .twitch: "Twitch"
    case .youtubeAndTwitch: "YouTube + Twitch (Unsupported)"
    }
  }
}

extension WorkspaceRecordingChoice {
  var title: String {
    switch self {
    case .off: "Off"
    case .landscape: "Landscape"
    case .portrait: "Portrait"
    case .landscapeAndPortrait: "Landscape + Portrait"
    case .noCanvas: "No Canvas (Unsupported)"
    }
  }
}
