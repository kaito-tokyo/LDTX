// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCorelibs
import LDTXMP4
import OSLog

private let programOutputLogger = Logger(
  subsystem: "tokyo.kaito.ldtx", category: "program-output")

private func dispatchToProgramOutputMainActor(
  _ operation: @escaping @MainActor @Sendable () -> Void
) {
  DispatchQueue.main.async { MainActor.assumeIsolated { operation() } }
}

public enum ActiveProgramOutputSessionError: Error, LocalizedError {
  case sessionAlreadyUsed
  case missingProgramConfiguration
  case emptyAudioMix
  case invalidVideoRendition(ProgramOutputVideoRendition)
  case noVideoEncoding
  /// The Canvas encoder created at start is gone when output begins, which is a bug.
  case mainVideoEncoderMissing

  public var errorDescription: String? {
    switch self {
    case .sessionAlreadyUsed:
      "An output session can only be started once. Create a new session for each output."
    case .missingProgramConfiguration:
      "An output session requires a configured Program."
    case .emptyAudioMix:
      "An output session requires at least one Audio Mix channel."
    case .invalidVideoRendition(let rendition):
      "The video rendition \(rendition.width)x\(rendition.height) at \(rendition.frameRate) fps "
        + "with a \(rendition.keyFrameIntervalSeconds)-second key frame interval does not fit "
        + "the Canvas and the Workspace clock."
    case .noVideoEncoding:
      "An output session requires the Canvas encoding or at least one additional encoding."
    case .mainVideoEncoderMissing:
      "The output session lost its Canvas video encoder before output began."
    }
  }
}

/// A rendition of a Canvas at an exact size, frame rate, bit rate and profile.
///
/// VideoToolbox scales the Canvas frame down to the rendition size. A rendition whose frame
/// rate divides the Canvas frame rate encodes every n-th Workspace clock tick. Its IDR frames
/// fall on the Workspace clock's key frame ticks, so renditions of every Canvas of a Workspace
/// have IDR frames at the same presentation times.
public struct ProgramOutputVideoRendition: Equatable, Sendable {
  public let width: Int
  public let height: Int
  public let frameRate: Int
  public let videoBitRate: Int
  public let profile: H264VideoEncoderProfile
  public let keyFrameIntervalSeconds: Int

  public init(
    width: Int,
    height: Int,
    frameRate: Int,
    videoBitRate: Int,
    profile: H264VideoEncoderProfile,
    keyFrameIntervalSeconds: Int
  ) {
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.videoBitRate = videoBitRate
    self.profile = profile
    self.keyFrameIntervalSeconds = keyFrameIntervalSeconds
  }

  /// How many Canvas frames one rendition frame spans, or `nil` when the rendition does not
  /// fit a Canvas of the given size and frame rate, or a clock with the given key frame
  /// interval.
  func frameRateDivisor(
    canvasWidth: Int, canvasHeight: Int, canvasFrameRate: Int, clockKeyFrameIntervalSeconds: Int?
  ) -> Int? {
    guard width > 0, height > 0, frameRate > 0, videoBitRate > 0, keyFrameIntervalSeconds > 0,
      width <= canvasWidth, height <= canvasHeight,
      canvasFrameRate.isMultiple(of: frameRate),
      clockKeyFrameIntervalSeconds.map({ $0 == keyFrameIntervalSeconds }) ?? true
    else { return nil }
    return canvasFrameRate / frameRate
  }
}

/// An additional H.264 encoding of a Canvas for an output whose service needs its own video.
///
/// Without a rendition, the encoding consumes the same frames and presentation times as the
/// Canvas's main encoder, at the lower of `maximumVideoBitRate` and the Canvas bit rate. With a
/// rendition, it encodes the rendition (see `ProgramOutputVideoRendition`). Either way it
/// publishes its video together with the Canvas's `main-audio-mix` to its own `mediaHub`.
public struct ProgramOutputAdditionalVideoEncoding {
  public let mediaHub: ProgramOutputMediaHub
  public let maximumVideoBitRate: Int
  public let rendition: ProgramOutputVideoRendition?

  public init(mediaHub: ProgramOutputMediaHub, maximumVideoBitRate: Int) {
    precondition(maximumVideoBitRate > 0)
    self.mediaHub = mediaHub
    self.maximumVideoBitRate = maximumVideoBitRate
    rendition = nil
  }

  public init(mediaHub: ProgramOutputMediaHub, rendition: ProgramOutputVideoRendition) {
    self.mediaHub = mediaHub
    maximumVideoBitRate = rendition.videoBitRate
    self.rendition = rendition
  }
}

/// The one UI-facing Session. It owns only the production of `main-video` and
/// `main-audio-mix`; Workspace connects those products to independent services
/// through the injected media hub.
@MainActor
public final class ActiveProgramOutputSession {
  private enum LifecycleState { case idle, starting, running, stopping, stopped }

  public let id: UUID
  /// The Runtime currently attached to this fixed output pipeline.
  private var currentProgramRuntime: ProgramRuntime
  private let mediaHub: ProgramOutputMediaHub
  private let additionalVideoEncodings: [ProgramOutputAdditionalVideoEncoding]
  /// Whether the Canvas's own encoding runs and feeds `mediaHub`'s main video. Without it the
  /// hub carries only the audio mix, and only the additional encodings encode video: a Canvas
  /// that runs only for Twitch Enhanced Broadcasting renditions would otherwise spend a whole
  /// hardware encode on video nobody reads.
  private let encodesMainVideo: Bool
  private let audioMixer: any ProgramMainAudioMixing
  /// Mixes the same sources with the VOD membership for the Twitch VOD track; `nil` when this
  /// Canvas does not carry it.
  private let vodAudioMixer: (any ProgramMainAudioMixing)?
  private var vodAudioSampleHandlerID: UUID?
  private var latestVODPreferences = ProgramPreferences()
  private var lifecycleState: LifecycleState = .idle
  private var frameSubscription: ProgramFrameSubscription?
  private let frameDeliveryExecutor = ProgramFrameDeliveryExecutor(
    label: "tokyo.kaito.ldtx.ProgramOutput.frame-consumer")
  private var audioOutputSampleHandlerID: UUID?
  private var videoEncoder: H264VideoEncoder?
  private var additionalVideoEncoders: [ProgramOutputVideoEncoderTarget] = []
  private var videoFrameSink: ProgramOutputVideoFrameSink?
  private var pendingStartCompletionHandler:
    (@MainActor @Sendable (Result<Void, any Error>) -> Void)?
  private var shutdownCompletionHandlers: [@MainActor @Sendable () -> Void] = []
  private var activeFailureHandler: (@MainActor (Error) -> Void)?
  private var audioChannels: [ProgramAudioChannel] = []
  private var latestProgramPreferences = ProgramPreferences()
  private let runtimeFrameGate = ProgramOutputRuntimeFrameGate()
  private let programRuntimeTransitionStateHandler: @MainActor @Sendable (Bool) -> Void
  private var isProgramRuntimeTransitioning = false

  public init(
    id: UUID = UUID(),
    currentProgramRuntime: ProgramRuntime,
    mediaHub: ProgramOutputMediaHub,
    additionalVideoEncodings: [ProgramOutputAdditionalVideoEncoding] = [],
    encodesMainVideo: Bool = true,
    producesVODAudioMix: Bool = false,
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    programRuntimeTransitionStateHandler: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }
  ) {
    self.id = id
    self.currentProgramRuntime = currentProgramRuntime
    self.mediaHub = mediaHub
    self.additionalVideoEncodings = additionalVideoEncodings
    self.encodesMainVideo = encodesMainVideo
    audioMixer = ProgramMainAudioMixer(captureSessionCoordinator: captureSessionCoordinator)
    vodAudioMixer =
      producesVODAudioMix
      ? ProgramMainAudioMixer(captureSessionCoordinator: captureSessionCoordinator) : nil
    self.programRuntimeTransitionStateHandler = programRuntimeTransitionStateHandler
  }

  init(
    id: UUID = UUID(),
    currentProgramRuntime: ProgramRuntime,
    mediaHub: ProgramOutputMediaHub,
    additionalVideoEncodings: [ProgramOutputAdditionalVideoEncoding] = [],
    encodesMainVideo: Bool = true,
    audioMixer: any ProgramMainAudioMixing,
    vodAudioMixer: (any ProgramMainAudioMixing)? = nil,
    programRuntimeTransitionStateHandler: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }
  ) {
    self.id = id
    self.currentProgramRuntime = currentProgramRuntime
    self.mediaHub = mediaHub
    self.additionalVideoEncodings = additionalVideoEncodings
    self.encodesMainVideo = encodesMainVideo
    self.audioMixer = audioMixer
    self.vodAudioMixer = vodAudioMixer
    self.programRuntimeTransitionStateHandler = programRuntimeTransitionStateHandler
  }

  public var isRunning: Bool { lifecycleState == .running }

  /// Whether the Canvas's own encoder exists; false when `encodesMainVideo` was false.
  var hasMainVideoEncoder: Bool { videoEncoder != nil }

  var hasConfiguredAudioMix: Bool {
    currentProgramRuntime.programState.read { configuration in
      configuration != nil
    }
  }

  public func requestVideoKeyFrame() {
    videoEncoder?.requestKeyFrame()
    // Clock-aligned encoders key only on clock key frame ticks; an extra IDR on one Canvas
    // would break the alignment with the other Canvases.
    for target in additionalVideoEncoders where target.frameSelector == nil {
      target.encoder.requestKeyFrame()
    }
  }

  public func beginVideoFrameHold() {
    videoFrameSink?.beginHold()
  }

  public func endVideoFrameHold() {
    videoFrameSink?.endHold()
  }

  public func start(
    programPreferences: ProgramPreferences,
    audioDeviceIDsByInputKey: [String: String],
    eventHandler: @escaping @MainActor (String) -> Void,
    failureHandler: @escaping @MainActor (Error) -> Void,
    completionHandler: @escaping @MainActor @Sendable (Result<Void, any Error>) -> Void
  ) {
    prepare(
      programPreferences: programPreferences, audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
      eventHandler: eventHandler, failureHandler: failureHandler,
      whenReady: { Self.activate([$0], with: .success(())) }, completionHandler: completionHandler)
  }

  typealias Activation = @MainActor (Result<Void, any Error>) -> FrameStart?

  struct FrameStart {
    let session: ActiveProgramOutputSession
    let subscribe: @Sendable () -> ProgramFrameSubscription
    let eventHandler: @MainActor (String) -> Void
  }

  static func activate(_ callbacks: [Activation], with result: Result<Void, any Error>) {
    let starts = callbacks.compactMap { $0(result) }
    guard let first = starts.first else { return }
    let clock = first.session.currentProgramRuntime.clock
    let subscribe = starts.map(\.subscribe)
    let subscriptions: [ProgramFrameSubscription]
    if starts.allSatisfy({ $0.session.currentProgramRuntime.clock === clock }) {
      // Neither Canvas can admit the next tick until both mailboxes exist.
      subscriptions = clock.betweenTicks { subscribe.map { $0() } }
    } else {
      // Standalone runtimes may each have their own clock.
      subscriptions = starts.map {
        $0.session.currentProgramRuntime.clock.betweenTicks($0.subscribe)
      }
    }
    for (start, subscription) in zip(starts, subscriptions) {
      start.session.frameSubscription = subscription
      start.session.lifecycleState = .running
    }
    for start in starts {
      start.eventHandler("Output session started.")
      programOutputLogger.notice(
        "[session:\(start.session.id.uuidString, privacy: .public)] [event:output.started]"
      )
      start.session.completePendingStart(.success(()))
    }
  }

  /// A Workspace can wait for all enabled mixers before letting any Canvas send media.
  func prepare(
    programPreferences: ProgramPreferences,
    audioDeviceIDsByInputKey: [String: String],
    eventHandler: @escaping @MainActor (String) -> Void,
    failureHandler: @escaping @MainActor (Error) -> Void,
    whenReady: @escaping @MainActor (@escaping Activation) -> Void,
    completionHandler: @escaping @MainActor @Sendable (Result<Void, any Error>) -> Void
  ) {
    guard lifecycleState == .idle else {
      completionHandler(.failure(ActiveProgramOutputSessionError.sessionAlreadyUsed))
      return
    }
    guard let programConfiguration = currentProgramRuntime.programState.read({ $0 }) else {
      completionHandler(.failure(ActiveProgramOutputSessionError.missingProgramConfiguration))
      return
    }
    lifecycleState = .starting
    audioChannels = programConfiguration.audioChannels
    latestProgramPreferences = programPreferences
    pendingStartCompletionHandler = completionHandler
    activeFailureHandler = failureHandler
    let outputConfiguration = ProgramOutputEncodingConfiguration.make(
      configuration: programConfiguration
    )
    let hub = mediaHub
    do {
      guard encodesMainVideo || !additionalVideoEncodings.isEmpty else {
        throw ActiveProgramOutputSessionError.noVideoEncoding
      }
      if encodesMainVideo {
        videoEncoder = try H264VideoEncoder(
          configuration: H264VideoEncoderConfiguration(
            width: outputConfiguration.width,
            height: outputConfiguration.height,
            frameRate: outputConfiguration.frameRate,
            bitRate: outputConfiguration.videoBitRate,
            keyFrameIntervalSeconds: outputConfiguration.targetSegmentDurationSeconds,
            requiresHardwareAcceleration: true
          )
        ) { [weak self, hub] result in
          switch result {
          case .success(let sampleBuffer): hub.publishMainVideo(sampleBuffer)
          case .failure(let error):
            dispatchToProgramOutputMainActor { self?.handleOutputFailure(error) }
          }
        }
      }
      let clockKeyFrameIntervalSeconds = currentProgramRuntime.clock.currentConfiguration?
        .keyFrameIntervalSeconds
      additionalVideoEncoders = try additionalVideoEncodings.map { encoding in
        let additionalHub = encoding.mediaHub
        let outputHandler: H264VideoEncoder.OutputHandler = { [weak self, additionalHub] result in
          switch result {
          case .success(let sampleBuffer): additionalHub.publishMainVideo(sampleBuffer)
          case .failure(let error):
            dispatchToProgramOutputMainActor { self?.handleOutputFailure(error) }
          }
        }
        guard let rendition = encoding.rendition else {
          return ProgramOutputVideoEncoderTarget(
            encoder: try H264VideoEncoder(
              configuration: H264VideoEncoderConfiguration(
                width: outputConfiguration.width,
                height: outputConfiguration.height,
                frameRate: outputConfiguration.frameRate,
                bitRate: min(encoding.maximumVideoBitRate, outputConfiguration.videoBitRate),
                keyFrameIntervalSeconds: outputConfiguration.targetSegmentDurationSeconds,
                requiresHardwareAcceleration: true
              ),
              outputHandler: outputHandler),
            frameSelector: nil)
        }
        guard
          let divisor = rendition.frameRateDivisor(
            canvasWidth: outputConfiguration.width,
            canvasHeight: outputConfiguration.height,
            canvasFrameRate: outputConfiguration.frameRate,
            clockKeyFrameIntervalSeconds: clockKeyFrameIntervalSeconds)
        else {
          throw ActiveProgramOutputSessionError.invalidVideoRendition(rendition)
        }
        return ProgramOutputVideoEncoderTarget(
          encoder: try H264VideoEncoder(
            configuration: H264VideoEncoderConfiguration(
              width: rendition.width,
              height: rendition.height,
              frameRate: rendition.frameRate,
              bitRate: rendition.videoBitRate,
              keyFrameIntervalSeconds: rendition.keyFrameIntervalSeconds,
              requiresHardwareAcceleration: true,
              profile: rendition.profile,
              sourceWidth: outputConfiguration.width,
              sourceHeight: outputConfiguration.height
            ),
            outputHandler: outputHandler),
          frameSelector: ProgramOutputClockAlignedFrameSelector(frameRateDivisor: divisor))
      }
      startAudioMixer(audioDeviceIDsByInputKey: audioDeviceIDsByInputKey) { [weak self] in
        guard self?.lifecycleState == .starting else { return }
        whenReady { [weak self] result in
          switch result {
          case .success:
            return self?.prepareFrames(
              outputConfiguration: outputConfiguration, eventHandler: eventHandler)
          case .failure(let error):
            self?.failStart(error)
            return nil
          }
        }
      }
    } catch {
      failStart(error)
    }
  }

  private func startAudioMixer(
    audioDeviceIDsByInputKey: [String: String],
    completionHandler: @escaping @MainActor @Sendable () -> Void
  ) {
    audioMixer.start(
      audioChannels: audioChannels,
      inputAudioDeviceMappings: audioDeviceIDsByInputKey,
      programPreferences: latestProgramPreferences,
      failureHandler: { [weak self] error in
        dispatchToProgramOutputMainActor { self?.handleOutputFailure(error) }
      },
      completionHandler: { [weak self] in
        dispatchToProgramOutputMainActor {
          guard self?.lifecycleState == .starting else { return }
          self?.startVODAudioMixer(
            audioDeviceIDsByInputKey: audioDeviceIDsByInputKey, completionHandler: completionHandler
          )
        }
      })
  }

  /// Starts the VOD mixer with the current channels, or completes at once without one.
  private func startVODAudioMixer(
    audioDeviceIDsByInputKey: [String: String],
    completionHandler: @escaping @MainActor @Sendable () -> Void
  ) {
    guard let vodAudioMixer else {
      completionHandler()
      return
    }
    vodAudioMixer.start(
      audioChannels: audioChannels,
      inputAudioDeviceMappings: audioDeviceIDsByInputKey,
      programPreferences: latestVODPreferences,
      failureHandler: { [weak self] error in
        dispatchToProgramOutputMainActor { self?.handleOutputFailure(error) }
      },
      completionHandler: { dispatchToProgramOutputMainActor(completionHandler) })
  }

  private func prepareFrames(
    outputConfiguration: SegmentedMP4WriterConfiguration,
    eventHandler: @escaping @MainActor (String) -> Void
  ) -> FrameStart? {
    guard lifecycleState == .starting else { return nil }
    do {
      audioMixer.updateGains(
        audioChannels: audioChannels,
        programPreferences: latestProgramPreferences
      )
      vodAudioMixer?.updateGains(
        audioChannels: audioChannels, programPreferences: latestVODPreferences)
      let mainTargets = videoEncoder.map {
        [ProgramOutputVideoEncoderTarget(encoder: $0, frameSelector: nil)]
      }
      guard encodesMainVideo == (mainTargets != nil) else {
        throw ActiveProgramOutputSessionError.mainVideoEncoderMissing
      }
      let hubs = [mediaHub] + additionalVideoEncodings.map(\.mediaHub)
      audioOutputSampleHandlerID = audioMixer.addMainAudioMixHandler {
        [hubs] sampleBuffer in
        for hub in hubs { hub.publishMainAudioMix(sampleBuffer) }
      }
      vodAudioSampleHandlerID = vodAudioMixer?.addMainAudioMixHandler {
        [hubs] sampleBuffer in
        for hub in hubs { hub.publishVODAudioMix(sampleBuffer) }
      }
      let frameSink = ProgramOutputVideoFrameSink(
        targets: (mainTargets ?? []) + additionalVideoEncoders,
        audioMixers: [audioMixer] + (vodAudioMixer.map { [$0] } ?? []),
        frameRate: outputConfiguration.frameRate)
      videoFrameSink = frameSink
      let runtime = currentProgramRuntime
      runtimeFrameGate.begin(with: runtime)
      return FrameStart(
        session: self,
        subscribe: {
          // With no preview, attaching the first receiver starts the timer.
          runtime.beginOutput()
          return self.subscribe(to: runtime, sink: frameSink)
        },
        eventHandler: eventHandler
      )
    } catch {
      failStart(error)
      return nil
    }
  }

  public func stop(
    completionHandler: @escaping @MainActor @Sendable () -> Void = {}
  ) {
    if lifecycleState == .stopped {
      completionHandler()
      return
    }
    if lifecycleState == .idle {
      lifecycleState = .stopped
      completionHandler()
      return
    }
    shutdownCompletionHandlers.append(completionHandler)
    guard lifecycleState != .stopping else { return }
    let wasStarting = lifecycleState == .starting
    lifecycleState = .stopping
    completeProgramRuntimeTransition()
    mediaHub.publishOutputWillStop()
    for encoding in additionalVideoEncodings { encoding.mediaHub.publishOutputWillStop() }
    if wasStarting { completePendingStart(.failure(CancellationError())) }
    var subscriptionsToDrain: [ProgramFrameSubscription] = []
    if let frameSubscription {
      subscriptionsToDrain.append(frameSubscription)
    }
    if let previous = runtimeFrameGate.finish() {
      subscriptionsToDrain.append(previous.subscription)
      previous.runtime.endOutput()
    }
    currentProgramRuntime.endOutput()
    if let audioOutputSampleHandlerID {
      audioMixer.removeMainAudioMixHandler(id: audioOutputSampleHandlerID)
    }
    if let vodAudioSampleHandlerID {
      vodAudioMixer?.removeMainAudioMixHandler(id: vodAudioSampleHandlerID)
    }
    Self.cancel(subscriptionsToDrain[...]) { [weak self] in
      dispatchToProgramOutputMainActor { self?.finishMediaShutdownAfterFrameDrain() }
    }
  }

  /// Cancels each subscription in turn, then calls `drained` once none is delivering a frame.
  private nonisolated static func cancel(
    _ subscriptions: ArraySlice<ProgramFrameSubscription>,
    drained: @escaping @Sendable () -> Void
  ) {
    for subscription in subscriptions { subscription.cancel() }
    guard let first = subscriptions.first else {
      drained()
      return
    }
    let rest = subscriptions.dropFirst()
    first.cancel { cancel(rest, drained: drained) }
  }

  private func finishMediaShutdownAfterFrameDrain() {
    let encoders = (videoEncoder.map { [$0] } ?? []) + additionalVideoEncoders.map(\.encoder)
    let audioMixer = audioMixer
    let stopMain: @Sendable () -> Void = { [weak self] in
      audioMixer.stop {
        dispatchToProgramOutputMainActor {
          self?.finishEncoders(encoders[...])
        }
      }
    }
    if let vodAudioMixer {
      vodAudioMixer.stop(completionHandler: stopMain)
    } else {
      stopMain()
    }
  }

  /// Finishes the encoders one at a time, reporting each failure, then completes shutdown.
  private func finishEncoders(_ encoders: ArraySlice<H264VideoEncoder>) {
    guard let encoder = encoders.first else {
      completeShutdown()
      return
    }
    let failureHandler = activeFailureHandler
    encoder.finish { [weak self] result in
      dispatchToProgramOutputMainActor {
        if case .failure(let error) = result { failureHandler?(error) }
        self?.finishEncoders(encoders.dropFirst())
      }
    }
  }

  public func updateProgramPreferences(_ preferences: ProgramPreferences) {
    latestProgramPreferences = preferences
    guard lifecycleState == .running else { return }
    audioMixer.updateGains(
      audioChannels: audioChannels,
      programPreferences: preferences
    )
  }

  /// Records the VOD mix preferences: mute, gain and the VOD membership of each source.
  public func updateVODPreferences(_ preferences: ProgramPreferences) {
    latestVODPreferences = preferences
    guard lifecycleState == .running else { return }
    vodAudioMixer?.updateGains(audioChannels: audioChannels, programPreferences: preferences)
  }

  /// A rejected reconfiguration returns false and has no callback; accepted work owns its
  /// callback until the mixer reaches a terminal result.
  @discardableResult
  public func reconfigureAudio(
    programPreferences: ProgramPreferences,
    vodPreferences: ProgramPreferences? = nil,
    audioDeviceIDsByInputKey: [String: String],
    completionHandler: @escaping @MainActor @Sendable () -> Void = {}
  ) -> Bool {
    guard lifecycleState == .running,
      let configuration = currentProgramRuntime.programState.read({ $0 })
    else { return false }
    audioChannels = configuration.audioChannels
    latestProgramPreferences = programPreferences
    if let vodPreferences { latestVODPreferences = vodPreferences }
    startVODAudioMixer(audioDeviceIDsByInputKey: audioDeviceIDsByInputKey) {}
    audioMixer.start(
      audioChannels: audioChannels,
      inputAudioDeviceMappings: audioDeviceIDsByInputKey,
      programPreferences: programPreferences,
      failureHandler: { [weak self] error in
        dispatchToProgramOutputMainActor { self?.handleOutputFailure(error) }
      },
      completionHandler: { dispatchToProgramOutputMainActor(completionHandler) })
    return true
  }

  /// Reconnects this fixed output session to another already-configured
  /// Program pipeline. Both pipelines must use the Workspace output contract.
  @discardableResult
  public func switchProgramRuntime(to runtime: ProgramRuntime) -> Bool {
    guard lifecycleState == .running,
      !isProgramRuntimeTransitioning,
      let frameSubscription,
      let videoFrameSink
    else { return false }
    guard runtime !== currentProgramRuntime else { return true }
    let previousRuntime = currentProgramRuntime
    currentProgramRuntime = runtime
    isProgramRuntimeTransitioning = true
    programRuntimeTransitionStateHandler(true)
    runtime.beginOutput()
    runtimeFrameGate.beginHandoff(
      from: previousRuntime,
      subscription: frameSubscription,
      to: runtime
    )
    self.frameSubscription = subscribe(to: runtime, sink: videoFrameSink)
    return true
  }

  private nonisolated func subscribe(
    to runtime: ProgramRuntime, sink: ProgramOutputVideoFrameSink
  ) -> ProgramFrameSubscription {
    runtime.subscribeFrames(
      replayLatestFrame: false,
      policy: .everyFrame { [weak self] failure in
        dispatchToProgramOutputMainActor { self?.handleOutputFailure(failure) }
      },
      executor: frameDeliveryExecutor
    ) {
      [weak self, runtime, runtimeFrameGate] frame in
      let delivery = runtimeFrameGate.receive(frameFrom: runtime)
      if let previous = delivery.previousRuntime {
        previous.subscription.cancel()
        previous.runtime.endOutput()
      }
      if delivery.didActivatePendingRuntime {
        dispatchToProgramOutputMainActor { self?.completeProgramRuntimeTransition() }
      }
      guard delivery.shouldDeliver else { return }
      sink.consume(frame)
    }
  }

  private func completeProgramRuntimeTransition() {
    guard isProgramRuntimeTransitioning else { return }
    isProgramRuntimeTransitioning = false
    programRuntimeTransitionStateHandler(false)
  }

  private func handleOutputFailure(_ error: Error) {
    guard lifecycleState == .starting || lifecycleState == .running else {
      if lifecycleState == .stopping { activeFailureHandler?(error) }
      return
    }
    activeFailureHandler?(error)
    if lifecycleState == .starting { completePendingStart(.failure(error)) }
    stop()
  }

  private func failStart(_ error: Error) {
    guard lifecycleState == .starting else { return }
    let completion = pendingStartCompletionHandler
    pendingStartCompletionHandler = nil
    stop { completion?(.failure(error)) }
  }

  private func completePendingStart(_ result: Result<Void, any Error>) {
    let completion = pendingStartCompletionHandler
    pendingStartCompletionHandler = nil
    completion?(result)
  }

  private func completeShutdown() {
    lifecycleState = .stopped
    videoEncoder = nil
    additionalVideoEncoders = []
    videoFrameSink = nil
    frameSubscription = nil
    completeProgramRuntimeTransition()
    _ = runtimeFrameGate.finish()
    audioOutputSampleHandlerID = nil
    audioChannels = []
    programOutputLogger.notice(
      "[session:\(self.id.uuidString, privacy: .public)] [event:output.stopped]"
    )
    let handlers = shutdownCompletionHandlers
    shutdownCompletionHandlers.removeAll()
    for handler in handlers { handler() }
  }
}

// @unchecked Sendable: All mutable state (`activeRuntime`, `pendingPreviousRuntime`,
// `pendingRuntime`) is read and written only inside `lock`.
private final class ProgramOutputRuntimeFrameGate: @unchecked Sendable {
  struct PreviousRuntime {
    let runtime: ProgramRuntime
    let subscription: ProgramFrameSubscription
  }

  struct Delivery {
    let shouldDeliver: Bool
    let previousRuntime: PreviousRuntime?
    let didActivatePendingRuntime: Bool
  }

  private let lock = NSLock()
  private var activeRuntime: ProgramRuntime?
  private var pendingPreviousRuntime: PreviousRuntime?
  private var pendingRuntime: ProgramRuntime?

  func begin(with runtime: ProgramRuntime) {
    lock.withLock {
      activeRuntime = runtime
      pendingPreviousRuntime = nil
      pendingRuntime = nil
    }
  }

  func beginHandoff(
    from runtime: ProgramRuntime,
    subscription: ProgramFrameSubscription,
    to nextRuntime: ProgramRuntime
  ) {
    lock.withLock {
      precondition(pendingRuntime == nil, "Program Runtime handoff is already in progress.")
      activeRuntime = runtime
      pendingPreviousRuntime = PreviousRuntime(runtime: runtime, subscription: subscription)
      pendingRuntime = nextRuntime
    }
  }

  func receive(frameFrom runtime: ProgramRuntime) -> Delivery {
    lock.withLock {
      if runtime === activeRuntime {
        return Delivery(shouldDeliver: true, previousRuntime: nil, didActivatePendingRuntime: false)
      }
      guard runtime === pendingRuntime else {
        return Delivery(
          shouldDeliver: false, previousRuntime: nil, didActivatePendingRuntime: false)
      }
      activeRuntime = runtime
      pendingRuntime = nil
      let previousRuntime = pendingPreviousRuntime
      pendingPreviousRuntime = nil
      return Delivery(
        shouldDeliver: true,
        previousRuntime: previousRuntime,
        didActivatePendingRuntime: true
      )
    }
  }

  func finish() -> PreviousRuntime? {
    lock.withLock {
      let previousRuntime = pendingPreviousRuntime
      pendingPreviousRuntime = nil
      pendingRuntime = nil
      activeRuntime = nil
      return previousRuntime
    }
  }
}

/// An encoder fed by the frame sink. An encoder with a frame selector encodes the clock ticks
/// the selector picks and keys on the clock's key frame ticks; one without encodes every frame.
struct ProgramOutputVideoEncoderTarget {
  let encoder: H264VideoEncoder
  let frameSelector: ProgramOutputClockAlignedFrameSelector?
}

/// Picks the Program frames a clock-aligned encoder encodes and the ones it encodes as IDR
/// frames.
///
/// It starts encoding at a key frame tick, so every clock-aligned encoder of the Workspace
/// begins with an IDR frame at the same presentation time. With a frame rate divisor `n`, it
/// then encodes the ticks whose index is a multiple of `n`; key frame ticks are multiples of `n`
/// because `n` divides the Canvas frame rate. It forces an IDR frame on every key frame tick,
/// and on the first encoded tick of a key frame interval whose key frame tick never reached the
/// encoder, so a lost key frame tick still starts a GOP.
/// Frames without a clock tick are thinned by counting and keep the encoder's own key frames.
struct ProgramOutputClockAlignedFrameSelector: Equatable {
  struct Decision: Equatable {
    var encodes: Bool
    var forcesKeyFrame: Bool
  }

  let frameRateDivisor: Int64
  private var lastEncodedTick: WorkspaceProgramClockTick?
  private var untickedFrameCount: Int64 = 0

  init(frameRateDivisor: Int) {
    precondition(frameRateDivisor > 0)
    self.frameRateDivisor = Int64(frameRateDivisor)
  }

  mutating func select(_ tick: WorkspaceProgramClockTick?) -> Decision {
    guard let tick else {
      defer { untickedFrameCount &+= 1 }
      return Decision(
        encodes: untickedFrameCount.isMultiple(of: frameRateDivisor), forcesKeyFrame: false)
    }
    guard tick.index.isMultiple(of: frameRateDivisor) else {
      return Decision(encodes: false, forcesKeyFrame: false)
    }
    guard let lastEncodedTick, lastEncodedTick.timelineID == tick.timelineID else {
      // Start, or restart on a new timeline, only at a key frame tick.
      guard tick.isKeyFrameTick else { return Decision(encodes: false, forcesKeyFrame: false) }
      self.lastEncodedTick = tick
      return Decision(encodes: true, forcesKeyFrame: true)
    }
    guard tick.index > lastEncodedTick.index else {
      // A repeated or older tick, e.g. while the output switches Program runtimes.
      return Decision(encodes: false, forcesKeyFrame: false)
    }
    self.lastEncodedTick = tick
    return Decision(
      encodes: true,
      forcesKeyFrame: tick.isKeyFrameTick
        || tick.keyFrameIntervalIndex != lastEncodedTick.keyFrameIntervalIndex)
  }
}

// @unchecked Sendable: All mutable state (`timeline`, `frameSelectors`, `heldFrame`,
// `lastVideoPixelBuffer`, `holdCount`) is read and written only inside `stateLock`, and the
// pixel buffers it holds are never modified after being published; the remaining members are
// immutable `let`s.
private final class ProgramOutputVideoFrameSink: @unchecked Sendable {
  private let encoders: [H264VideoEncoder]
  private var frameSelectors: [ProgramOutputClockAlignedFrameSelector?]
  private let audioMixers: [any ProgramMainAudioMixing]
  private let stateLock = NSLock()
  private var timeline: ProgramOutputVideoTimeline
  private let heldFrame = ProgramOutputHeldVideoFrame()
  private var lastVideoPixelBuffer: CVPixelBuffer?
  private var holdCount = 0

  init(
    targets: [ProgramOutputVideoEncoderTarget],
    audioMixers: [any ProgramMainAudioMixing],
    frameRate: Int
  ) {
    encoders = targets.map(\.encoder)
    frameSelectors = targets.map(\.frameSelector)
    self.audioMixers = audioMixers
    timeline = ProgramOutputVideoTimeline(frameRate: frameRate)
  }

  func beginHold() {
    stateLock.withLock {
      holdCount += 1
      if holdCount == 1, let lastVideoPixelBuffer {
        heldFrame.update(from: lastVideoPixelBuffer)
      }
    }
  }

  func endHold() {
    stateLock.withLock {
      holdCount = max(holdCount - 1, 0)
      if holdCount == 0 {
        heldFrame.clear()
      }
    }
  }

  func consume(_ frame: ProgramFrame) {
    let (presentationTime, pixelBuffer, decisions) = stateLock.withLock {
      let presentationTime = timeline.presentationTime(
        sourcePresentationTime: frame.presentationTime,
        pipelineID: frame.videoPipelineID,
        frameID: frame.frameID,
        clockTick: frame.clockTick
      )
      let decisions = frameSelectors.indices.map { index in
        frameSelectors[index]?.select(frame.clockTick)
      }
      if holdCount > 0 {
        return (presentationTime, heldFrame.pixelBuffer ?? frame.pixelBuffer, decisions)
      }
      lastVideoPixelBuffer = frame.pixelBuffer
      return (presentationTime, frame.pixelBuffer, decisions)
    }
    for audioMixer in audioMixers { audioMixer.noteVideoPresentationTime(presentationTime) }
    for (encoder, decision) in zip(encoders, decisions) {
      if let decision, !decision.encodes { continue }
      encoder.encode(
        pixelBuffer: pixelBuffer,
        presentationTime: presentationTime,
        duration: .invalid,
        forceKeyFrame: decision?.forcesKeyFrame ?? false)
    }
  }
}

final class ProgramOutputHeldVideoFrame {
  private(set) var pixelBuffer: CVPixelBuffer?

  func clear() {
    pixelBuffer = nil
  }

  func update(from source: CVPixelBuffer) {
    guard let destination = destination(for: source) else { return }
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(destination, [])
    defer {
      CVPixelBufferUnlockBaseAddress(destination, [])
      CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }

    let planeCount = CVPixelBufferGetPlaneCount(source)
    if planeCount == 0 {
      copyRows(
        from: CVPixelBufferGetBaseAddress(source),
        sourceBytesPerRow: CVPixelBufferGetBytesPerRow(source),
        to: CVPixelBufferGetBaseAddress(destination),
        destinationBytesPerRow: CVPixelBufferGetBytesPerRow(destination),
        height: CVPixelBufferGetHeight(source)
      )
    } else {
      for planeIndex in 0..<planeCount {
        copyRows(
          from: CVPixelBufferGetBaseAddressOfPlane(source, planeIndex),
          sourceBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(source, planeIndex),
          to: CVPixelBufferGetBaseAddressOfPlane(destination, planeIndex),
          destinationBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(destination, planeIndex),
          height: CVPixelBufferGetHeightOfPlane(source, planeIndex)
        )
      }
    }
    CVBufferPropagateAttachments(source, destination)
  }

  private func destination(for source: CVPixelBuffer) -> CVPixelBuffer? {
    if let pixelBuffer,
      CVPixelBufferGetWidth(pixelBuffer) == CVPixelBufferGetWidth(source),
      CVPixelBufferGetHeight(pixelBuffer) == CVPixelBufferGetHeight(source),
      CVPixelBufferGetPixelFormatType(pixelBuffer) == CVPixelBufferGetPixelFormatType(source)
    {
      return pixelBuffer
    }
    var destination: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      CVPixelBufferGetWidth(source),
      CVPixelBufferGetHeight(source),
      CVPixelBufferGetPixelFormatType(source),
      [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
      &destination
    )
    guard status == kCVReturnSuccess else { return nil }
    pixelBuffer = destination
    return destination
  }

  private func copyRows(
    from source: UnsafeMutableRawPointer?,
    sourceBytesPerRow: Int,
    to destination: UnsafeMutableRawPointer?,
    destinationBytesPerRow: Int,
    height: Int
  ) {
    guard let source, let destination else { return }
    let bytesPerRow = min(sourceBytesPerRow, destinationBytesPerRow)
    for row in 0..<height {
      memcpy(
        destination.advanced(by: row * destinationBytesPerRow),
        source.advanced(by: row * sourceBytesPerRow),
        bytesPerRow
      )
    }
  }
}

struct ProgramOutputVideoTimeline {
  private let nominalFrameDuration: CMTime
  private var activePipelineID: UUID?
  private var sourceToOutputOffset: CMTime?
  private(set) var lastPresentationTime: CMTime?
  private var lastFrameID: UInt64?
  private var lastClockTick: WorkspaceProgramClockTick?

  init(frameRate: Int) {
    nominalFrameDuration = CMTime(value: 1, timescale: CMTimeScale(max(frameRate, 1)))
  }

  mutating func presentationTime(
    sourcePresentationTime: CMTime?,
    pipelineID: UUID,
    frameID: UInt64? = nil,
    clockTick: WorkspaceProgramClockTick? = nil,
    initialFallback: CMTime? = nil
  ) -> CMTime {
    if activePipelineID != pipelineID {
      activePipelineID = pipelineID
      sourceToOutputOffset = nil
      lastFrameID = nil
      lastClockTick = nil
    }
    defer {
      lastFrameID = frameID
      lastClockTick = clockTick
    }
    let resolved: CMTime
    if let sourcePresentationTime, sourcePresentationTime.isNumeric {
      if sourceToOutputOffset == nil {
        sourceToOutputOffset =
          lastPresentationTime.map {
            CMTimeSubtract(
              CMTimeAdd($0, nominalFrameDuration),
              sourcePresentationTime
            )
          } ?? .zero
      }
      let candidate = CMTimeAdd(sourcePresentationTime, sourceToOutputOffset ?? .zero)
      if let lastPresentationTime,
        CMTimeCompare(candidate, lastPresentationTime) <= 0
      {
        resolved = CMTimeAdd(lastPresentationTime, nominalFrameDuration)
      } else {
        resolved = candidate
      }
    } else if let lastPresentationTime {
      // Without a source time, advance by the frames elapsed since the last frame. Clock ticks
      // are counted on the Workspace clock, so every Canvas advances by the same amount.
      let frameCount: UInt64
      if let clockTick, let lastClockTick, clockTick.timelineID == lastClockTick.timelineID {
        frameCount =
          clockTick.index > lastClockTick.index ? UInt64(clockTick.index - lastClockTick.index) : 1
      } else {
        frameCount =
          frameID.flatMap { frameID in
            lastFrameID.map { frameID > $0 ? frameID - $0 : 1 }
          } ?? 1
      }
      resolved = CMTimeAdd(
        lastPresentationTime,
        CMTimeMultiply(nominalFrameDuration, multiplier: Int32(clamping: frameCount)))
    } else {
      resolved = initialFallback ?? CMClockGetTime(CMClockGetHostTimeClock())
    }
    lastPresentationTime = resolved
    return resolved
  }
}
