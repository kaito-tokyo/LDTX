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
  @discardableResult
  func installRecordingSubscriptions(
    service: any SessionRecordServicing,
    landscapeHub: ProgramOutputMediaHub,
    portraitHub: ProgramOutputMediaHub,
    recordsLandscape: Bool,
    recordsPortrait: Bool
  ) -> [ProgramOutputMediaHub.Subscription] {
    recordingLandscapeHub = landscapeHub
    recordingPortraitHub = portraitHub
    let core = recordMediaCore
    let operationID = outputAttemptID
    if recordsLandscape {
      landscapeSubscription = landscapeHub.subscribe(
        mainVideo: { core.enqueueVideo($0, operationID: operationID) },
        mainAudioMix: core.enqueueMainAudio,
        failureHandler: { [weak self] error in Task { @MainActor in await self?.fail(error) } })
    }
    if recordsPortrait {
      portraitSubscription = portraitHub.subscribe(
        mainVideo: { core.enqueuePortraitVideo($0, operationID: operationID) },
        mainAudioMix: core.enqueuePortraitAudio,
        failureHandler: { [weak self] error in Task { @MainActor in await self?.fail(error) } })
    }
    return [landscapeSubscription, portraitSubscription].compactMap { $0 }
  }

  func installYouTubeRTMPSSubscriptions(
    _ service: RTMPSWorkspaceService,
    landscapeHub: ProgramOutputMediaHub,
    portraitHub: ProgramOutputMediaHub
  ) {
    guard let output = sessionOutputSettings else { return }
    switch output.youtubeSettings?.ingestMode ?? .unspecified {
    case .unspecified, .landscapeRtmps:
      youtubeLandscapeSubscription = landscapeHub.subscribe(
        mainVideo: service.appendLandscapeVideo,
        mainAudioMix: service.appendLandscapeAudioMix,
        failureHandler: service.failMediaDelivery)
    case .portraitRtmps:
      youtubePortraitSubscription = portraitHub.subscribe(
        mainVideo: service.appendPortraitVideo,
        mainAudioMix: service.appendPortraitAudioMix,
        failureHandler: service.failMediaDelivery)
    case .dualRtmps:
      youtubeLandscapeSubscription = landscapeHub.subscribe(
        mainVideo: service.appendLandscapeVideo,
        mainAudioMix: service.appendLandscapeAudioMix,
        failureHandler: service.failMediaDelivery)
      youtubePortraitSubscription = portraitHub.subscribe(
        mainVideo: service.appendPortraitVideo,
        mainAudioMix: service.appendPortraitAudioMix,
        failureHandler: service.failMediaDelivery)
    default:
      break
    }
  }

  func start(_ session: ActiveDualProgramOutputSession) async throws {
    try await withCheckedThrowingContinuation { continuation in
      session.start(
        programPreferences: landscapePreferences,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey(),
        eventHandler: { _ in },
        failureHandler: { [weak self] error in Task { @MainActor in await self?.fail(error) } },
        completionHandler: { continuation.resume(with: $0) })
    }
  }

  func stop(_ session: ActiveDualProgramOutputSession) async {
    await withCheckedContinuation { continuation in
      session.stop { continuation.resume() }
    }
  }

  func unsubscribeAndDrain() async {
    if let recordingLandscapeHub, let landscapeSubscription {
      _ = await recordingLandscapeHub.unsubscribeAndDrain(landscapeSubscription)
    }
    if let recordingPortraitHub, let portraitSubscription {
      _ = await recordingPortraitHub.unsubscribeAndDrain(portraitSubscription)
    }
    if let landscapeHub, let youtubeLandscapeSubscription {
      _ = await landscapeHub.unsubscribeAndDrain(youtubeLandscapeSubscription)
    }
    if let portraitHub, let youtubePortraitSubscription {
      _ = await portraitHub.unsubscribeAndDrain(youtubePortraitSubscription)
    }
    if let twitchHub, let twitchSubscription {
      _ = await twitchHub.unsubscribeAndDrain(twitchSubscription)
    }
    for (hub, subscription) in twitchMultitrackSubscriptions {
      _ = await hub.unsubscribeAndDrain(subscription)
    }
    let subscriptions = inputAudioSubscriptions
    inputAudioSubscriptions = []
    for subscription in subscriptions {
      await withCheckedContinuation { continuation in
        windowRuntime.captureSessionCoordinator.unsubscribeAudio(subscription) {
          continuation.resume()
        }
      }
    }
  }

  func installInputAudioSubscriptions(
    service: any SessionRecordServicing,
    tracks: [SessionRecordAudioTrack]
  ) async throws {
    let core = recordMediaCore
    for track in tracks {
      guard state == .starting else { return }
      try await withCheckedThrowingContinuation { continuation in
        let subscription = windowRuntime.captureSessionCoordinator.subscribeAudio(
          deviceID: track.deviceID,
          failureHandler: { [weak self] failure in
            Task { @MainActor in await self?.fail(failure) }
          },
          sampleHandler: { sampleBuffer in
            guard let callback = core.beginInputAudioCallback() else { return }
            core.enqueueInputAudio(sampleBuffer, trackID: track.trackID, callback: callback)
          },
          completionHandler: { result in
            continuation.resume(with: result)
          }
        )
        inputAudioSubscriptions.append(subscription)
      }
      guard state == .starting else { return }
    }
  }
}

extension ProgramOutputMediaHub {
  /// Awaits ``unsubscribe(_:drained:)``; the runtime package offers only the callback.
  func unsubscribeAndDrain(
    _ subscription: Subscription
  ) async -> Result<Void, ProgramOutputMediaChannelError> {
    await withCheckedContinuation { continuation in
      unsubscribe(subscription) { continuation.resume(returning: $0) }
    }
  }
}
