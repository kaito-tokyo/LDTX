// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A physical device identifier stored locally by the app.
public enum WorkspacePhysicalDeviceID: Codable, Equatable, Hashable, Sendable {
  case avCaptureDevice(uniqueID: String)
  case coreAudioDevice(uid: String)
}

public struct WorkspaceLocalState: Codable, Equatable, Sendable {
  public var recordingFolderPath: String?
  /// Security-scoped bookmark for `recordingFolderPath`; see ``SecurityScopedFolder``.
  public var recordingFolderBookmark: Data?
  public var monitorVolume: Double?
  public var selectedProgramInternalID: Int64?
  /// The audio sources heard in the Monitor: Audio Input Devices and Web Widgets that capture
  /// audio, by internal id.
  public var monitorAudioInputDeviceInternalIDs: Set<Int64>
  public var landscapeYouTubeLiveStreamID: String?
  public var portraitYouTubeLiveStreamID: String?
  /// The assigned Twitch stream key configuration ID.
  public var twitchStreamKeyID: String?

  public init(
    selectedProgramInternalID: Int64? = nil,
    recordingFolderPath: String? = nil,
    recordingFolderBookmark: Data? = nil,
    monitorVolume: Double? = nil,
    monitorAudioInputDeviceInternalIDs: Set<Int64> = [],
    landscapeYouTubeLiveStreamID: String? = nil,
    portraitYouTubeLiveStreamID: String? = nil,
    twitchStreamKeyID: String? = nil
  ) {
    self.recordingFolderPath = recordingFolderPath
    self.recordingFolderBookmark = recordingFolderBookmark
    self.monitorVolume = monitorVolume
    self.selectedProgramInternalID = selectedProgramInternalID
    self.monitorAudioInputDeviceInternalIDs = monitorAudioInputDeviceInternalIDs
    self.landscapeYouTubeLiveStreamID = landscapeYouTubeLiveStreamID
    self.portraitYouTubeLiveStreamID = portraitYouTubeLiveStreamID
    self.twitchStreamKeyID = twitchStreamKeyID
  }

  /// The Workspace's recording folder, or nil to use the application default.
  public var recordingFolderURL: URL? {
    SecurityScopedFolder.url(path: recordingFolderPath, bookmark: recordingFolderBookmark)
  }
}
