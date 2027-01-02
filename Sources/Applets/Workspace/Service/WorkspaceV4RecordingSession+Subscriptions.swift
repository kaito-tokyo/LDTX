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

  func start(
    _ session: ActiveDualProgramOutputSession,
    validateBeforeActivation: @escaping @MainActor () throws -> Void
  ) async throws {
    try await withCheckedThrowingContinuation { continuation in
      session.start(
        programPreferences: landscapePreferences,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey(),
        validateBeforeActivation: validateBeforeActivation,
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
    for (hub, subscription) in youtubeSubscriptions {
      _ = await hub.unsubscribeAndDrain(subscription)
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

extension WorkspaceV4YouTubeRoute {
  /// Resolve the planned track before starting either publisher. A missing hub is a plan
  /// error because a shared route does not create a fallback Landscape encoder.
  func sharedHub(
    in output: WorkspaceV4RecordingSession.TwitchMultitrackOutput?
  ) throws -> ProgramOutputMediaHub? {
    guard let sharedLandscape else { return nil }
    guard let hub = output?.mediaHub(trackID: sharedLandscape.trackID) else {
      throw WorkspaceV4YouTubeOutputError.incompatibleLandscapeTrack
    }
    return hub
  }

  /// Keep every subscription paired with the exact hub that issued it, even across a
  /// reconnect or a recording cut. Neither service can change the other's sample buffers.
  func subscribe(
    _ service: RTMPSWorkspaceService,
    landscapeHub: ProgramOutputMediaHub, portraitHub: ProgramOutputMediaHub
  ) -> [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] {
    var result: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = []
    if landscape {
      let subscription = landscapeHub.subscribe(
        mainVideo: service.appendLandscapeVideo,
        mainAudioMix: service.appendLandscapeAudioMix,
        failureHandler: service.failMediaDelivery)
      result.append((landscapeHub, subscription))
    }
    if portrait {
      let subscription = portraitHub.subscribe(
        mainVideo: service.appendPortraitVideo,
        mainAudioMix: service.appendPortraitAudioMix,
        failureHandler: service.failMediaDelivery)
      result.append((portraitHub, subscription))
    }
    return result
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
