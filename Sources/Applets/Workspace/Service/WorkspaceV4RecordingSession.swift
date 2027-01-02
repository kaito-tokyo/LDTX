// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFAudio
import AVFoundation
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

enum WorkspaceV4RecordingSessionError: Error, LocalizedError {
  case microphoneAccessDenied

  var errorDescription: String? {
    "Microphone access was not granted."
  }
}

let rtmpsEventLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "RTMPS")
let twitchEventLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "TwitchRTMPS")

final class VisionArchiveFailure: Sendable {
  let error = Mutex<(any Error)?>(nil)
}

/// Owns recording and streaming for one Version 4 Workspace Output.
@MainActor
@Observable
public final class WorkspaceV4RecordingSession {
  public typealias State = WorkspaceRecordingState

  let windowRuntime: WorkspaceWindowRuntime
  let physicalDeviceIDsProvider: () -> [Int64: WorkspacePhysicalDeviceID]
  let localStateProvider: () -> WorkspaceLocalState
  @ObservationIgnored var applicationSettings = ApplicationSettingsStore()
  let streamKeyConfigurationsProvider: () throws -> [YouTubeRTMPSStreamKeyConfiguration]
  let twitchStreamKeyConfigurationsProvider: () throws -> [TwitchStreamKeyConfiguration]
  let twitchEnhancedBroadcasting: WorkspaceV4TwitchEnhancedBroadcasting
  /// Shows what an Enhanced Broadcasting start will send and record, and asks the user to
  /// start or cancel; `nil` cancels such starts.
  @ObservationIgnored public var confirmOutputStart: (@MainActor (OutputStartPlan) async -> Bool)?
  var activeSession: ActiveDualProgramOutputSession?
  var recordService: (any SessionRecordServicing)?
  @ObservationIgnored var recordMediaCore = WorkspaceRecordMediaCore()
  @ObservationIgnored var makeReplacementRecording: (() throws -> SessionRecordService)?
  @ObservationIgnored var preparingRecordingPackages: Set<URL> = []
  @ObservationIgnored var preparingRecordingFailures: [URL: NSError] = [:]
  @ObservationIgnored var cutBoundaryWaiter: CheckedContinuation<UUID?, Never>?
  @ObservationIgnored var cutDrainWaiters: [CheckedContinuation<Void, Never>] = []
  public internal(set) var isCutPending = false
  var isCutRecoveryPending = false
  @ObservationIgnored var cutRecoveryID = UUID()
  @ObservationIgnored var cutWasCancelled = false
  @ObservationIgnored var cutBarrier: WorkspaceRecordCutBarrier?
  var recordingAudioReady = false
  let cutBoundaryTimeout: Duration
  let cutFinalizationTimeout: Duration
  public private(set) var latestRecordingBundleURL: URL?
  var youtubeRTMPSService: RTMPSWorkspaceService?
  var twitchRTMPSService: RTMPSWorkspaceService?
  var twitchMultitrackService: TwitchMultitrackRTMPSService?
  /// The Canvas that mixes the Twitch VOD audio during output, or `nil` without a VOD track.
  var vodAudioMixCanvas: ActiveDualProgramOutputSession.Canvas?
  var twitchMultitrackSubscriptions: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] =
    []
  /// The Enhanced Broadcasting stream being sent, for display; `nil` when none runs.
  @ObservationIgnored public var twitchEnhancedBroadcastingDidChange:
    (@MainActor (TwitchEnhancedBroadcastingSummary?) -> Void)?
  private(set) var sessionOutputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4?
  let visionArchiveQueue: DispatchQueue
  @ObservationIgnored let visionArchiveFailure = VisionArchiveFailure()
  var landscapeSubscription: ProgramOutputMediaHub.Subscription?
  var portraitSubscription: ProgramOutputMediaHub.Subscription?
  var youtubeSubscriptions: [(ProgramOutputMediaHub, ProgramOutputMediaHub.Subscription)] = []
  /// The hubs recording reads: each Canvas's own hub, or the hub of the Twitch track it reuses.
  var recordingLandscapeHub: ProgramOutputMediaHub?
  var recordingPortraitHub: ProgramOutputMediaHub?
  var twitchSubscription: ProgramOutputMediaHub.Subscription?
  var twitchHub: ProgramOutputMediaHub?
  var inputAudioSubscriptions: [WorkspaceCaptureSessionCoordinator.AudioSubscription] = []
  @ObservationIgnored var stoppingTask: Task<Result<Void, NSError>, Never>?
  @ObservationIgnored private(set) var outputFailures = WorkspaceOutputFailures()
  @ObservationIgnored var outputAttemptID = UUID()
  @ObservationIgnored var hasCompletedOutputCleanup = false
  var cleanupPriorFailureMessage: String?
  @ObservationIgnored var startStep: StartStep?
  private static let logger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceOutputCleanup")
  static let outputLogger = Logger(
    subsystem: "tokyo.kaito.ldtx", category: "WorkspaceOutput")

  /// The startup operation in progress, logged with failures that interrupt it.
  enum StartStep: String {
    case outputFolder, captureAccess, twitchConfiguration, youtubeDestination, twitchDestination
    case recordingPackage
    case inputAudio, outputSession, youtubePublishing, twitchPublishing
  }
  let screenCaptureService: ScreenCaptureService
  @ObservationIgnored var pendingScreenshotCount = 0
  @ObservationIgnored var pendingPackageScreenshotCounts: [URL: Int] = [:]
  @ObservationIgnored var packageScreenshotDrainWaiters: [URL: [CheckedContinuation<Void, Never>]] =
    [:]
  let sleepInhibitor = OutputSleepInhibitor()
  @ObservationIgnored public var streamStatusDidChange:
    (@MainActor ([WorkspaceStreamStatus.Destination: WorkspaceStreamStatus]) -> Void)?
  @ObservationIgnored private var streamStatus:
    [WorkspaceStreamStatus.Destination: WorkspaceStreamStatus] = [:]

  /// Publisher callbacks are serial for each destination. Keep their order on the main queue
  /// and ignore a previous output's late callbacks, including after a pause and resume.
  nonisolated func reportStreamEvent(
    _ event: RTMPSPublisherEvent, for destination: WorkspaceStreamStatus.Destination,
    attemptID: UUID
  ) {
    switch event {
    case .connecting, .firstVideoKeyFrameSent, .reconnecting, .resumed, .stopped: break
    default: return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, outputAttemptID == attemptID, state == .starting || state == .recording
      else { return }
      streamStatus[destination, default: .init()].receive(event)
      streamStatusDidChange?(streamStatus)
    }
  }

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

  public func startWithResult(confirmedDestinations: OutputDestinations? = nil) async
    -> Result<Void, NSError>
  {
    guard state.canStart else {
      Self.outputLogger.notice("output start rejected reason=outputNotIdle")
      return .failure(
        NSError(
          domain: "WorkspaceOutput", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Output is already active or transitioning."]))
    }
    outputFailures = WorkspaceOutputFailures()
    let resuming = state == .paused
    outputAttemptID = UUID()
    hasCompletedOutputCleanup = false
    startStep = nil
    // This retry is already in progress. Publishing idle during cleanup
    // would dismiss a Stop confirmation opened while reading the Workspace.
    if isFailed { clearSessionReferences() }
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
    let destinations: OutputDestinations
    do {
      destinations = try confirmedDestinations ?? outputDestinations(for: output)
      if let folder = destinations.recordingFolder {
        startStep = .outputFolder
        Self.outputLogger.notice(
          "output folder attempt=\(self.outputAttemptID, privacy: .public) source=\(folder.source, privacy: .public)"
        )
        try DefaultLocalOutputService(fileManager: .default).validateWritableBaseDirectory(
          folder.url)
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
      guard state == .starting else { return await interruptedStartResult() }
      sleepInhibitor.stop()
      recordFailure(error, phase: .output)
      startStep = nil
      let primary = outputFailures.primary ?? (error as NSError)
      state = .failed(primary.localizedDescription)
      return .failure(primary)
    }

    // Access prompts and the Enhanced plan can each suspend startup. Recheck
    // after both waits and build every service from the same selected entries.
    func validateDestinations() throws {
      guard windowRuntime.workspace.outputSettings == output else {
        throw Self.outputSettingsChanged
      }
      _ = try outputDestinations(for: output, matching: destinations)
    }

    let keys = destinations.keys
    var enhanced: EnhancedOutput?
    do {
      try validateDestinations()
      if streamsToTwitch, twitchMode.usesEnhancedBroadcasting {
        switch await prepareTwitchEnhancedBroadcasting(
          output: output, keys: keys, resuming: resuming, mode: twitchMode,
          landscape: landscapeConfiguration, portrait: portraitConfiguration,
          recordsLandscape: recordsLandscape, recordsPortrait: recordsPortrait)
        {
        case .success(let selection): enhanced = selection
        case .failure(let error): return .failure(error)
        }
        guard state == .starting else { return await interruptedStartResult() }
        try validateDestinations()
      }
    } catch {
      sleepInhibitor.stop()
      startStep = nil
      sessionOutputSettings = nil
      state = resuming ? .paused : .idle
      return .failure(error as NSError)
    }

    let twitchPlan = enhanced?.twitch
    let youtubeRoute = enhanced?.youtube ?? WorkspaceV4YouTubeRoute(output: output)
    let youtubeService: RTMPSWorkspaceService?
    let sharedLandscapeHub: ProgramOutputMediaHub?
    let sharedPortraitHub: ProgramOutputMediaHub?
    let twitchService: RTMPSWorkspaceService?
    let twitchMultitrack: TwitchMultitrackOutput?
    // The Canvases' H.264 settings, announced to RTMPS ingest in its metadata.
    let canvasEncodings = [
      RTMPSCanvas.landscape: landscapeConfiguration, .portrait: portraitConfiguration,
    ].mapValues { configuration in
      let encoding = ProgramOutputEncodingConfiguration.make(configuration: configuration)
      return RTMPSVideoEncodingMetadata(
        frameRate: Double(encoding.frameRate), bitRate: encoding.videoBitRate)
    }
    do {
      startStep = .youtubeDestination
      youtubeService =
        (output.youtubeEnabled == true)
        ? try makeYouTubeRTMPSService(
          for: output, keys: keys, canvasEncodings: youtubeRoute.metadata(for: canvasEncodings))
        : nil
      startStep = .twitchDestination
      do {
        twitchMultitrack = try twitchPlan.map { try makeTwitchMultitrackOutput(plan: $0) }
      } catch {
        throw WorkspaceStreamingOutputError.twitch(tagging: error)
      }
      sharedLandscapeHub = try youtubeRoute.sharedHub(in: twitchMultitrack)
      if let track = youtubeRoute.sharedPortrait {
        guard let hub = twitchMultitrack?.mediaHub(trackID: track.trackID) else {
          throw WorkspaceV4YouTubeOutputError.incompatiblePortraitTrack
        }
        sharedPortraitHub = hub
        Self.outputLogger.notice(
          "YouTube Portrait shares Twitch track=\(track.trackID, privacy: .public) bps=\(track.bitRate, privacy: .public)"
        )
      } else {
        sharedPortraitHub = nil
      }
      if let track = youtubeRoute.sharedLandscape {
        Self.outputLogger.notice(
          "YouTube Landscape shares Twitch attempt=\(self.outputAttemptID, privacy: .public) track=\(track.trackID, privacy: .public) bps=\(track.bitRate, privacy: .public)"
        )
      }
      twitchService =
        streamsToTwitch && twitchPlan == nil
        ? try makeTwitchRTMPSService(for: output, keys: keys, canvasEncodings: canvasEncodings)
        : nil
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
      if let baseDirectory = destinations.recordingFolder?.url {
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
    // A Canvas's own encoding runs only when something reads its hub's video: recording,
    // YouTube, or Standard Twitch without a dedicated encoding. Enhanced Broadcasting reads only
    // its rendition encodings, and an unread Canvas encoding still costs a hardware encode.
    let twitchReadsCanvasHub = twitchService != nil && twitchEncoding == nil
    let landscapeRecordingHub = landscapeRecordingTrack.flatMap {
      twitchMultitrack?.mediaHub(trackID: $0.trackID)
    }
    let portraitRecordingHub = portraitRecordingTrack.flatMap {
      twitchMultitrack?.mediaHub(trackID: $0.trackID)
    }
    let encodesLandscapeMainVideo =
      (recordsLandscape && landscapeRecordingHub == nil)
      || youtubeRoute.encodesLandscape
      || (twitchReadsCanvasHub && twitchCanvas.usesLandscape)
    let encodesPortraitMainVideo =
      (recordsPortrait && portraitRecordingHub == nil)
      || youtubeRoute.encodesPortrait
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
      youtubeSubscriptions = youtubeRoute.subscribe(
        youtubeService, landscapeHub: sharedLandscapeHub ?? landscapeHub,
        portraitHub: sharedPortraitHub ?? portraitHub)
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

    struct RejectedDestinations: Error {
      let error: NSError
    }
    func validateBeforeMedia() throws {
      guard state == .starting, activeSession === outputSession else { throw CancellationError() }
      do {
        try validateDestinations()
      } catch {
        throw RejectedDestinations(error: error as NSError)
      }
    }
    do {
      if let service {
        startStep = .inputAudio
        try await installInputAudioSubscriptions(service: service, tracks: inputAudioTracks)
        guard state == .starting else { return await interruptedStartResult() }
        try validateBeforeMedia()
      }
      startStep = .outputSession
      // The main and VOD mixers can suspend startup even for streaming alone.
      try await start(outputSession, validateBeforeActivation: validateBeforeMedia)
      guard state == .starting else { return await interruptedStartResult() }
      if let youtubeRTMPSService {
        startStep = .youtubePublishing
        do { try await youtubeRTMPSService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.youtube(tagging: error)
        }
        guard state == .starting else { return await interruptedStartResult() }
      }
      if let twitchRTMPSService {
        startStep = .twitchPublishing
        do { try await twitchRTMPSService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.twitch(tagging: error)
        }
        guard state == .starting else { return await interruptedStartResult() }
      }
      if let twitchMultitrackService, let twitchPlan {
        startStep = .twitchPublishing
        do { try await twitchMultitrackService.waitUntilPublishing() } catch {
          throw WorkspaceStreamingOutputError.twitch(tagging: error)
        }
        guard state == .starting else { return await interruptedStartResult() }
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
      if let rejection = error as? RejectedDestinations {
        let cleanup = await beginFinishingOutput(pausing: resuming, priorFailure: nil).value
        if case .failure(let failure) = cleanup { return .failure(failure) }
        return .failure(rejection.error)
      }
      await fail(error)
      return .failure(outputFailures.primary ?? (error as NSError))
    }
  }

  private func logStartRejected(_ reason: String) {
    Self.outputLogger.notice(
      "output start rejected attempt=\(self.outputAttemptID, privacy: .public) reason=\(reason, privacy: .public)"
    )
  }

  func interruptedStartResult() async -> Result<Void, NSError> {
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

  public var isLocalRecording: Bool { recordService != nil }

  func finalize(_ service: any SessionRecordServicing) async {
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

  func recordFailure(_ error: any Error, phase: WorkspaceOutputFailures.Phase) {
    outputFailures.record(error, phase: phase)
    // The diagnostic omits localized text and associated values; see PublicErrorDiagnostic.
    Self.logger.error(
      "output failure attempt=\(self.outputAttemptID, privacy: .public) phase=\(phase.rawValue, privacy: .public) startStep=\(self.startStep?.rawValue ?? "none", privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public) secondaryCount=\(self.outputFailures.secondary.count, privacy: .public)"
    )
  }

  func cleanupPhase(_ phase: String, completed: Bool) {
    Self.logger.notice(
      "output cleanup attempt=\(self.outputAttemptID, privacy: .public) phase=\(phase, privacy: .public) completed=\(completed)"
    )
  }

  func clearSessionReferences() {
    windowRuntime.visionArchivePackageURL = nil
    sessionOutputSettings = nil
    if !streamStatus.isEmpty {
      streamStatus = [:]
      streamStatusDidChange?(streamStatus)
    }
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
    youtubeSubscriptions = []
    inputAudioSubscriptions = []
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
    windowRuntime.visionArchiveHandler = { [weak service] internalID, output in
      guard let service else { return }
      self.enqueueVisionArchive(
        internalID: internalID, output: output,
        timelineMilliseconds: service.recordingTimelineMilliseconds(),
        packageDirectory: service.packageDirectory)
    }
    windowRuntime.visionArchiveTimedHandler = { [weak self] id, output, timeline, package in
      self?.enqueueVisionArchive(
        internalID: id, output: output,
        timelineMilliseconds: timeline, packageDirectory: package)
    }
    windowRuntime.visionArchiveTimelineProvider = service.recordingTimelineMilliseconds
    windowRuntime.visionArchivePackageURL = service.packageDirectory
  }

  func enqueueVisionArchive(
    internalID: Int64, output: String, timelineMilliseconds: UInt64?,
    packageDirectory: URL
  ) {
    visionArchiveQueue.async { [visionArchiveFailure] in
      do {
        try Self.archiveVisionResult(
          internalID: internalID, output: output,
          timelineMilliseconds: timelineMilliseconds, packageDirectory: packageDirectory)
      } catch {
        visionArchiveFailure.error.withLock { if $0 == nil { $0 = error } }
      }
    }
  }

  private nonisolated static func archiveVisionResult(
    internalID: Int64, output: String, timelineMilliseconds: UInt64?,
    packageDirectory: URL
  ) throws {
    try VisionResultArchiver().archive(
      internalID: internalID, output: output,
      timelineMilliseconds: timelineMilliseconds, packageDirectory: packageDirectory)
  }

}
