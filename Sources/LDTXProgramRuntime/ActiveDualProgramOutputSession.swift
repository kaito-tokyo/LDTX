// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCorelibs

/// Owns the fixed Landscape and Portrait output pipelines for one Workspace
/// output operation. Capture and the session clock are shared upstream; each
/// child owns an independent compositor subscription, audio mixer, H.264
/// encoder, AAC path, and media hub.
@MainActor
public final class ActiveDualProgramOutputSession {
  public enum Canvas: Sendable {
    case landscape
    case portrait
  }

  public let landscape: ActiveProgramOutputSession
  public let portrait: ActiveProgramOutputSession
  public let landscapeMediaHub: ProgramOutputMediaHub
  public let portraitMediaHub: ProgramOutputMediaHub

  private var portraitPreferences: ProgramPreferences
  private var portraitAudioDeviceIDsByInputKey: [String: String]
  private let runsLandscape: Bool
  private let runsPortrait: Bool
  private let vodAudioMixCanvas: Canvas?

  public init(
    landscapeRuntime: ProgramRuntime,
    portraitRuntime: ProgramRuntime,
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    landscapeMediaHub: ProgramOutputMediaHub = ProgramOutputMediaHub(),
    portraitMediaHub: ProgramOutputMediaHub = ProgramOutputMediaHub(),
    landscapeAdditionalVideoEncodings: [ProgramOutputAdditionalVideoEncoding] = [],
    portraitAdditionalVideoEncodings: [ProgramOutputAdditionalVideoEncoding] = [],
    portraitPreferences: ProgramPreferences = ProgramPreferences(),
    portraitAudioDeviceIDsByInputKey: [String: String] = [:],
    runsLandscape: Bool = true,
    runsPortrait: Bool = true,
    encodesLandscapeMainVideo: Bool = true,
    encodesPortraitMainVideo: Bool = true,
    vodAudioMixCanvas: Canvas? = nil,
    programRuntimeTransitionStateHandler: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }
  ) {
    self.landscapeMediaHub = landscapeMediaHub
    self.portraitMediaHub = portraitMediaHub
    self.portraitPreferences = portraitPreferences
    self.portraitAudioDeviceIDsByInputKey = portraitAudioDeviceIDsByInputKey
    self.runsLandscape = runsLandscape
    self.runsPortrait = runsPortrait
    self.vodAudioMixCanvas = vodAudioMixCanvas
    let transition = DualTransitionState(handler: programRuntimeTransitionStateHandler)
    landscape = ActiveProgramOutputSession(
      currentProgramRuntime: landscapeRuntime,
      mediaHub: landscapeMediaHub,
      additionalVideoEncodings: landscapeAdditionalVideoEncodings,
      encodesMainVideo: encodesLandscapeMainVideo,
      producesVODAudioMix: vodAudioMixCanvas == .landscape,
      captureSessionCoordinator: captureSessionCoordinator,
      programRuntimeTransitionStateHandler: { transition.setLandscape($0) }
    )
    portrait = ActiveProgramOutputSession(
      currentProgramRuntime: portraitRuntime,
      mediaHub: portraitMediaHub,
      additionalVideoEncodings: portraitAdditionalVideoEncodings,
      encodesMainVideo: encodesPortraitMainVideo,
      producesVODAudioMix: vodAudioMixCanvas == .portrait,
      captureSessionCoordinator: captureSessionCoordinator,
      programRuntimeTransitionStateHandler: { transition.setPortrait($0) }
    )
  }

  public var isRunning: Bool {
    (!runsLandscape || landscape.isRunning) && (!runsPortrait || portrait.isRunning)
  }

  public func configurePortrait(
    preferences: ProgramPreferences,
    audioDeviceIDsByInputKey: [String: String]
  ) {
    portraitPreferences = preferences
    portraitAudioDeviceIDsByInputKey = audioDeviceIDsByInputKey
    if isRunning {
      _ = portrait.reconfigureAudio(
        programPreferences: preferences,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey)
    }
  }

  public func start(
    programPreferences: ProgramPreferences,
    audioDeviceIDsByInputKey: [String: String],
    validateBeforeActivation: @escaping @MainActor () throws -> Void = {},
    eventHandler: @escaping @MainActor (String) -> Void,
    failureHandler: @escaping @MainActor (Error) -> Void,
    completionHandler: @escaping @MainActor @Sendable (Result<Void, any Error>) -> Void
  ) {
    guard !runsLandscape || landscape.hasConfiguredAudioMix,
      !runsPortrait || portrait.hasConfiguredAudioMix
    else {
      completionHandler(.failure(ActiveProgramOutputSessionError.emptyAudioMix))
      return
    }
    var landscapeResult: Result<Void, any Error>?
    var portraitResult: Result<Void, any Error>?
    var didComplete = false
    let required = (runsLandscape ? 1 : 0) + (runsPortrait ? 1 : 0)
    var waiting: [ActiveProgramOutputSession.Activation] = []
    var decision: Result<Void, any Error>?
    func resolve(_ result: Result<Void, any Error>) {
      guard decision == nil else { return }
      decision = result
      let callbacks = waiting
      waiting.removeAll()
      ActiveProgramOutputSession.activate(callbacks, with: result)
    }
    func whenReady(_ activate: @escaping ActiveProgramOutputSession.Activation) {
      if let decision {
        ActiveProgramOutputSession.activate([activate], with: decision)
        return
      }
      waiting.append(activate)
      // Validate once before installing the subscriptions on their shared clock.
      if waiting.count == required {
        resolve(Result { try validateBeforeActivation() })
      }
    }
    func completeIfReady() {
      // A failed or stopped child will never reach the activation point.
      if case .failure(let error) = landscapeResult { resolve(.failure(error)) }
      if case .failure(let error) = portraitResult { resolve(.failure(error)) }
      guard !didComplete, let landscapeResult, let portraitResult else { return }
      // A child can reject startup synchronously, before the final readiness check.
      didComplete = true
      switch (landscapeResult, portraitResult) {
      case (.success, .success): completionHandler(.success(()))
      case (.failure(let error), _), (_, .failure(let error)):
        completionHandler(.failure(error))
      }
    }
    if runsLandscape {
      landscape.prepare(
        programPreferences: programPreferences,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
        eventHandler: eventHandler,
        failureHandler: failureHandler,
        whenReady: whenReady,
        completionHandler: { result in
          landscapeResult = result
          completeIfReady()
        })
    } else {
      landscapeResult = .success(())
    }
    if runsPortrait {
      portrait.prepare(
        programPreferences: portraitPreferences,
        audioDeviceIDsByInputKey: portraitAudioDeviceIDsByInputKey,
        eventHandler: { _ in },
        failureHandler: failureHandler,
        whenReady: whenReady,
        completionHandler: { result in
          portraitResult = result
          completeIfReady()
        })
    } else {
      portraitResult = .success(())
    }
    completeIfReady()
  }

  public func stop(completionHandler: @escaping @MainActor @Sendable () -> Void = {}) {
    var remaining = (runsLandscape ? 1 : 0) + (runsPortrait ? 1 : 0)
    guard remaining > 0 else {
      completionHandler()
      return
    }
    func childStopped() {
      remaining -= 1
      if remaining == 0 { completionHandler() }
    }
    if runsLandscape { landscape.stop(completionHandler: childStopped) }
    if runsPortrait { portrait.stop(completionHandler: childStopped) }
  }

  public func requestVideoKeyFrame() {
    landscape.requestVideoKeyFrame()
    portrait.requestVideoKeyFrame()
  }

  public func beginVideoFrameHold() {
    landscape.beginVideoFrameHold()
    portrait.beginVideoFrameHold()
  }

  public func endVideoFrameHold() {
    landscape.endVideoFrameHold()
    portrait.endVideoFrameHold()
  }

  /// The VOD mix preferences, applied to the Canvas that produces the VOD mix.
  public func updateVODPreferences(_ preferences: ProgramPreferences) {
    switch vodAudioMixCanvas {
    case .landscape: landscape.updateVODPreferences(preferences)
    case .portrait: portrait.updateVODPreferences(preferences)
    case nil: break
    }
  }

  /// Reconfigures the audio of each running Canvas. A rejection returns false and has no
  /// callback; otherwise `completionHandler` runs once every Canvas has applied it.
  @discardableResult
  public func reconfigureAudio(
    landscapePreferences: ProgramPreferences, portraitPreferences: ProgramPreferences,
    vodPreferences: ProgramPreferences? = nil,
    audioDeviceIDsByInputKey: [String: String],
    completionHandler: @escaping @MainActor @Sendable () -> Void = {}
  ) -> Bool {
    self.portraitPreferences = portraitPreferences
    self.portraitAudioDeviceIDsByInputKey = audioDeviceIDsByInputKey
    let join = AudioReconfigurationJoin(completionHandler: completionHandler)
    let landscapeAccepted =
      !runsLandscape
      || landscape.reconfigureAudio(
        programPreferences: landscapePreferences,
        vodPreferences: vodAudioMixCanvas == .landscape ? vodPreferences : nil,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
        completionHandler: join.track())
    let portraitAccepted =
      !runsPortrait
      || portrait.reconfigureAudio(
        programPreferences: portraitPreferences,
        vodPreferences: vodAudioMixCanvas == .portrait ? vodPreferences : nil,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
        completionHandler: join.track())
    join.seal(accepted: landscapeAccepted && portraitAccepted)
    return landscapeAccepted && portraitAccepted
  }

  public func updateProgramPreferences(_ preferences: ProgramPreferences) {
    landscape.updateProgramPreferences(preferences)
  }

  public func updatePortraitProgramPreferences(_ preferences: ProgramPreferences) {
    portraitPreferences = preferences
    portrait.updateProgramPreferences(preferences)
  }

  @discardableResult
  public func switchProgramRuntimes(
    landscape landscapeRuntime: ProgramRuntime,
    portrait portraitRuntime: ProgramRuntime
  ) -> Bool {
    guard
      landscapeRuntime.programState.read({ $0 != nil }),
      portraitRuntime.programState.read({ $0 != nil })
    else { return false }
    let acceptedLandscape = landscape.switchProgramRuntime(to: landscapeRuntime)
    let acceptedPortrait = portrait.switchProgramRuntime(to: portraitRuntime)
    return acceptedLandscape && acceptedPortrait
  }
}

@MainActor
private final class DualTransitionState {
  private var landscape = false
  private var portrait = false
  private let handler: @MainActor @Sendable (Bool) -> Void

  init(handler: @escaping @MainActor @Sendable (Bool) -> Void) {
    self.handler = handler
  }

  func setLandscape(_ value: Bool) {
    landscape = value
    handler(landscape || portrait)
  }

  func setPortrait(_ value: Bool) {
    portrait = value
    handler(landscape || portrait)
  }
}

/// Calls its handler once every Canvas reconfiguration it tracks has finished.
@MainActor
private final class AudioReconfigurationJoin {
  private let completionHandler: @MainActor @Sendable () -> Void
  private var pending = 0
  private var isSealed = false
  private var isAccepted = true

  init(completionHandler: @escaping @MainActor @Sendable () -> Void) {
    self.completionHandler = completionHandler
  }

  func track() -> @MainActor @Sendable () -> Void {
    pending += 1
    return { [self] in
      pending -= 1
      finishIfDone()
    }
  }

  func seal(accepted: Bool) {
    isSealed = true
    isAccepted = accepted
    finishIfDone()
  }

  private func finishIfDone() {
    guard isSealed, isAccepted, pending == 0 else { return }
    isAccepted = false
    completionHandler()
  }
}
