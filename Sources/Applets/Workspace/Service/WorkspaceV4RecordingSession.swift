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
import LDTXRecording
import LDTXTaskQueue
import LDTXTwitchEnhancedBroadcasting
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import LDTXYouTubeRTMPS
import OSLog
import Observation
import Synchronization

private enum WorkspaceV4RecordingSessionError: Error, LocalizedError {
  case microphoneAccessDenied

  var errorDescription: String? {
    "Microphone access was not granted."
  }
}

private let rtmpsEventLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "YouTubeRTMPS")
private let twitchEventLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "TwitchRTMPS")

private final class VisionArchiveFailure: Sendable {
  let error = Mutex<(any Error)?>(nil)
}

/// Owns recording and streaming for one Version 4 Workspace Output.
@MainActor
@Observable
public final class WorkspaceV4RecordingSession {
  public typealias State = WorkspaceRecordingState

  private let windowRuntime: WorkspaceWindowRuntime
  private let physicalDeviceIDsProvider: () -> [Int64: WorkspacePhysicalDeviceID]
  private let localStateProvider: () -> WorkspaceLocalState
  private let streamKeyConfigurationsProvider: () throws -> [YouTubeRTMPSStreamKeyConfiguration]
  private let twitchStreamKeyConfigurationsProvider: () throws -> [TwitchStreamKeyConfiguration]
  private let twitchEnhancedBroadcasting: WorkspaceV4TwitchEnhancedBroadcasting
  /// Shows what an Enhanced Broadcasting start will send and record, and asks the user to
  /// start or cancel; `nil` cancels such starts.
  @ObservationIgnored public var confirmOutputStart: (@MainActor (OutputStartPlan) async -> Bool)?
  private var activeSession: ActiveDualProgramOutputSession?
  private var recordService: (any SessionRecordServicing)?
  @ObservationIgnored private var recordMediaCore = WorkspaceRecordMediaCore()
  @ObservationIgnored private var makeReplacementRecording: (() throws -> SessionRecordService)?
  @ObservationIgnored private var preparingRecordingPackages: Set<URL> = []
  @ObservationIgnored private var preparingRecordingFailures: [URL: NSError] = [:]
  @ObservationIgnored private var cutBoundaryWaiter: CheckedContinuation<UUID?, Never>?
  @ObservationIgnored private var cutDrainWaiters: [CheckedContinuation<Void, Never>] = []
  public private(set) var isCutPending = false
  private var isCutRecoveryPending = false
  @ObservationIgnored private var cutRecoveryID = UUID()
  @ObservationIgnored private var cutWasCancelled = false
  @ObservationIgnored private var cutBarrier: WorkspaceRecordCutBarrier?
  private var recordingAudioReady = false
  private let cutBoundaryTimeout: Duration
  private let cutFinalizationTimeout: Duration
  public private(set) var latestRecordingBundleURL: URL?
  private var youtubeRTMPSService: YouTubeRTMPSWorkspaceService?
  private var twitchRTMPSService: YouTubeRTMPSWorkspaceService?
  private var twitchMultitrackService: TwitchMultitrackRTMPSService?
  /// The Canvas that mixes the Twitch VOD audio during output, or `nil` without a VOD track.
  private var vodAudioMixCanvas: ActiveDualProgramOutputSession.Canvas?
  private var twitchMultitrackSubscriptions:
    [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = []
  /// The Enhanced Broadcasting stream being sent, for display; `nil` when none runs.
  @ObservationIgnored public var twitchEnhancedBroadcastingDidChange:
    (@MainActor (TwitchEnhancedBroadcastingSummary?) -> Void)?
  private(set) var sessionOutputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4?
  private let visionArchiveQueue: DispatchQueue
  @ObservationIgnored private let visionArchiveFailure = VisionArchiveFailure()
  private var landscapeSubscription: ProgramOutputMediaHub.Subscription?
  private var portraitSubscription: ProgramOutputMediaHub.Subscription?
  private var landscapeHub: ProgramOutputMediaHub?
  private var portraitHub: ProgramOutputMediaHub?
  /// The hubs recording reads: each Canvas's own hub, or the hub of the Twitch track it reuses.
  private var recordingLandscapeHub: ProgramOutputMediaHub?
  private var recordingPortraitHub: ProgramOutputMediaHub?
  private var youtubeLandscapeSubscription: ProgramOutputMediaHub.Subscription?
  private var youtubePortraitSubscription: ProgramOutputMediaHub.Subscription?
  private var twitchSubscription: ProgramOutputMediaHub.Subscription?
  private var twitchHub: ProgramOutputMediaHub?
  private var inputAudioSubscriptions: [WorkspaceCaptureSessionCoordinator.AudioSubscription] = []
  @ObservationIgnored private var stoppingTask: Task<Result<Void, NSError>, Never>?
  @ObservationIgnored private(set) var outputFailures = WorkspaceOutputFailures()
  @ObservationIgnored private var outputAttemptID = UUID()
  @ObservationIgnored private var hasCompletedOutputCleanup = false
  private var cleanupPriorFailureMessage: String?
  @ObservationIgnored private var startStep: StartStep?
  private static let logger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceOutputCleanup")
  private static let outputLogger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceOutput")

  /// The startup operation in progress, logged with failures that interrupt it.
  private enum StartStep: String {
    case outputFolder, captureAccess, twitchConfiguration, youtubeDestination, twitchDestination
    case recordingPackage
    case inputAudio, outputSession, youtubePublishing, twitchPublishing
  }
  private let screenCaptureService: ScreenCaptureService
  @ObservationIgnored private var pendingScreenshotCount = 0
  @ObservationIgnored private var pendingPackageScreenshotCounts: [URL: Int] = [:]
  @ObservationIgnored private var packageScreenshotDrainWaiters:
    [URL: [CheckedContinuation<Void, Never>]] = [:]
  private let sleepInhibitor = OutputSleepInhibitor()
  @ObservationIgnored public var stateDidChange: (@MainActor (State) -> Void)?
  public var state: State {
    get { windowRuntime.recordingState }
    set {
      windowRuntime.setRecordingState(newValue)
      stateDidChange?(newValue)
    }
  }

  public init(
    windowRuntime: WorkspaceWindowRuntime,
    physicalDeviceIDs: @escaping () -> [Int64: WorkspacePhysicalDeviceID] = { [:] },
    localState: @escaping () -> WorkspaceLocalState = { .init() },
    screenCaptureService: ScreenCaptureService = ScreenCaptureService(),
    visionArchiveQueue: DispatchQueue = DispatchQueue(label: "tokyo.kaito.ldtx.v4-vision-archive"),
    cutBoundaryTimeout: Duration = .seconds(10),
    cutFinalizationTimeout: Duration = .seconds(30),
    streamKeyConfigurations: @escaping () throws -> [YouTubeRTMPSStreamKeyConfiguration] = { [] },
    twitchStreamKeyConfigurations: @escaping () throws -> [TwitchStreamKeyConfiguration] = { [] },
    twitchEnhancedBroadcasting: WorkspaceV4TwitchEnhancedBroadcasting = .init()
  ) {
    self.twitchEnhancedBroadcasting = twitchEnhancedBroadcasting
    self.screenCaptureService = screenCaptureService
    self.windowRuntime = windowRuntime
    self.physicalDeviceIDsProvider = physicalDeviceIDs
    self.localStateProvider = localState
    self.visionArchiveQueue = visionArchiveQueue
    self.cutBoundaryTimeout = cutBoundaryTimeout
    self.cutFinalizationTimeout = cutFinalizationTimeout
    self.streamKeyConfigurationsProvider = streamKeyConfigurations
    self.twitchStreamKeyConfigurationsProvider = twitchStreamKeyConfigurations
  }

  public var isRecording: Bool { state.isOutputActive }

  public func start() async { _ = await startWithResult() }

  public func startWithResult() async -> Result<Void, NSError> {
    guard state.canStart else {
      Self.outputLogger.notice("output start rejected reason=outputNotIdle")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Output is already active or transitioning."]))
    }
    outputFailures = WorkspaceOutputFailures()
    outputAttemptID = UUID()
    hasCompletedOutputCleanup = false
    startStep = nil
    if isFailed {
      clearSessionReferences()
      state = .idle
    }
    guard let selectedProgramInternalID = selectedProgramInternalID else {
      logStartRejected("programNotSelected")
      state = .failed("Select a Program before starting recording.")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Select a Program before starting recording."]))
    }
    let output = windowRuntime.workspace.outputSettings
    let recordsLandscape =
      (output.recordingEnabled == true) && (output.recordingSettings?.recordsLandscape == true)
    let recordsPortrait =
      (output.recordingEnabled == true) && (output.recordingSettings?.recordsPortrait == true)
    let streamsToTwitch = output.twitchEnabled == true
    let twitchCanvas = output.twitchSettings?.canvas ?? .unspecified
    let twitchMode = output.twitchSettings?.mode ?? .unspecified
    guard recordsLandscape || recordsPortrait || (output.youtubeEnabled == true) || streamsToTwitch
    else {
      logStartRejected("outputDisabled")
      state = .failed("Enable recording or streaming in Output settings.")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [
            NSLocalizedDescriptionKey: "Enable recording or streaming in Output settings."
          ]))
    }
    guard let landscapeRuntime = windowRuntime.landscapeRuntime,
      let portraitRuntime = windowRuntime.portraitRuntime
    else {
      logStartRejected("runtimeUnavailable")
      state = .failed("The selected Program runtime is unavailable.")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "The selected Program runtime is unavailable."]))
    }
    guard let landscapeConfiguration = landscapeRuntime.programState.read({ $0 }),
      let portraitConfiguration = portraitRuntime.programState.read({ $0 })
    else {
      logStartRejected("programNotRendered")
      state = .failed("The selected Program has not been rendered yet.")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "The selected Program has not been rendered yet."]))
    }

    sessionOutputSettings = output
    state = .starting
    sleepInhibitor.start()
    let baseDirectory = outputDirectory()
    let runsLandscape =
      recordsLandscape
      || ((output.youtubeEnabled == true)
        && (output.youtubeSettings?.ingestMode ?? .unspecified).usesLandscapeRTMPS)
      || (streamsToTwitch && (twitchMode.usesEnhancedBroadcasting || twitchCanvas.usesLandscape))
    let runsPortrait =
      recordsPortrait
      || ((output.youtubeEnabled == true)
        && (output.youtubeSettings?.ingestMode ?? .unspecified).usesPortraitRTMPS)
      || (streamsToTwitch
        && (twitchMode.usesEnhancedBroadcasting
          ? twitchMode.usesDualFormat : twitchCanvas.usesPortrait))
    Self.outputLogger.notice(
      "output start attempt=\(self.outputAttemptID, privacy: .public) recordsLandscape=\(recordsLandscape, privacy: .public) recordsPortrait=\(recordsPortrait, privacy: .public) youtube=\(output.youtubeEnabled == true, privacy: .public) ingestMode=\((output.youtubeSettings?.ingestMode ?? .unspecified).rawValue, privacy: .public) twitch=\(streamsToTwitch, privacy: .public) twitchCanvas=\(twitchCanvas.rawValue, privacy: .public) twitchMode=\(twitchMode.rawValue, privacy: .public) runsLandscape=\(runsLandscape, privacy: .public) runsPortrait=\(runsPortrait, privacy: .public)"
    )
    do {
      if recordsLandscape || recordsPortrait {
        startStep = .outputFolder
        try DefaultLocalOutputService(fileManager: .default).validateWritableBaseDirectory(
          baseDirectory)
      }
      startStep = .captureAccess
      try await requestRequiredCaptureAccess(
        configurations: [
          runsLandscape ? landscapeConfiguration : nil,
          runsPortrait ? portraitConfiguration : nil,
        ].compactMap { $0 }
      )
      guard state == .starting else { return await interruptedStartResult() }
    } catch {
      sleepInhibitor.stop()
      recordFailure(error, phase: .output)
      startStep = nil
      let primary = outputFailures.primary ?? (error as NSError)
      state = .failed(primary.localizedDescription)
      return .failure(primary)
    }

    var twitchPlan: TwitchEnhancedBroadcastingPlan?
    if streamsToTwitch, twitchMode.usesEnhancedBroadcasting {
      switch await prepareTwitchEnhancedBroadcasting(
        output: output, mode: twitchMode, landscape: landscapeConfiguration,
        portrait: portraitConfiguration, recordsLandscape: recordsLandscape,
        recordsPortrait: recordsPortrait)
      {
      case .success(let plan): twitchPlan = plan
      case .failure(let error): return .failure(error)
      }
    }

    let youtubeService: YouTubeRTMPSWorkspaceService?
    let twitchService: YouTubeRTMPSWorkspaceService?
    // The Canvases' H.264 settings, announced to RTMPS ingest in its metadata.
    let canvasEncodings = [
      YouTubeRTMPSCanvas.landscape: landscapeConfiguration, .portrait: portraitConfiguration,
    ].mapValues { configuration in
      let encoding = ProgramOutputEncodingConfiguration.make(configuration: configuration)
      return YouTubeRTMPSVideoEncodingMetadata(
        frameRate: Double(encoding.frameRate), bitRate: encoding.videoBitRate)
    }
    do {
      startStep = .youtubeDestination
      youtubeService =
        (output.youtubeEnabled == true)
        ? try makeYouTubeRTMPSService(for: output, canvasEncodings: canvasEncodings) : nil
      startStep = .twitchDestination
      twitchService =
        streamsToTwitch && twitchPlan == nil
        ? try makeTwitchRTMPSService(for: output, canvasEncodings: canvasEncodings) : nil
    } catch {
      sleepInhibitor.stop()
      recordFailure(error, phase: .output)
      startStep = nil
      let primary = outputFailures.primary ?? (error as NSError)
      state = .failed(primary.localizedDescription)
      return .failure(primary)
    }
    // A Canvas that Twitch already encodes at its own size and frame rate is recorded from
    // that track, which saves the Canvas's own hardware encode.
    let landscapeWriterConfiguration = ProgramOutputEncodingConfiguration.make(
      configuration: landscapeConfiguration)
    let portraitWriterConfiguration = ProgramOutputEncodingConfiguration.make(
      configuration: portraitConfiguration)
    let landscapeRecordingTrack =
      recordsLandscape
      ? WorkspaceV4RecordingTrackReuse.track(
        in: twitchPlan?.videoTracks ?? [], isPortrait: false, canvas: landscapeWriterConfiguration)
      : nil
    let portraitRecordingTrack =
      recordsPortrait
      ? WorkspaceV4RecordingTrackReuse.track(
        in: twitchPlan?.videoTracks ?? [], isPortrait: true, canvas: portraitWriterConfiguration)
      : nil
    let service: SessionRecordService?
    do {
      if recordsLandscape || recordsPortrait {
        startStep = .recordingPackage
        let tracks = inputAudioTracks
        let makeService = { [weak self] in
          try SessionRecordService.withUniqueRecordID { recordID in
            let packageURL = baseDirectory.appendingPathComponent(recordID, isDirectory: true)
              .appendingPathExtension(RecordingPackage.pathExtension)
            let service = try SessionRecordService(
              baseDirectory: baseDirectory,
              recordID: recordID,
              writerConfiguration: WorkspaceV4RecordingTrackReuse.writerConfiguration(
                landscapeWriterConfiguration, recordingFrom: landscapeRecordingTrack),
              portraitWriterConfiguration: WorkspaceV4RecordingTrackReuse.writerConfiguration(
                portraitWriterConfiguration, recordingFrom: portraitRecordingTrack),
              audioTracks: tracks,
              recordsLandscape: recordsLandscape,
              recordsPortrait: recordsPortrait,
              customFields: output.recordingSettings?.customFields ?? [:],
              firstVideoAccepted: { [weak self] url in
                guard let self, self.recordService?.packageDirectory == url else { return }
                latestRecordingBundleURL = url
              },
              failureHandler: { [weak self] error in
                self?.recordingServiceDidFail(error, packageURL: packageURL)
              })
            self?.preparingRecordingPackages.insert(packageURL)
            return service
          }
        }
        let recordService = try makeService()
        try recordService.start()
        prepareRecordingMedia(
          recordService, inputAudioTrackIDs: Set(tracks.map(\.trackID)),
          makeReplacement: makeService)
        adoptStartedRecordingService(recordService)
        service = recordService
      } else {
        service = nil
      }
    } catch {
      sleepInhibitor.stop()
      recordFailure(error, phase: .output)
      startStep = nil
      let primary = outputFailures.primary ?? (error as NSError)
      state = .failed(primary.localizedDescription)
      return .failure(primary)
    }

    let landscapeHub = ProgramOutputMediaHub()
    let portraitHub = ProgramOutputMediaHub()
    // Twitch limits the bit rate, so it gets its own encoding of its Canvas when the Canvas's
    // bit rate is higher; the encoding's hub carries that video with the Canvas's audio mix.
    let twitchCanvasBitRate =
      canvasEncodings[twitchCanvas.usesPortrait ? .portrait : .landscape]?.bitRate ?? 0
    let twitchEncoding =
      twitchService != nil
        && WorkspaceV4TwitchVideoEncoding.needsDedicatedEncoder(
          canvasVideoBitRate: twitchCanvasBitRate)
      ? ProgramOutputAdditionalVideoEncoding(
        mediaHub: ProgramOutputMediaHub(),
        maximumVideoBitRate: WorkspaceV4TwitchVideoEncoding.maximumVideoBitRate)
      : nil
    if twitchService != nil {
      Self.outputLogger.notice(
        "twitch encoding attempt=\(self.outputAttemptID, privacy: .public) canvasBitRate=\(twitchCanvasBitRate, privacy: .public) dedicated=\(twitchEncoding != nil, privacy: .public)"
      )
    }
    let twitchMultitrack = twitchPlan.map { makeTwitchMultitrackOutput(plan: $0) }
    // A Canvas's own encoding runs only when something reads its hub's video: recording,
    // YouTube, or Standard Twitch without a dedicated encoding. Enhanced Broadcasting reads only
    // its rendition encodings, and an unread Canvas encoding still costs a hardware encode.
    let youtubeIngestMode = output.youtubeSettings?.ingestMode ?? .unspecified
    let twitchReadsCanvasHub = twitchService != nil && twitchEncoding == nil
    let landscapeRecordingHub = landscapeRecordingTrack.flatMap {
      twitchMultitrack?.mediaHub(trackID: $0.trackID)
    }
    let portraitRecordingHub = portraitRecordingTrack.flatMap {
      twitchMultitrack?.mediaHub(trackID: $0.trackID)
    }
    let encodesLandscapeMainVideo =
      (recordsLandscape && landscapeRecordingHub == nil)
      || (youtubeService != nil && youtubeIngestMode.usesLandscapeRTMPS)
      || (twitchReadsCanvasHub && twitchCanvas.usesLandscape)
    let encodesPortraitMainVideo =
      (recordsPortrait && portraitRecordingHub == nil)
      || (youtubeService != nil && youtubeIngestMode.usesPortraitRTMPS)
      || (twitchReadsCanvasHub && twitchCanvas.usesPortrait)
    let landscapeAdditionalEncodings =
      (twitchCanvas.usesLandscape ? [twitchEncoding].compactMap { $0 } : [])
      + (twitchMultitrack?.landscapeEncodings ?? [])
    let portraitAdditionalEncodings =
      (twitchCanvas.usesPortrait ? [twitchEncoding].compactMap { $0 } : [])
      + (twitchMultitrack?.portraitEncodings ?? [])
    Self.outputLogger.notice(
      "output canvas encodings attempt=\(self.outputAttemptID, privacy: .public) landscape=\(encodesLandscapeMainVideo, privacy: .public) portrait=\(encodesPortraitMainVideo, privacy: .public) recordsLandscapeFromTrack=\(landscapeRecordingHub != nil, privacy: .public) recordsPortraitFromTrack=\(portraitRecordingHub != nil, privacy: .public)"
    )
    let outputSession = ActiveDualProgramOutputSession(
      landscapeRuntime: landscapeRuntime,
      portraitRuntime: portraitRuntime,
      captureSessionCoordinator: windowRuntime.captureSessionCoordinator,
      landscapeMediaHub: landscapeHub,
      portraitMediaHub: portraitHub,
      landscapeAdditionalVideoEncodings: landscapeAdditionalEncodings,
      portraitAdditionalVideoEncodings: portraitAdditionalEncodings,
      portraitPreferences: portraitPreferences(for: selectedProgramInternalID),
      portraitAudioDeviceIDsByInputKey: audioDeviceIDsByInputKey(),
      // A Canvas with no encoding at all has nothing to send, such as a Dual Format
      // configuration that gives the Portrait Canvas no track.
      runsLandscape: runsLandscape
        && (encodesLandscapeMainVideo || !landscapeAdditionalEncodings.isEmpty),
      runsPortrait: runsPortrait
        && (encodesPortraitMainVideo || !portraitAdditionalEncodings.isEmpty),
      encodesLandscapeMainVideo: encodesLandscapeMainVideo,
      encodesPortraitMainVideo: encodesPortraitMainVideo,
      vodAudioMixCanvas: twitchMultitrack?.vodAudioMixCanvas)
    vodAudioMixCanvas = twitchMultitrack?.vodAudioMixCanvas
    outputSession.updateVODPreferences(vodPreferences(for: selectedProgramInternalID))
    if let service {
      installRecordingSubscriptions(
        service: service, landscapeHub: landscapeRecordingHub ?? landscapeHub,
        portraitHub: portraitRecordingHub ?? portraitHub,
        recordsLandscape: recordsLandscape, recordsPortrait: recordsPortrait)
    }
    if let youtubeService {
      installYouTubeRTMPSSubscriptions(
        youtubeService, landscapeHub: landscapeHub, portraitHub: portraitHub)
      youtubeRTMPSService = youtubeService
    }
    if let twitchService {
      let hub = twitchEncoding?.mediaHub ?? (twitchCanvas.usesPortrait ? portraitHub : landscapeHub)
      let subscription = hub.subscribe(
        mainVideo: twitchCanvas.usesPortrait
          ? twitchService.appendPortraitVideo : twitchService.appendLandscapeVideo,
        mainAudioMix: twitchCanvas.usesPortrait
          ? twitchService.appendPortraitAudioMix : twitchService.appendLandscapeAudioMix,
        failureHandler: twitchService.failMediaDelivery)
      twitchHub = hub
      twitchSubscription = subscription
      twitchRTMPSService = twitchService
    }
    if let twitchMultitrack {
      twitchMultitrackSubscriptions = twitchMultitrack.subscribe()
      twitchMultitrackService = twitchMultitrack.service
    }
    activeSession = outputSession
    self.landscapeHub = landscapeHub
    self.portraitHub = portraitHub

    do {
      if let service {
        startStep = .inputAudio
        try await installInputAudioSubscriptions(service: service, tracks: inputAudioTracks)
      }
      startStep = .outputSession
      try await start(outputSession)
      if let youtubeRTMPSService {
        startStep = .youtubePublishing
        do { try await youtubeRTMPSService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.youtube(tagging: error)
        }
      }
      if let twitchRTMPSService {
        startStep = .twitchPublishing
        do { try await twitchRTMPSService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.twitch(tagging: error)
        }
      }
      if let twitchMultitrackService, let twitchPlan {
        startStep = .twitchPublishing
        do { try await twitchMultitrackService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.twitch(tagging: error)
        }
        twitchEnhancedBroadcastingDidChange?(
          Self.summary(
            of: twitchPlan, settings: output.twitchSettings,
            sendsVODAudio: twitchMultitrack?.vodAudioMixCanvas != nil))
      }
      guard state == .starting else { return await interruptedStartResult() }
      startStep = nil
      state = .recording
      Self.outputLogger.notice("output started attempt=\(self.outputAttemptID, privacy: .public)")
      return .success(())
    } catch {
      // A stop while waiting for publishing ends the wait with an error; that is an
      // interrupted start, not an output failure.
      guard state == .starting else { return await interruptedStartResult() }
      await fail(error)
      return .failure(outputFailures.primary ?? (error as NSError))
    }
  }

  private func logStartRejected(_ reason: String) {
    Self.outputLogger.notice(
      "output start rejected attempt=\(self.outputAttemptID, privacy: .public) reason=\(reason, privacy: .public)"
    )
  }

  /// Fetches and validates the Twitch Enhanced Broadcasting configuration, then shows the user
  /// what will be sent and recorded, with Twitch's warning if any. Cancelling ends the start
  /// without a failure.
  private func prepareTwitchEnhancedBroadcasting(
    output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    mode: Ldtx_Workspace_V4_TwitchBroadcastMode,
    landscape: ProgramRuntimeConfiguration,
    portrait: ProgramRuntimeConfiguration,
    recordsLandscape: Bool,
    recordsPortrait: Bool
  ) async -> Result<TwitchEnhancedBroadcastingPlan, NSError> {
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
      guard state == .starting else { return await interruptedStartResult().map { plan } }
      // The plan holds no stream key; its description lists config ID and track shapes only.
      twitchEventLogger.notice(
        "Enhanced Broadcasting attempt=\(attemptID, privacy: .public) plan=\(plan.description, privacy: .public)"
      )
      guard plan.videoTracks.allSatisfy({ $0.trackID <= Int(UInt8.max) }),
        plan.videoTracks.first?.trackID == 0
      else {
        throw WorkspaceStreamingOutputError.twitch(
          tagging: TwitchEnhancedBroadcastingPlanError.noVideoTracks)
      }
      let startPlan = WorkspaceV4OutputStartPlan.make(
        twitchPlan: plan, dualFormat: mode.usesDualFormat,
        recordsLandscape: recordsLandscape, recordsPortrait: recordsPortrait,
        landscapeEncoding: ProgramOutputEncodingConfiguration.make(configuration: landscape),
        portraitEncoding: ProgramOutputEncodingConfiguration.make(configuration: portrait))
      let proceeds = await confirmOutputStart?(startPlan) ?? false
      guard state == .starting else { return await interruptedStartResult().map { plan } }
      guard proceeds else {
        let reason = startPlan.warning == nil ? "cancelled" : "twitchWarning"
        Self.outputLogger.notice(
          "output start cancelled attempt=\(attemptID, privacy: .public) reason=\(reason, privacy: .public)"
        )
        sleepInhibitor.stop()
        startStep = nil
        state = .idle
        return .failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
      }
      return .success(plan)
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
  private struct TwitchMultitrackOutput {
    let service: TwitchMultitrackRTMPSService
    let tracks: [(trackID: UInt8, encoding: ProgramOutputAdditionalVideoEncoding, isPortrait: Bool)]
    /// The track whose hub supplies the audio: the first Landscape track.
    let audioTrackID: UInt8
    /// Whether Twitch planned a VOD audio track, which the audio track's hub also supplies.
    let sendsVODAudio: Bool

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

  private func makeTwitchMultitrackOutput(
    plan: TwitchEnhancedBroadcastingPlan
  ) -> TwitchMultitrackOutput {
    let attemptID = outputAttemptID
    // The plan was validated: track IDs fit in a byte and the URL and name form a destination.
    let destination = try! YouTubeRTMPSDestination(
      ingestionURL: plan.ingestURL, streamName: plan.streamName)
    let service = TwitchMultitrackRTMPSService(
      destination: destination,
      videoTracks: plan.videoTracks.map {
        TwitchMultitrackVideoTrack(
          trackID: UInt8($0.trackID), frameRate: $0.frameRate, bitRate: $0.bitRate)
      },
      audioBitRate: plan.audioBitRate,
      vodAudioTrack: plan.vodAudioTrack.map {
        // The plan validated the ID as 1...255.
        TwitchMultitrackVODAudioTrack(trackID: UInt8($0.trackID), bitRate: $0.bitRate)
      },
      eventHandler: { event in
        // Event descriptions contain fixed phases, counts and media dimensions only.
        twitchEventLogger.notice(
          "RTMPS event attempt=\(attemptID, privacy: .public) canvas=multitrack event=\(event.logDescription, privacy: .public)"
        )
      },
      failureHandler: { [weak self] error in
        let tagged = WorkspaceStreamingOutputError.twitch(tagging: error)
        Task { @MainActor in await self?.fail(tagged) }
      })
    let tracks = plan.videoTracks.map { track in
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
    return TwitchMultitrackOutput(
      service: service, tracks: tracks,
      audioTrackID: tracks.first(where: { !$0.isPortrait })?.trackID ?? 0,
      sendsVODAudio: plan.vodAudioTrack != nil)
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

  private func interruptedStartResult() async -> Result<Void, NSError> {
    Self.outputLogger.notice(
      "output start interrupted attempt=\(self.outputAttemptID, privacy: .public) step=\(self.startStep?.rawValue ?? "none", privacy: .public)"
    )
    startStep = nil
    _ = await stoppingTask?.value
    if let error = outputFailures.primary { return .failure(error) }
    let message = failureMessage ?? "Output startup did not complete."
    return .failure(
      NSError(
        domain: "WorkspaceOutput", code: 2,
        userInfo: [NSLocalizedDescriptionKey: message]))
  }

  func prepareRecordingMedia(
    _ service: any SessionRecordServicing,
    inputAudioTrackIDs: Set<String> = [],
    makeReplacement: @escaping () throws -> SessionRecordService
  ) {
    makeReplacementRecording = makeReplacement
    let core = WorkspaceRecordMediaCore()
    recordMediaCore = core
    recordingAudioReady = false
    isCutRecoveryPending = false
    core.install(service, inputAudioTrackIDs: inputAudioTrackIDs)
    core.setCallbacks(
      commitRequest: { [weak self] id in self?.completeCutBoundary(id) },
      eventHandler: { _ in },
      failureHandler: { [weak self] error in Task { @MainActor in await self?.fail(error) } },
      cutStateChanged: { [weak self] pending in
        if !pending { self?.completeCutBoundary(nil) }
      },
      audioFormatReadinessChanged: { [weak self, weak core] in
        guard let self, let core, self.recordMediaCore === core, let service = self.recordService
        else { return }
        self.recordingAudioReady = core.hasRequiredAudioFormatDescriptions(for: service)
      })
  }

  public var canCutRecording: Bool {
    // The first-video callback publishes this observable value when readiness changes.
    _ = latestRecordingBundleURL
    return state == .recording && !isCutPending && !isCutRecoveryPending
      && recordService?.hasAcceptedFirstVideo == true && recordingAudioReady
  }

  private func completeCutBoundary(_ id: UUID?) {
    guard id == nil || !isCutRecoveryPending else { return }
    let waiter = cutBoundaryWaiter
    cutBoundaryWaiter = nil
    waiter?.resume(returning: id)
  }

  /// Replace only the local package at a synchronized video boundary. Output
  /// capture, streaming, and input subscriptions remain active throughout.
  public func cutWithResult() async -> Result<Void, NSError> {
    guard canCutRecording, let previous = recordService, let makeReplacementRecording else {
      return .failure(
        NSError(
          domain: "WorkspaceRecordingCut", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Recording is not ready to cut."]))
    }
    isCutPending = true
    cutWasCancelled = false
    windowRuntime.visionArchivePackageURL = nil
    defer {
      if state == .recording, windowRuntime.visionArchivePackageURL == nil {
        windowRuntime.visionArchivePackageURL = recordService?.packageDirectory
      }
      cutBarrier?.cancel()
      cutBarrier = nil
      isCutPending = false
      let waiters = cutDrainWaiters
      cutDrainWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
    }
    let core = recordMediaCore
    let timeout = Task { @MainActor [weak self, cutBoundaryTimeout] in
      do { try await Task.sleep(for: cutBoundaryTimeout) } catch { return }
      guard !Task.isCancelled else { return }
      self?.cutBarrier?.cancel()
      self?.enqueueCutRollback(core)
      self?.completeCutBoundary(nil)
    }
    defer { timeout.cancel() }
    let boundaryID: UUID? = await withCheckedContinuation { continuation in
      cutBoundaryWaiter = continuation
      let hubs: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = [
        recordingLandscapeHub.flatMap { hub in landscapeSubscription.map { (hub, $0) } },
        recordingPortraitHub.flatMap { hub in portraitSubscription.map { (hub, $0) } },
      ].compactMap { $0 }
      guard !hubs.isEmpty else {
        completeCutBoundary(nil)
        return
      }
      let barrier = WorkspaceRecordCutBarrier(arrivalCount: hubs.count) {
        core.enqueueCutRequest(for: previous)
      }
      cutBarrier = barrier
      for (hub, subscription) in hubs {
        if !hub.enqueueControl(subscription, operation: barrier.arriveAndWait) {
          barrier.cancel()
          completeCutBoundary(nil)
          break
        }
      }
    }
    timeout.cancel()
    guard let boundaryID, state == .recording else {
      enqueueCutRollback(core)
      if cutWasCancelled { return .success(()) }
      return .failure(
        NSError(
          domain: "WorkspaceRecordingCut", code: 2,
          userInfo: [NSLocalizedDescriptionKey: "The recording cut could not establish a boundary."]
        ))
    }
    var replacement: SessionRecordService?
    do {
      let next = try makeReplacementRecording()
      replacement = next
      try next.start()
      let commit = try await withCheckedThrowingContinuation { continuation in
        core.enqueueCommit(
          boundaryID: boundaryID, operationID: outputAttemptID, replacement: next
        ) { continuation.resume(with: $0) }
      }
      guard commit != nil else {
        throw NSError(
          domain: "WorkspaceRecordingCut", code: 3,
          userInfo: [NSLocalizedDescriptionKey: "The recording cut was interrupted."])
      }
      adoptStartedRecordingService(next)
      let audioDeviceIDsByTrackID = Dictionary(
        uniqueKeysWithValues: inputAudioTracks.map { ($0.trackID, $0.deviceID) })
      let audioEngine = windowRuntime.captureSessionCoordinator.audioEngine
      let result = await finishPreviousRecordingAfterCut(previous) { [self] in
        // All accepted old-package work is fenced before asking its writer to finalize.
        await drainPackageScreenshots(for: previous)
        await withCheckedContinuation { continuation in
          visionArchiveQueue.async { continuation.resume() }
        }
        await core.waitForPendingOperations()
        guard
          await core.waitForAudioFences(
            for: previous,
            isInputTrackActive: { trackID in
              guard let deviceID = audioDeviceIDsByTrackID[trackID] else { return false }
              return audioEngine.hasActivePhysicalInput(uid: deviceID)
            })
        else { return }
        await withCheckedContinuation { continuation in
          let deferred = core.deferFinalizationUntilInputAudioCallbacksDrain(for: previous) {
            continuation.resume()
          }
          if !deferred { continuation.resume() }
        }
      }
      if case .failed(let error) = result {
        recordFailure(error, phase: .recordingFinalization)
        return cutWasCancelled ? .success(()) : .failure(error as NSError)
      }
      return .success(())
    } catch {
      enqueueCutRollback(core)
      if let replacement {
        if !(error is WorkspaceRecordingPreparationAbandoned) {
          _ = await finishPreviousRecordingAfterCut(replacement, cancelling: true)
        }
        preparingRecordingPackages.remove(replacement.packageDirectory)
        preparingRecordingFailures.removeValue(forKey: replacement.packageDirectory)
      }
      return cutWasCancelled ? .success(()) : .failure(error as NSError)
    }
  }

  /// Keep Cut admission closed until rollback has returned the boundary media.
  private func enqueueCutRollback(_ core: WorkspaceRecordMediaCore) {
    isCutRecoveryPending = true
    let id = UUID()
    cutRecoveryID = id
    core.enqueueRollbackPendingCut { [weak self, weak core] in
      guard let self, let core, self.recordMediaCore === core, self.cutRecoveryID == id else {
        return
      }
      self.isCutRecoveryPending = false
    }
  }

  func finishPreviousRecordingAfterCut(
    _ service: any SessionRecordServicing,
    cancelling: Bool = false,
    beforeFinalization: (@MainActor () async -> Void)? = nil
  ) async -> SessionRecordFinalizationResult {
    await withCheckedContinuation { continuation in
      let race = RecordFinalizationRace(continuation: continuation)
      var finalizationTask: Task<Void, Never>?
      let timeout = Task { @MainActor [cutFinalizationTimeout] in
        do { try await Task.sleep(for: cutFinalizationTimeout) } catch { return }
        guard !Task.isCancelled else { return }
        race.finish(.failed(ProgramOutputMediaChannelError.drainTimedOut))
        finalizationTask?.cancel()
        service.abandonAfterMediaDrainTimeout()
      }
      race.installTimeoutTask(timeout)
      finalizationTask = Task { @MainActor in
        await beforeFinalization?()
        guard !race.isFinished else { return }
        if cancelling {
          service.cancelBeforeFirstVideo { race.finish($0) }
          return
        }
        // Writer sealing can block synchronously, so keep it off MainActor and
        // within the same deadline as the finalization callback.
        DispatchQueue(label: "tokyo.kaito.ldtx.cut-finalization").async {
          service.sealInputAudio()
          Task { @MainActor in
            guard !race.isFinished else { return }
            service.finishAfterCut { race.finish($0) }
          }
        }
      }
    }
  }

  public func cancelPendingCut() {
    guard isCutPending else { return }
    cutWasCancelled = true
    cutBarrier?.cancel()
    enqueueCutRollback(recordMediaCore)
    completeCutBoundary(nil)
  }

  public func pause() async { _ = await pauseWithResult() }

  public func pauseWithResult() async -> Result<Void, NSError> {
    guard state == .recording else { return .success(()) }
    return await finishOutput(pausing: true)
  }

  public func stop() async { _ = await stopWithResult() }

  public func stopWithResult() async -> Result<Void, NSError> {
    if state == .paused {
      state = .idle
      return .success(())
    }
    let result = await finishOutput(pausing: false)
    // A stop that joined Pause must also leave the session idle.
    if state == .paused { state = .idle }
    return result
  }

  private func finishOutput(pausing: Bool) async -> Result<Void, NSError> {
    if let stoppingTask { return await stoppingTask.value }
    guard state == .starting || state == .recording || isFailed else { return .success(()) }
    // A previously reported failure must not make every later Workspace close fail.
    // The first cleanup already drained these resources and retained its diagnostics.
    if isFailed, hasCompletedOutputCleanup {
      return .success(())
    }
    return await beginFinishingOutput(pausing: pausing, priorFailure: nil).value
  }

  private func beginFinishingOutput(pausing: Bool, priorFailure: (any Error)?) -> Task<
    Result<Void, NSError>, Never
  > {
    // Lock out another request before the task reaches its first suspension.
    cleanupPriorFailureMessage = failureMessage
    if let priorFailure { recordFailure(priorFailure, phase: .output) }
    state = pausing ? .pausing : .stopping
    let task = Task { @MainActor in
      let result = await finishStopping(pausing: pausing)
      stoppingTask = nil
      return result
    }
    stoppingTask = task
    return task
  }

  private func finishStopping(pausing: Bool) async -> Result<Void, NSError> {
    cancelPendingCut()
    if isCutPending {
      await withCheckedContinuation { cutDrainWaiters.append($0) }
    }
    windowRuntime.visionArchivePackageURL = nil
    windowRuntime.visionArchiveHandler = nil
    windowRuntime.visionArchiveTimedHandler = nil
    windowRuntime.visionArchiveTimelineProvider = nil
    cleanupPhase("active-output", completed: false)
    if let activeSession { await stop(activeSession) }
    cleanupPhase("active-output", completed: true)
    cleanupPhase("subscriptions", completed: false)
    await unsubscribeAndDrain()
    recordMediaCore.enqueueRollbackPendingCut()
    if case .failure(let error) = await recordMediaCore.closeAndDrain() {
      recordFailure(error, phase: .output)
      recordService?.abandonAfterMediaDrainTimeout()
    }
    cleanupPhase("subscriptions", completed: true)
    // Disconnect the live streams before recording finalization, which can take
    // a while and has no bearing on what viewers receive. Finish both at once, so a
    // reconnecting YouTube does not keep Twitch live.
    let twitchService = twitchRTMPSService
    let twitchMultitrack = twitchMultitrackService
    async let twitchResult: Result<Void, any Error>? = twitchService?.finish()
    async let twitchMultitrackResult: Result<Void, any Error>? = twitchMultitrack?.finish()
    if let youtubeRTMPSService {
      await finishYouTubeOutput {
        await youtubeRTMPSService.finish().mapError {
          WorkspaceStreamingOutputError.youtube(tagging: $0)
        }
      }
    }
    let streamsToTwitch = twitchService != nil || twitchMultitrack != nil
    if streamsToTwitch { cleanupPhase("twitch", completed: false) }
    for result in [await twitchResult, await twitchMultitrackResult] {
      if case .failure(let error)? = result {
        recordFailure(
          WorkspaceStreamingOutputError.twitch(tagging: error), phase: .twitchFinalization)
      }
    }
    if streamsToTwitch { cleanupPhase("twitch", completed: true) }
    cleanupPhase("vision-archive", completed: false)
    await withCheckedContinuation { continuation in
      visionArchiveQueue.async { continuation.resume() }
    }
    if let error = visionArchiveFailure.error.withLock({ error in
      defer { error = nil }
      return error
    }) {
      recordFailure(error, phase: .visionArchive)
    }
    cleanupPhase("vision-archive", completed: true)
    cleanupPhase("package-screenshots", completed: false)
    if let recordService { await drainPackageScreenshots(for: recordService) }
    cleanupPhase("package-screenshots", completed: true)
    if let recordService {
      cleanupPhase("recording", completed: false)
      await finalize(recordService)
      cleanupPhase("recording", completed: true)
    }
    clearSessionReferences()
    sleepInhibitor.stop()
    hasCompletedOutputCleanup = true
    startStep = nil
    Self.outputLogger.notice(
      "output finished attempt=\(self.outputAttemptID, privacy: .public) pausing=\(pausing, privacy: .public) failed=\(self.outputFailures.primary != nil || self.cleanupPriorFailureMessage != nil, privacy: .public) secondaryCount=\(self.outputFailures.secondary.count, privacy: .public)"
    )
    state =
      (outputFailures.primary?.localizedDescription ?? cleanupPriorFailureMessage)
      .map(State.failed) ?? (pausing ? .paused : .idle)
    cleanupPriorFailureMessage = nil
    return outputFailures.primary.map { .failure($0) } ?? .success(())
  }

  public func reconfigureProgramOutput() throws {
    guard state == .recording, let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    guard
      activeSession.reconfigureAudio(
        landscapePreferences: preferences(
          windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
          mix: .landscape),
        portraitPreferences: portraitPreferences(for: programID),
        vodPreferences: vodPreferences(for: programID),
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey())
    else {
      let error = NSError(
        domain: "WorkspaceProgramSelection", code: 3,
        userInfo: [NSLocalizedDescriptionKey: "The selected Program audio could not be applied."])
      _ = beginFinishingOutput(pausing: false, priorFailure: error)
      throw error
    }
  }

  public func reconfigureProgramOutputAndWait() async throws {
    // Native media faults can already be draining the session. A Program
    // switch must join that cleanup even when there is no live mixer to update.
    _ = await stoppingTask?.value
    guard state == .recording, let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    do {
      let landscapePreferences = preferences(
        windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
        mix: .landscape)
      let portraitPreferences = portraitPreferences(for: programID)
      let vodPreferences = vodPreferences(for: programID)
      let audioDeviceIDsByInputKey = audioDeviceIDsByInputKey()
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let accepted = activeSession.reconfigureAudio(
          landscapePreferences: landscapePreferences, portraitPreferences: portraitPreferences,
          vodPreferences: vodPreferences, audioDeviceIDsByInputKey: audioDeviceIDsByInputKey,
          completionHandler: { continuation.resume(with: $0) })
        if !accepted {
          continuation.resume(
            throwing: ActiveProgramOutputSessionError.missingProgramConfiguration)
        }
      }
      _ = await stoppingTask?.value
      if case .failed(let message) = state {
        throw NSError(
          domain: "WorkspaceProgramSelection", code: 4,
          userInfo: [NSLocalizedDescriptionKey: message])
      }
    } catch {
      await fail(error)
      throw error
    }
  }

  public func updateMixPreferences() {
    guard let activeSession, let programID = selectedProgramInternalID else {
      return
    }
    activeSession.updateProgramPreferences(
      preferences(
        windowRuntime.preferences.landscapeProgramPreferences[programID] ?? .init(),
        mix: .landscape))
    activeSession.updatePortraitProgramPreferences(portraitPreferences(for: programID))
    activeSession.updateVODPreferences(vodPreferences(for: programID))
  }

  public func captureScreenshots() async throws -> [WorkspaceScreenshot] {
    var sources: [ScreenCaptureSource] = []
    if let frame = windowRuntime.landscapeRuntime?.latestFrame() {
      sources.append(
        ScreenCaptureSource(
          name: "Landscape", pixelBuffer: frame.pixelBuffer, programCanvas: .landscape))
    }
    if let frame = windowRuntime.portraitRuntime?.latestFrame() {
      sources.append(
        ScreenCaptureSource(
          name: "Portrait", pixelBuffer: frame.pixelBuffer, programCanvas: .portrait))
    }
    for wrapper in windowRuntime.definition.videoComponents {
      guard case .vfxSource(let input)? = wrapper.videoComponent,
        let inputID = WorkspaceInternalID.checked(input.internalID, of: "VFX Source"),
        let name = input.displayName,
        case .avCaptureDevice(let cameraID)? = physicalDeviceIDsProvider()[inputID],
        let frame = windowRuntime.captureSessionCoordinator.latestFrame(forCameraID: cameraID)
      else { continue }
      sources.append(ScreenCaptureSource(name: name, pixelBuffer: frame.pixelBuffer))
    }
    return try await captureScreenshots(
      sources: sources, capturedAt: Date(),
      globalDirectory: applicationOutputPreferences.screenshotsDirectory)
  }

  func captureScreenshots(
    sources: [ScreenCaptureSource], capturedAt: Date, globalDirectory: URL
  ) async throws -> [WorkspaceScreenshot] {
    // Bound retained frame copies to one active capture and one waiting capture.
    guard pendingScreenshotCount < 2 else { throw ScreenCaptureError.captureBusy }
    pendingScreenshotCount += 1
    defer { pendingScreenshotCount -= 1 }
    let snapshots = try sources.map { source in
      try screenCaptureService.snapshot(
        pixelBuffer: source.pixelBuffer, name: source.name, programCanvas: source.programCanvas)
    }
    var directories = [globalDirectory]
    var packageScreenshotDirectory: URL?
    // Snapshot and admission share MainActor with pause/stop. Finalization drains
    // accepted copies; later requests see the transition state and save globally.
    if state == .recording, let recordService,
      recordService.hasAcceptedFirstVideo,
      recordService.recordingTimelineMilliseconds() != nil
    {
      let packageDirectory = recordService.packageDirectory.appendingPathComponent(
        "Screenshots", isDirectory: true
      ).standardizedFileURL
      directories.append(packageDirectory)
      packageScreenshotDirectory = packageDirectory
      pendingPackageScreenshotCounts[packageDirectory, default: 0] += 1
    }
    defer {
      if let packageScreenshotDirectory {
        let remaining = (pendingPackageScreenshotCounts[packageScreenshotDirectory] ?? 1) - 1
        if remaining == 0 {
          pendingPackageScreenshotCounts[packageScreenshotDirectory] = nil
          let waiters =
            packageScreenshotDrainWaiters.removeValue(
              forKey: packageScreenshotDirectory) ?? []
          for waiter in waiters { waiter.resume() }
        } else {
          pendingPackageScreenshotCounts[packageScreenshotDirectory] = remaining
        }
      }
    }
    return try await screenCaptureService.enqueueCapture(
      sources: snapshots, capturedAt: capturedAt, outputDirectories: directories
    ).screenshots.filter {
      $0.url.deletingLastPathComponent().standardizedFileURL == globalDirectory.standardizedFileURL
    }
  }

  // The output transition has closed package admission. Only this session's
  // package copies enter this scope; their normal shared-writer FIFO wait remains.
  private func drainPackageScreenshots(for service: any SessionRecordServicing) async {
    let packageDirectory = service.packageDirectory.appendingPathComponent(
      "Screenshots", isDirectory: true
    ).standardizedFileURL
    guard pendingPackageScreenshotCounts[packageDirectory, default: 0] > 0 else { return }
    await withCheckedContinuation {
      packageScreenshotDrainWaiters[packageDirectory, default: []].append($0)
    }
  }

  public var screenshotsDirectory: URL? {
    applicationOutputPreferences.screenshotsDirectory
  }

  public var isLocalRecording: Bool { recordService != nil }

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

  private func installYouTubeRTMPSSubscriptions(
    _ service: YouTubeRTMPSWorkspaceService,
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

  private func start(_ session: ActiveDualProgramOutputSession) async throws {
    try await withCheckedThrowingContinuation { continuation in
      session.start(
        programPreferences: landscapePreferences,
        audioDeviceIDsByInputKey: audioDeviceIDsByInputKey(),
        eventHandler: { _ in },
        failureHandler: { [weak self] error in Task { @MainActor in await self?.fail(error) } },
        completionHandler: { continuation.resume(with: $0) })
    }
  }

  private func stop(_ session: ActiveDualProgramOutputSession) async {
    await withCheckedContinuation { continuation in
      session.stop { continuation.resume() }
    }
  }

  private func unsubscribeAndDrain() async {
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

  private func installInputAudioSubscriptions(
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

  private func finalize(_ service: any SessionRecordServicing) async {
    let result = await withCheckedContinuation { continuation in
      if service.recordingTimelineMilliseconds() == nil {
        service.cancelBeforeFirstVideo { continuation.resume(returning: $0) }
      } else {
        service.stop { continuation.resume(returning: $0) }
      }
    }
    if case .failed(let error) = result {
      recordFailure(error, phase: .recordingFinalization)
    }
  }

  func fail(_ error: Error) async {
    if state == .pausing || state == .stopping {
      recordFailure(error, phase: .output)
      return
    }
    guard state == .starting || state == .recording else { return }
    _ = await beginFinishingOutput(pausing: false, priorFailure: error).value
  }

  // Keep asynchronous publishing completion on the same first-failure path.
  func finishYouTubeOutput(_ finish: () async -> Result<Void, any Error>) async {
    cleanupPhase("youtube", completed: false)
    if case .failure(let error) = await finish() {
      recordFailure(error, phase: .youtubeFinalization)
    }
    cleanupPhase("youtube", completed: true)
  }

  private func recordFailure(_ error: any Error, phase: WorkspaceOutputFailures.Phase) {
    outputFailures.record(error, phase: phase)
    // The diagnostic omits localized text and associated values; see PublicErrorDiagnostic.
    Self.logger.error(
      "output failure attempt=\(self.outputAttemptID, privacy: .public) phase=\(phase.rawValue, privacy: .public) startStep=\(self.startStep?.rawValue ?? "none", privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public) secondaryCount=\(self.outputFailures.secondary.count, privacy: .public)"
    )
  }

  private func cleanupPhase(_ phase: String, completed: Bool) {
    Self.logger.notice(
      "output cleanup attempt=\(self.outputAttemptID, privacy: .public) phase=\(phase, privacy: .public) completed=\(completed)"
    )
  }

  private func clearSessionReferences() {
    windowRuntime.visionArchivePackageURL = nil
    sessionOutputSettings = nil
    windowRuntime.visionArchiveHandler = nil
    windowRuntime.visionArchiveTimedHandler = nil
    windowRuntime.visionArchiveTimelineProvider = nil
    activeSession = nil
    recordService = nil
    recordMediaCore.reset(waitForMediaQueue: false)
    recordingAudioReady = false
    makeReplacementRecording = nil
    preparingRecordingPackages.removeAll()
    preparingRecordingFailures.removeAll()
    youtubeRTMPSService = nil
    twitchRTMPSService = nil
    twitchSubscription = nil
    twitchHub = nil
    if twitchMultitrackService != nil { twitchEnhancedBroadcastingDidChange?(nil) }
    twitchMultitrackService = nil
    vodAudioMixCanvas = nil
    twitchMultitrackSubscriptions = []
    landscapeSubscription = nil
    portraitSubscription = nil
    youtubeLandscapeSubscription = nil
    youtubePortraitSubscription = nil
    inputAudioSubscriptions = []
    landscapeHub = nil
    portraitHub = nil
    recordingLandscapeHub = nil
    recordingPortraitHub = nil
  }

  /// Registers a started recording service independently of native output startup.
  /// A cancelled replacement or a finalized old package cannot fail active
  /// output. Hold a preparation fault until that package becomes current.
  func recordingServiceDidFail(_ error: any Error, packageURL: URL) {
    if recordService?.packageDirectory == packageURL {
      Task { @MainActor in
        guard self.recordService?.packageDirectory == packageURL else { return }
        await self.fail(error)
      }
    } else if preparingRecordingPackages.contains(packageURL) {
      if preparingRecordingFailures[packageURL] == nil {
        preparingRecordingFailures[packageURL] = error as NSError
      }
    }
  }

  func adoptStartedRecordingService(_ service: any SessionRecordServicing) {
    hasCompletedOutputCleanup = false
    recordService = service
    recordingAudioReady = recordMediaCore.hasRequiredAudioFormatDescriptions(for: service)
    preparingRecordingPackages.remove(service.packageDirectory)
    if let failure = preparingRecordingFailures.removeValue(forKey: service.packageDirectory) {
      Task { @MainActor in
        guard self.recordService === service else { return }
        await self.fail(failure)
      }
    }
    if service.hasAcceptedFirstVideo { latestRecordingBundleURL = service.packageDirectory }
    windowRuntime.visionArchiveHandler = { [weak service] internalID, image, output in
      guard let service else { return }
      self.enqueueVisionArchive(
        internalID: internalID, image: image, output: output,
        timelineMilliseconds: service.recordingTimelineMilliseconds(),
        packageDirectory: service.packageDirectory)
    }
    windowRuntime.visionArchiveTimedHandler = { [weak self] id, image, output, timeline, package in
      self?.enqueueVisionArchive(
        internalID: id, image: image, output: output,
        timelineMilliseconds: timeline, packageDirectory: package)
    }
    windowRuntime.visionArchiveTimelineProvider = service.recordingTimelineMilliseconds
    windowRuntime.visionArchivePackageURL = service.packageDirectory
  }

  func enqueueVisionArchive(
    internalID: Int64, image: CIImage, output: String, timelineMilliseconds: UInt64?,
    packageDirectory: URL
  ) {
    visionArchiveQueue.async { [visionArchiveFailure] in
      do {
        try Self.archiveVisionResult(
          internalID: internalID, image: image, output: output,
          timelineMilliseconds: timelineMilliseconds, packageDirectory: packageDirectory)
      } catch {
        visionArchiveFailure.error.withLock { if $0 == nil { $0 = error } }
      }
    }
  }

  private nonisolated static func archiveVisionResult(
    internalID: Int64, image: CIImage, output: String, timelineMilliseconds: UInt64?,
    packageDirectory: URL
  ) throws {
    try VisionResultArchiver().archive(
      internalID: internalID, image: image, output: output,
      timelineMilliseconds: timelineMilliseconds, packageDirectory: packageDirectory)
  }

  private var isFailed: Bool {
    if case .failed = state { return true }
    return false
  }

  private var failureMessage: String? {
    if case .failed(let message) = state { return message }
    return nil
  }

  private var landscapePreferences: ProgramPreferences {
    guard let id = selectedProgramInternalID else { return ProgramPreferences() }
    return preferences(
      windowRuntime.preferences.landscapeProgramPreferences[id] ?? .init(), mix: .landscape)
  }

  private var selectedProgramInternalID: Int64? {
    let programs = windowRuntime.definition.programs
    guard let selectedID = localStateProvider().selectedProgramInternalID,
      programs.contains(where: { $0.internalID == selectedID })
    else { return programs.first?.internalID }
    return selectedID
  }

  private func portraitPreferences(for programInternalID: Int64) -> ProgramPreferences {
    preferences(
      windowRuntime.preferences.portraitProgramPreferences[programInternalID] ?? .init(),
      mix: .portrait)
  }

  /// The Twitch VOD mix: the master volume of the Program on the Canvas that mixes it, with the
  /// VOD membership.
  private func vodPreferences(for programInternalID: Int64?) -> ProgramPreferences {
    guard let programInternalID else { return ProgramPreferences() }
    let canvasPreferences =
      vodAudioMixCanvas == .portrait
      ? windowRuntime.preferences.portraitProgramPreferences
      : windowRuntime.preferences.landscapeProgramPreferences
    return preferences(canvasPreferences[programInternalID] ?? .init(), mix: .vod)
  }

  private func preferences(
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

  private func audioDeviceIDsByInputKey() -> [String: String] {
    let physicalDeviceIDs = physicalDeviceIDsProvider()
    return WorkspaceRuntimeKey.coreAudioDeviceUIDs(of: windowRuntime.definition) {
      physicalDeviceIDs[$0]
    }
  }

  private var inputAudioTracks: [SessionRecordAudioTrack] {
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

  private func makeYouTubeRTMPSService(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    canvasEncodings: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata]
  ) throws -> YouTubeRTMPSWorkspaceService {
    let destinations: YouTubeRTMPSDestinations
    do {
      destinations = try WorkspaceV4YouTubeRTMPSDestinationResolver.resolve(
        output: output, configurations: try streamKeyConfigurationsProvider(),
        landscapeStreamID: localStateProvider().landscapeYouTubeLiveStreamID,
        portraitStreamID: localStateProvider().portraitYouTubeLiveStreamID)
    } catch {
      throw WorkspaceStreamingOutputError.youtube(tagging: error)
    }
    let attemptID = outputAttemptID
    return YouTubeRTMPSWorkspaceService(
      destinations: destinations,
      videoEncodingMetadata: canvasEncodings,
      eventHandler: { canvas, event in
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

  private func makeTwitchRTMPSService(
    for output: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4,
    canvasEncodings: [YouTubeRTMPSCanvas: YouTubeRTMPSVideoEncodingMetadata]
  ) throws -> YouTubeRTMPSWorkspaceService {
    let destinations: YouTubeRTMPSDestinations
    do {
      destinations = try WorkspaceV4TwitchRTMPSDestinationResolver.resolve(
        output: output, configurations: try twitchStreamKeyConfigurationsProvider(),
        streamKeyID: localStateProvider().twitchStreamKeyID)
    } catch {
      throw WorkspaceStreamingOutputError.twitch(tagging: error)
    }
    let attemptID = outputAttemptID
    // Twitch's own encoding, when it has one, runs at the Twitch limit; see the media hubs.
    return YouTubeRTMPSWorkspaceService(
      destinations: destinations,
      videoEncodingMetadata: canvasEncodings.mapValues {
        YouTubeRTMPSVideoEncodingMetadata(
          frameRate: $0.frameRate,
          bitRate: min($0.bitRate, WorkspaceV4TwitchVideoEncoding.maximumVideoBitRate))
      },
      eventHandler: { canvas, event in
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

  private func outputDirectory() -> URL {
    let url: URL
    let source: String
    if let assigned = localStateProvider().recordingFolderURL {
      url = assigned
      source = "workspace"
    } else if let preferred = applicationOutputPreferences.defaultOutputDirectory {
      url = preferred
      source = "application"
    } else {
      url = DefaultLocalOutputService(fileManager: .default).defaultBaseDirectory
      source = "default"
    }
    Self.outputLogger.notice(
      "output folder attempt=\(self.outputAttemptID, privacy: .public) source=\(source, privacy: .public)"
    )
    return url
  }

  private var applicationOutputPreferences: ApplicationOutputPreferences {
    ApplicationSettingsStore().loadApplicationOutputPreferences()
  }

  private func requestRequiredCaptureAccess(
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

extension ProgramOutputMediaHub {
  /// Awaits ``unsubscribe(_:drained:)``; the runtime package offers only the callback.
  fileprivate func unsubscribeAndDrain(
    _ subscription: Subscription
  ) async -> Result<Void, ProgramOutputMediaChannelError> {
    await withCheckedContinuation { continuation in
      unsubscribe(subscription) { continuation.resume(returning: $0) }
    }
  }
}
