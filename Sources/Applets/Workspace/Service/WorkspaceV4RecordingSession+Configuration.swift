// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFAudio
import AVFoundation
import CoreImage
import Foundation
import LDTXBackgroundSegmentation
import LDTXCapture
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXRecording
import LDTXTaskQueue
import LDTXTwitchEnhancedBroadcasting
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import OSLog
import Observation
import Synchronization

extension WorkspaceV4RecordingSession {
  var isFailed: Bool {
    if case .failed = state { return true }
    return false
  }

  var failureMessage: String? {
    if case .failed(let message) = state { return message }
    return nil
  }

  var landscapePreferences: ProgramPreferences {
    guard let id = selectedProgramInternalID else { return ProgramPreferences() }
    return preferences(
      windowRuntime.preferences.landscapeProgramPreferences[id] ?? .init(), mix: .landscape)
  }

  var selectedProgramInternalID: Int64? {
    let programs = windowRuntime.definition.programs
    guard let selectedID = localStateProvider().selectedProgramInternalID,
      programs.contains(where: { $0.internalID == selectedID })
    else { return programs.first?.internalID }
    return selectedID
  }

  func portraitPreferences(for programInternalID: Int64) -> ProgramPreferences {
    preferences(
      windowRuntime.preferences.portraitProgramPreferences[programInternalID] ?? .init(),
      mix: .portrait)
  }

  /// The Twitch VOD mix: the master volume of the Program on the Canvas that mixes it, with the
  /// VOD membership.
  func vodPreferences(for programInternalID: Int64?) -> ProgramPreferences {
    guard let programInternalID else { return ProgramPreferences() }
    let canvasPreferences =
      vodAudioMixCanvas == .portrait
      ? windowRuntime.preferences.portraitProgramPreferences
      : windowRuntime.preferences.landscapeProgramPreferences
    return preferences(canvasPreferences[programInternalID] ?? .init(), mix: .vod)
  }

  func preferences(
    _ preference: Ldtx_Workspace_V4_ProgramPreferences, mix: WorkspaceAudioMix
  ) -> ProgramPreferences {
    let gain =
      (preference.audioMasterVolumeDecibels?.double ?? 0)
    var preferences = ProgramPreferences(
      masterVolume: ProgramPreferences.linearAudioChannelGain(fromDecibels: gain))
    let workspacePreferences = windowRuntime.preferences
    let gains = workspacePreferences.audioChannelGainsDecibels
    let ids = Set(gains.keys).union(workspacePreferences.audioChannelMuted.keys)
      .union(workspacePreferences.audioMixMembership.keys)
    for inputDeviceInternalID in ids {
      let key = WorkspaceRuntimeKey.key(for: inputDeviceInternalID)
      preferences.audioChannelGainsByName[key] =
        ProgramPreferences.linearAudioChannelGain(
          fromDecibels: (gains[inputDeviceInternalID]?.double ?? 0))
      preferences.audioMutedByInputDeviceName[key] =
        workspacePreferences.isAudioChannelSilent(inputDeviceInternalID, in: mix)
    }
    return preferences
  }

  func audioDeviceIDsByInputKey() -> [String: String] {
    let physicalDeviceIDs = physicalDeviceIDsProvider()
    return WorkspaceRuntimeKey.coreAudioDeviceUIDs(of: windowRuntime.definition) {
      physicalDeviceIDs[$0]
    }
  }

  var inputAudioTracks: [SessionRecordAudioTrack] {
    let names: [String: String] = Dictionary(
      uniqueKeysWithValues:
        windowRuntime.definition.audioDevices.compactMap { input in
          guard let id = WorkspaceInternalID.checked(input.internalID, of: "Audio Input Device"),
            let name = input.displayName
          else { return nil }
          return (WorkspaceRuntimeKey.key(for: id), name)
        })
    return SessionRecordAudioTrack.make(
      deviceIDsByInputKey: audioDeviceIDsByInputKey(), deviceNamesByInputKey: names)
  }

  /// Keep the folder and selected keys private to one start attempt, outside
  /// the document, dialog and diagnostic output.
  public struct OutputDestinations: Equatable, Sendable, CustomReflectable {
    let recordingFolder: RecordingFolder?
    let keys: StreamKeys

    public var customMirror: Mirror { Mirror(self, children: []) }
  }

  struct RecordingFolder: Equatable, Sendable {
    let url: URL
    let source: String

    static func == (lhs: Self, rhs: Self) -> Bool {
      // A Workspace assignment can point to the same folder as the default.
      lhs.url.standardizedFileURL == rhs.url.standardizedFileURL
    }
  }

  struct StreamKeys: Equatable, Sendable, CustomReflectable {
    let landscapeID: String?
    let portraitID: String?
    let twitchID: String?
    let youtube: [YouTubeRTMPSStreamKeyConfiguration]
    let twitch: [TwitchStreamKeyConfiguration]

    var customMirror: Mirror { Mirror(self, children: []) }
  }

  public static var outputSettingsChanged: NSError {
    NSError(
      domain: "WorkspaceOutput", code: 4,
      userInfo: [
        NSLocalizedDescriptionKey:
          "Output settings changed. Review the destinations and start output again."
      ])
  }

  /// Resolve only active routes, in Canvas order. Retain even a missing key's
  /// assigned ID so a change cannot silently turn it into another destination.
  public func outputDestinations(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    matching expected: OutputDestinations? = nil
  ) throws -> OutputDestinations {
    let local = localStateProvider()
    let folder = recordingFolder(for: output, local: local)
    let mode = output.youtubeSettings?.ingestMode ?? .unspecified
    let landscapeID =
      output.youtubeEnabled == true && mode.usesLandscapeRTMPS
      ? local.landscapeYouTubeLiveStreamID : nil
    let portraitID =
      output.youtubeEnabled == true && mode.usesPortraitRTMPS
      ? local.portraitYouTubeLiveStreamID : nil
    let twitchID = output.twitchEnabled == true ? local.twitchStreamKeyID : nil
    let youtube: [YouTubeRTMPSStreamKeyConfiguration]
    let twitch: [TwitchStreamKeyConfiguration]
    do {
      youtube = output.youtubeEnabled == true ? try streamKeyConfigurationsProvider() : []
    } catch {
      throw WorkspaceStreamingOutputError.youtube(tagging: error)
    }
    do {
      twitch = output.twitchEnabled == true ? try twitchStreamKeyConfigurationsProvider() : []
    } catch {
      throw WorkspaceStreamingOutputError.twitch(tagging: error)
    }
    let keys = StreamKeys(
      landscapeID: landscapeID, portraitID: portraitID, twitchID: twitchID,
      youtube: [landscapeID, portraitID].compactMap { id in youtube.first { $0.id == id } },
      twitch: twitch.filter { $0.id == twitchID })
    let destinations = OutputDestinations(recordingFolder: folder, keys: keys)
    if let expected, destinations != expected { throw Self.outputSettingsChanged }
    return expected ?? destinations
  }

  func makeYouTubeRTMPSService(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    keys: StreamKeys,
    canvasEncodings: [RTMPSCanvas: RTMPSVideoEncodingMetadata]
  ) throws -> RTMPSWorkspaceService {
    let destinations: RTMPSDestinations
    do {
      destinations = try WorkspaceV4YouTubeRTMPSDestinationResolver.resolve(
        output: output, configurations: keys.youtube,
        landscapeStreamID: keys.landscapeID, portraitStreamID: keys.portraitID)
    } catch {
      throw WorkspaceStreamingOutputError.youtube(tagging: error)
    }
    let attemptID = outputAttemptID
    return RTMPSWorkspaceService(
      destinations: destinations,
      videoEncodingMetadata: canvasEncodings,
      eventHandler: { [weak self] canvas, event in
        self?.reportStreamEvent(
          event, for: canvas == .landscape ? .youtubeLandscape : .youtubePortrait,
          attemptID: attemptID)
        // Event descriptions contain fixed phases, counts and media dimensions only.
        rtmpsEventLogger.notice(
          "RTMPS event attempt=\(attemptID, privacy: .public) canvas=\(canvas.rawValue, privacy: .public) event=\(event.logDescription, privacy: .public)"
        )
      },
      failureHandler: { [weak self] error in
        let tagged = WorkspaceStreamingOutputError.youtube(tagging: error)
        Task { @MainActor in await self?.fail(tagged) }
      })
  }

  func makeTwitchRTMPSService(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    keys: StreamKeys,
    canvasEncodings: [RTMPSCanvas: RTMPSVideoEncodingMetadata]
  ) throws -> RTMPSWorkspaceService {
    let destinations: RTMPSDestinations
    do {
      destinations = try WorkspaceV4TwitchRTMPSDestinationResolver.resolve(
        output: output, configurations: keys.twitch, streamKeyID: keys.twitchID)
      #if LDTX_TWITCH_KEY_QUERY_AUDIT
        for destination in [destinations.landscape, destinations.portrait].compactMap({ $0 }) {
          guard
            TwitchStreamKeyConfiguration.query(in: destination.streamName) == "bandwidthtest=true"
          else { throw RTMPSError.invalidDestination }
        }
      #endif
    } catch {
      throw WorkspaceStreamingOutputError.twitch(tagging: error)
    }
    let attemptID = outputAttemptID
    // Twitch's own encoding, when it has one, runs at the Twitch limit; see the media hubs.
    return RTMPSWorkspaceService(
      destinations: destinations,
      videoEncodingMetadata: canvasEncodings.mapValues {
        RTMPSVideoEncodingMetadata(
          frameRate: $0.frameRate,
          bitRate: min($0.bitRate, WorkspaceV4TwitchVideoEncoding.maximumVideoBitRate))
      },
      eventHandler: { [weak self] canvas, event in
        self?.reportStreamEvent(event, for: .twitch, attemptID: attemptID)
        // Event descriptions contain fixed phases, counts and media dimensions only.
        twitchEventLogger.notice(
          "RTMPS event attempt=\(attemptID, privacy: .public) canvas=\(canvas.rawValue, privacy: .public) event=\(event.logDescription, privacy: .public)"
        )
      },
      failureHandler: { [weak self] error in
        let tagged = WorkspaceStreamingOutputError.twitch(tagging: error)
        Task { @MainActor in await self?.fail(tagged) }
      })
  }

  private func recordingFolder(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4, local: WorkspaceLocalState
  ) -> RecordingFolder? {
    guard output.recordingEnabled == true,
      output.recordingSettings?.recordsLandscape == true
        || output.recordingSettings?.recordsPortrait == true
    else { return nil }
    if let assigned = local.recordingFolderURL {
      return RecordingFolder(url: assigned, source: "workspace")
    }
    if let preferred = applicationOutputPreferences.defaultOutputDirectory {
      return RecordingFolder(url: preferred, source: "application")
    }
    return RecordingFolder(
      url: DefaultLocalOutputService(fileManager: .default).defaultBaseDirectory, source: "default")
  }

  var applicationOutputPreferences: ApplicationOutputPreferences {
    applicationSettings.loadApplicationOutputPreferences()
  }

  func requestRequiredCaptureAccess(
    configurations: [ProgramRuntimeConfiguration]
  ) async throws {
    let requiresVideoAccess = configurations.contains { configuration in
      configuration.composite.steps.contains { step in
        guard case .inputCameraDevice(let input) = step.component,
          let inputDeviceID = input.inputDeviceID
        else { return false }
        return configuration.cameraIDsByInputKey[inputDeviceID] != nil
      }
    }
    let audioInputIDs = Set(
      configurations.flatMap { configuration in
        configuration.audioChannels.compactMap { channel -> Int64? in
          guard case .inputAudioDevice(let input) = channel.component,
            let inputDeviceID = input.inputDeviceID
          else { return nil }
          return WorkspaceRuntimeKey.internalID(in: inputDeviceID)
        }
      })
    let requiresMicrophoneAccess = audioInputIDs.contains(where: {
      if case .coreAudioDevice? = physicalDeviceIDsProvider()[$0] {
        true
      } else {
        false
      }
    })
    Self.outputLogger.notice(
      "output capture access attempt=\(self.outputAttemptID, privacy: .public) camera=\(requiresVideoAccess, privacy: .public) cameraStatus=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue, privacy: .public) microphone=\(requiresMicrophoneAccess, privacy: .public) microphoneStatus=\(AVAudioApplication.shared.recordPermission.rawValue, privacy: .public)"
    )
    if requiresVideoAccess, await requestVideoAccess() == false {
      throw CameraCaptureServiceError.cameraAccessDenied
    }
    if requiresMicrophoneAccess, await AVAudioApplication.requestRecordPermission() == false {
      throw WorkspaceV4RecordingSessionError.microphoneAccessDenied
    }
  }

  private func requestVideoAccess() async -> Bool {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      true
    case .notDetermined:
      await withCheckedContinuation { continuation in
        AVCaptureDevice.requestAccess(for: .video) { continuation.resume(returning: $0) }
      }
    case .denied, .restricted:
      false
    @unknown default:
      false
    }
  }
}
