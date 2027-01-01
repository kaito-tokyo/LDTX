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
  struct EnhancedOutput {
    let twitch: TwitchEnhancedBroadcastingPlan
    let youtube: WorkspaceV4YouTubeRoute
  }

  /// Fetches and validates the Twitch Enhanced Broadcasting configuration, then shows the user
  /// what will be sent and recorded, with Twitch's warning if any. Cancelling ends the start
  /// without a failure.
  func prepareTwitchEnhancedBroadcasting(
    output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    resuming: Bool,
    mode: Ldtx_Workspace_V4_TwitchBroadcastMode,
    landscape: ProgramRuntimeConfiguration,
    portrait: ProgramRuntimeConfiguration,
    recordsLandscape: Bool,
    recordsPortrait: Bool
  ) async -> Result<EnhancedOutput, NSError> {
    let attemptID = outputAttemptID
    do {
      startStep = .twitchConfiguration
      let configuration: TwitchStreamKeyConfiguration
      do {
        configuration = try WorkspaceV4TwitchRTMPSDestinationResolver.configuration(
          configurations: try twitchStreamKeyConfigurationsProvider(),
          streamKeyID: localStateProvider().twitchStreamKeyID)
        _ = try configuration.destination()
      } catch {
        throw WorkspaceStreamingOutputError.twitch(tagging: error)
      }
      let canvases = WorkspaceV4TwitchEnhancedBroadcasting.canvases(
        mode: mode, landscape: Self.twitchCanvas(landscape),
        portrait: Self.twitchCanvas(portrait))
      let keyFrameIntervalSeconds =
        WorkspaceV4RenderGraph.clockConfiguration(definition: windowRuntime.workspace.definition)
        .keyFrameIntervalSeconds
      let plan: TwitchEnhancedBroadcastingPlan
      do {
        // The live audio is the Landscape mix, so a VOD track is worth sending only when some
        // source joins one of the two mixes but not the other.
        plan = try await twitchEnhancedBroadcasting.plan(
          settings: output.twitchSettings, streamKey: configuration.streamKey,
          canvases: canvases, keyFrameIntervalSeconds: keyFrameIntervalSeconds,
          vodTrackAudio: windowRuntime.preferences.audioMix(.vod, differsFrom: .landscape))
      } catch {
        throw WorkspaceStreamingOutputError.twitch(tagging: error)
      }
      let youtube = WorkspaceV4YouTubeRoute(output: output)
      guard state == .starting else {
        return await interruptedStartResult().map { EnhancedOutput(twitch: plan, youtube: youtube) }
      }
      // The plan's description lists config ID and track shapes only.
      twitchEventLogger.notice(
        "Enhanced Broadcasting attempt=\(attemptID, privacy: .public) plan=\(plan.description, privacy: .public)"
      )
      guard plan.videoTracks.allSatisfy({ $0.trackID <= Int(UInt8.max) }),
        plan.videoTracks.first?.trackID == 0
      else {
        throw WorkspaceStreamingOutputError.twitch(
          tagging: TwitchEnhancedBroadcastingPlanError.noVideoTracks)
      }
      let landscapeEncoding = ProgramOutputEncodingConfiguration.make(configuration: landscape)
      let portraitEncoding = ProgramOutputEncodingConfiguration.make(configuration: portrait)
      var route = try youtube.sharing(plan, canvas: landscapeEncoding)
      if mode.usesDualFormat {
        route = try route.sharingPortrait(plan, canvas: portraitEncoding)
      }
      let selected = EnhancedOutput(twitch: plan, youtube: route)
      let startPlan = WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: mode.usesDualFormat,
        recordsLandscape: recordsLandscape, recordsPortrait: recordsPortrait,
        landscapeEncoding: landscapeEncoding,
        portraitEncoding: portraitEncoding,
        youtube: selected.youtube)
      let proceeds = await confirmOutputStart?(startPlan) ?? false
      guard state == .starting else { return await interruptedStartResult().map { selected } }
      guard proceeds else {
        let reason = startPlan.warning == nil ? "cancelled" : "twitchWarning"
        Self.outputLogger.notice(
          "output start cancelled attempt=\(attemptID, privacy: .public) reason=\(reason, privacy: .public)"
        )
        sleepInhibitor.stop()
        startStep = nil
        state = resuming ? .paused : .idle
        return .failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
      }
      return .success(selected)
    } catch {
      sleepInhibitor.stop()
      recordFailure(error, phase: .output)
      startStep = nil
      let primary = outputFailures.primary ?? (error as NSError)
      state = .failed(primary.localizedDescription)
      return .failure(primary)
    }
  }

  /// One encoder and media hub per Enhanced Broadcasting track, and the service that sends them.
  struct TwitchMultitrackOutput {
    let service: TwitchMultitrackRTMPSService
    let tracks: [(trackID: UInt8, encoding: ProgramOutputAdditionalVideoEncoding, isPortrait: Bool)]
    /// The track whose hub supplies the audio: the first Landscape track.
    let audioTrackID: UInt8
    /// Whether Twitch planned a VOD audio track, which the audio track's hub also supplies.
    let sendsVODAudio: Bool

    init(plan: TwitchEnhancedBroadcastingPlan, service: TwitchMultitrackRTMPSService) {
      self.service = service
      tracks = plan.videoTracks.map { track in
        (
          trackID: UInt8(track.trackID),
          encoding: ProgramOutputAdditionalVideoEncoding(
            mediaHub: ProgramOutputMediaHub(),
            rendition: ProgramOutputVideoRendition(
              width: track.width, height: track.height, frameRate: track.frameRate,
              videoBitRate: track.bitRate, profile: track.profile == .main ? .main : .high,
              keyFrameIntervalSeconds: track.keyFrameIntervalSeconds)),
          isPortrait: track.canvasIndex == 1
        )
      }
      audioTrackID = tracks.first(where: { !$0.isPortrait })?.trackID ?? 0
      sendsVODAudio = plan.vodAudioTrack != nil
    }

    /// The Canvas that mixes the VOD audio: the Canvas of the audio track.
    var vodAudioMixCanvas: ActiveDualProgramOutputSession.Canvas? {
      guard sendsVODAudio, let track = tracks.first(where: { $0.trackID == audioTrackID }) else {
        return nil
      }
      return track.isPortrait ? .portrait : .landscape
    }

    var landscapeEncodings: [ProgramOutputAdditionalVideoEncoding] {
      tracks.filter { !$0.isPortrait }.map(\.encoding)
    }

    var portraitEncodings: [ProgramOutputAdditionalVideoEncoding] {
      tracks.filter(\.isPortrait).map(\.encoding)
    }

    func mediaHub(trackID: Int) -> ProgramOutputMediaHub? {
      tracks.first { Int($0.trackID) == trackID }?.encoding.mediaHub
    }

    func subscribe() -> [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] {
      let service = service
      var subscriptions: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = []
      for track in tracks {
        let trackID = track.trackID
        let carriesAudio = trackID == audioTrackID
        let hub = track.encoding.mediaHub
        let subscription = hub.subscribe(
          mainVideo: { @Sendable sampleBuffer in
            service.appendVideo(sampleBuffer, trackID: trackID)
          },
          mainAudioMix: { @Sendable sampleBuffer in
            if carriesAudio { service.appendAudioMix(sampleBuffer) }
          },
          vodAudioMix: carriesAudio && sendsVODAudio
            ? { @Sendable sampleBuffer in service.appendVODAudioMix(sampleBuffer) } : nil,
          failureHandler: { @Sendable error in service.failMediaDelivery(error) })
        subscriptions.append((hub, subscription))
      }
      return subscriptions
    }
  }

  func makeTwitchMultitrackOutput(
    plan: TwitchEnhancedBroadcastingPlan
  ) throws -> TwitchMultitrackOutput {
    let attemptID = outputAttemptID
    let service = try TwitchMultitrackRTMPSService(
      plan: plan,
      eventHandler: { [weak self] event in
        self?.reportStreamEvent(event, for: .twitch, attemptID: attemptID)
        // Event descriptions contain fixed phases, counts and media dimensions only.
        twitchEventLogger.notice(
          "RTMPS event attempt=\(attemptID, privacy: .public) canvas=multitrack event=\(event.logDescription, privacy: .public)"
        )
      },
      failureHandler: { [weak self] error in
        let tagged = WorkspaceStreamingOutputError.twitch(tagging: error)
        Task { @MainActor in await self?.fail(tagged) }
      })
    return TwitchMultitrackOutput(plan: plan, service: service)
  }

  static func summary(
    of plan: TwitchEnhancedBroadcastingPlan,
    settings: Ldtx_Workspace_V4_TwitchOutputSettings?,
    sendsVODAudio: Bool = true
  ) -> TwitchEnhancedBroadcastingSummary {
    TwitchEnhancedBroadcastingSummary(
      tracks: plan.videoTracks.map {
        .init(
          isPortrait: $0.canvasIndex == 1, width: $0.width, height: $0.height,
          frameRate: $0.frameRate, bitRate: $0.bitRate)
      },
      maximumVideoTracks: settings?.maximumVideoTracks.map(Int.init),
      maximumAggregateBitrateKbps: settings?.maximumAggregateBitrateKbps.map(Int.init),
      vodAudioBitRate: sendsVODAudio ? plan.vodAudioTrack?.bitRate : nil)
  }

  private static func twitchCanvas(_ configuration: ProgramRuntimeConfiguration)
    -> TwitchClientConfigurationCanvas
  {
    let encoding = ProgramOutputEncodingConfiguration.make(configuration: configuration)
    return TwitchClientConfigurationCanvas(
      width: encoding.width, height: encoding.height, frameRate: encoding.frameRate)
  }
}
