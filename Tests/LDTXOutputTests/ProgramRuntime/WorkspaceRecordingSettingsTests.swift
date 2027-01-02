// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCapture
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import Testing

extension OutputTestSuite {
  @MainActor
  @Suite struct WorkspaceRecordingSettingsIntegrationTestSuite {
    @Test("LUB-1086: Keep reconnect status isolated by connection and output attempt")
    func streamStatusLifecycle() async {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime)
      let first = session.outputAttemptID
      var status: [WorkspaceStreamStatus.Destination: WorkspaceStreamStatus] = [:]
      session.streamStatusDidChange = { status = $0 }
      session.state = .starting
      session.reportStreamEvent(.connecting, for: .twitch, attemptID: first)
      session.reportStreamEvent(.firstVideoKeyFrameSent, for: .youtubeLandscape, attemptID: first)
      session.reportStreamEvent(
        .formatDetected("not for presentation"), for: .youtubePortrait, attemptID: first)
      session.state = .recording
      session.reportStreamEvent(.reconnecting(attempt: 1), for: .twitch, attemptID: first)
      session.reportStreamEvent(.reconnecting(attempt: 2), for: .twitch, attemptID: first)
      session.reportStreamEvent(.resumed(droppedSampleCount: 3), for: .twitch, attemptID: first)
      session.reportStreamEvent(.reconnecting(attempt: 1), for: .twitch, attemptID: first)
      session.reportStreamEvent(.resumed(droppedSampleCount: 4), for: .twitch, attemptID: first)
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      expectEqual(status[.twitch]?.phase, .sending)
      expectEqual(status[.twitch]?.reconnectAttempts, 3)
      expectEqual(status[.twitch]?.droppedSamples, 7)
      expectEqual(status[.youtubeLandscape]?.droppedSamples, 0)
      expectTrue(status[.youtubePortrait] == nil)
      session.state = .stopping
      session.clearSessionReferences()
      expectTrue(status.isEmpty)
      session.outputAttemptID = UUID()
      session.state = .starting
      session.reportStreamEvent(.stopped, for: .twitch, attemptID: first)
      session.reportStreamEvent(
        .connecting, for: .youtubePortrait, attemptID: session.outputAttemptID)
      await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
      }
      expectEqual(status, [.youtubePortrait: WorkspaceStreamStatus()])
      session.clearSessionReferences()
      session.state = .idle
    }

    @Test(
      "LUB-1070: Program reconfiguration joins existing native failure drain",
      .timeLimit(.minutes(1)))
    func programReconfigurationJoinsExistingNativeFailureDrain() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let archive = DispatchQueue(label: "test.switch-failure-drain")
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      archive.async { _ = release.wait(timeout: .now() + 5) }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime, visionArchiveQueue: archive)
      session.state = .recording
      let failure = Task { await session.fail(NSError(domain: "native-fault", code: 5)) }
      for _ in 0..<1000 where session.state != .stopping { await Task.yield() }
      try require(session.state == .stopping)
      var returned = false
      let switching = Task {
        try await session.reconfigureProgramOutputAndWait()
        returned = true
      }
      for _ in 0..<100 { await Task.yield() }
      expectTrue(!returned)
      release.signal()
      await failure.value
      try await switching.value
      expectTrue(returned)
    }

    @Test(
      "LUB-1070: Stop result distinguishes new failure with the same message from retained failure",
      .timeLimit(.minutes(1)))
    func stopResultDistinguishesNewFailureWithTheSameMessageFromRetainedFailure() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let archive = DispatchQueue(label: "test.current-stop-error")
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      archive.async { _ = release.wait(timeout: .now() + 5) }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime, visionArchiveQueue: archive)
      session.state = .failed("Same message")
      let stopping = Task { await session.stopWithResult() }
      for _ in 0..<1_000 where session.state != .stopping { await Task.yield() }
      try require(session.state == .stopping)
      await session.fail(
        NSError(
          domain: "current-stop", code: 94,
          userInfo: [NSLocalizedDescriptionKey: "Same message"]))
      release.signal()
      guard case .failure(let error) = await stopping.value else {
        Issue.record("A new failure must not be hidden by equal error text")
        return
      }
      expectEqual(error.code, 94)
      expectEqual(session.state, .failed("Same message"))
      guard case .success = await session.stopWithResult() else {
        Issue.record("A retained error must not fail the next stop operation")
        return
      }
      expectEqual(session.state, .failed("Same message"))
    }

    @Test("LUB-1070: Stop joins existing pause through archive drain", .timeLimit(.minutes(1)))
    func stopJoinsExistingPauseThroughArchiveDrain() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let archive = DispatchQueue(label: "test.pause-archive")
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      archive.async { _ = release.wait(timeout: .now() + 5) }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime, visionArchiveQueue: archive)
      session.state = .recording
      let pausing = Task { await session.pause() }
      for _ in 0..<1_000 where session.state != .pausing { await Task.yield() }
      try require(session.state == .pausing)
      let stopping = Task { await session.stop() }
      await Task.yield()
      expectEqual(session.state, .pausing)
      release.signal()
      await pausing.value
      await stopping.value
      expectEqual(session.state, .idle)
    }

    @Test(
      "LUB-1070: One workspace archive drain does not block another workspace stop",
      .timeLimit(.minutes(1)))
    func oneWorkspaceArchiveDrainDoesNotBlockAnotherWorkspaceStop() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let firstPersistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let secondPersistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let firstRuntime = WorkspaceWindowRuntime(
        persistence: firstPersistence,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      let secondRuntime = WorkspaceWindowRuntime(
        persistence: secondPersistence,
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer {
        firstRuntime.shutdown()
        secondRuntime.shutdown()
      }
      let archive = DispatchQueue(label: "test.workspace-archive")
      let release = DispatchSemaphore(value: 0)
      defer { release.signal() }
      archive.async { _ = release.wait(timeout: .now() + 5) }
      let first = WorkspaceV4RecordingSession(
        windowRuntime: firstRuntime, visionArchiveQueue: archive)
      let second = WorkspaceV4RecordingSession(windowRuntime: secondRuntime)
      first.state = .recording
      second.state = .recording
      let stopping = Task { await first.stop() }
      for _ in 0..<1_000 where first.state != .stopping { await Task.yield() }
      try require(first.state == .stopping)
      await second.stop()
      expectEqual(second.state, .idle)
      expectEqual(first.state, .stopping)
      release.signal()
      await stopping.value
      expectEqual(first.state, .idle)
    }

    @Test("Stop drains Vision results as JSON only")
    func stopDrainsVisionResults() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: url) }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime)
      session.state = .recording
      session.enqueueVisionArchive(
        internalID: 1, output: "Result", timelineMilliseconds: 0,
        packageDirectory: url)
      await session.stop()
      expectEqual(session.state, .idle)
      let files = try FileManager.default.contentsOfDirectory(
        at: url.appendingPathComponent("Visions"), includingPropertiesForKeys: nil)
      expectEqual(files.map(\.pathExtension).sorted(), ["json"])
    }

    @Test("LUB-1070: Archive write failure is reported when stopping")
    func archiveWriteFailureIsReportedWhenStopping() async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try Data().write(to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime)
      session.state = .recording
      session.enqueueVisionArchive(
        internalID: 1, output: "Result", timelineMilliseconds: 0,
        packageDirectory: url)
      let result = await session.stopWithResult()
      guard case .failure = result else {
        Issue.record("Expected current archive failure")
        return
      }
      guard case .failed(let message) = session.state else {
        Issue.record("Archive write failure was not reported")
        return
      }
      expectTrue(!message.isEmpty)
      guard case .success = await session.stopWithResult() else {
        Issue.record("Prior finalization failure must not become a new stop failure")
        return
      }
      expectEqual(session.state, .failed(message))
    }

    @Test("LUB-1070: Stop waits for queued vision archives") func stopWaitsForQueuedVisionArchives()
      async
    {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
      defer { runtime.shutdown() }
      let queue = DispatchQueue(label: "test.vision-archive")
      let release = DispatchSemaphore(value: 0)
      queue.async { release.wait() }
      let session = WorkspaceV4RecordingSession(windowRuntime: runtime, visionArchiveQueue: queue)
      session.state = .recording
      runtime.visionArchiveHandler = { _, _ in }
      let stopping = Task { await session.stop() }
      for _ in 0..<100 where session.state != .stopping { await Task.yield() }
      expectEqual(session.state, .stopping)
      for _ in 0..<100 where runtime.visionArchiveHandler != nil { await Task.yield() }
      expectTrue(runtime.visionArchiveHandler == nil)
      expectEqual(session.state, .stopping)
      release.signal()
      await stopping.value
      expectEqual(session.state, .idle)
    }

    private final class StartupAudio: ProgramAudioCaptureStreaming {
      @MainActor var beforeReady: () -> Void = {}

      @MainActor init() {}

      func startAudioCapture(
        audioDeviceID: String?,
        failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void,
        handler: @escaping @Sendable (CMSampleBuffer) -> Void,
        completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
      ) {
        Task { @MainActor in
          self.beforeReady()
          completionHandler(.success(()))
        }
      }

      func stop(completionHandler: @escaping @Sendable () -> Void) { completionHandler() }
    }

    enum AudioStartupChange: CaseIterable { case folder, recording, bandwidthTest, mixerFolder }

    @Test(
      "LUB-1088: Recheck destinations after input audio and Canvas mixers start",
      .timeLimit(.minutes(1)), arguments: [false, true], AudioStartupChange.allCases)
    func changesDuringInputAudio(resuming: Bool, change: AudioStartupChange) async throws {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: directory) }
      var folder = directory
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      workspace.definition.programs = [.with { $0.internalID = 1 }]
      workspace.outputSettings.recordingEnabled = true
      workspace.outputSettings.recordingSettings = .with { $0.recordsLandscape = true }
      var key = TwitchStreamKeyConfiguration(id: "test", name: "Channel", streamKey: "fixture")
      workspace.outputSettings.twitchEnabled = change == .bandwidthTest
      workspace.outputSettings.twitchSettings = .with { $0.mode = .standard }
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let audio = StartupAudio()
      let capture = WorkspaceCaptureSessionCoordinator(
        captureServiceFactory: { CameraCaptureService() }, audioCaptureServiceFactory: { audio })
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: capture)
      runtime.installRuntimes(
        landscape: ProgramRuntime(captureSessionCoordinator: capture),
        portrait: ProgramRuntime(captureSessionCoordinator: capture))
      defer { runtime.shutdown() }
      // Add only a recording track. Neither rendered Canvas references a microphone.
      workspace.definition.audioDevices = [.with { $0.internalID = 2 }]
      var changed = false
      audio.beforeReady = { [weak runtime] in
        guard change != .mixerFolder else { return }
        changed = true
        switch change {
        case .folder: folder.appendPathComponent("new")
        case .recording: workspace.outputSettings.recordingEnabled = false
        case .mixerFolder: break
        case .bandwidthTest:
          key.isBandwidthTest = true
          // Prevent media and any connection even if the check regresses.
          runtime?.landscapeRuntime?.clearProgram()
          runtime?.portraitRuntime?.clearProgram()
        }
      }
      weak var starting: WorkspaceV4RecordingSession?
      let session = WorkspaceV4RecordingSession(
        windowRuntime: runtime,
        physicalDeviceIDs: {
          if change == .mixerFolder, starting?.startStep == .outputSession, !changed {
            // The recording tracks are ready. Change the destination as
            // the output mixers obtain their device mappings.
            folder.appendPathComponent("mixer")
            changed = true
          }
          return [2: .coreAudioDevice(uid: "fixture")]
        },
        localState: { .init(recordingFolderPath: folder.path, twitchStreamKeyID: key.id) },
        twitchStreamKeyConfigurations: { [key] })
      starting = session
      let destinations = try session.outputDestinations(for: workspace.outputSettings)
      let initial: WorkspaceRecordingState = resuming ? .paused : .idle
      session.state = initial
      let result = await session.startWithResult(confirmedDestinations: destinations)
      expectTrue(changed)
      guard case .failure(let error) = result else {
        await session.stop()
        Issue.record("Output started after its destinations changed")
        return
      }
      expectEqual(error.domain, "WorkspaceOutput")
      expectEqual(error.code, 4)
      expectEqual(session.state, initial)
      expectTrue(session.activeSession == nil && session.sessionOutputSettings == nil)
      expectTrue(session.recordService == nil && session.inputAudioSubscriptions.isEmpty)
      expectTrue(session.twitchRTMPSService == nil && session.twitchSubscription == nil)
      expectTrue(session.landscapeSubscription == nil && session.recordingLandscapeHub == nil)
      try expectTrue(FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    enum PlanChange: CaseIterable {
      case twitchKey, disableTwitch, recordingFolder
    }

    @Test(
      "LUB-1088: Recheck output settings and destinations after accepting an Enhanced plan",
      arguments: [false, true], PlanChange.allCases)
    func changesDuringEnhancedPlan(resuming: Bool, change: PlanChange) async throws {
      var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
      workspace.definition.programs = [.with { $0.internalID = 1 }]
      workspace.outputSettings.recordingEnabled = change == .recordingFolder
      workspace.outputSettings.recordingSettings = .with { $0.recordsLandscape = true }
      workspace.outputSettings.twitchEnabled = true
      workspace.outputSettings.twitchSettings = .with { $0.mode = .enhancedBroadcasting }
      // A missing YouTube destination prevents any connection if the recheck regresses.
      workspace.outputSettings.youtubeEnabled = true
      workspace.outputSettings.youtubeSettings = .with { $0.ingestMode = .portraitRtmps }
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let capture = WorkspaceCaptureSessionCoordinator()
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: capture)
      runtime.installRuntimes(
        landscape: ProgramRuntime(captureSessionCoordinator: capture),
        portrait: ProgramRuntime(captureSessionCoordinator: capture))
      defer { runtime.shutdown() }
      var key = TwitchStreamKeyConfiguration(
        id: "test", name: "Channel", streamKey: "fixture?bandwidthtest=true")
      var folder = FileManager.default.temporaryDirectory
      let session = WorkspaceV4RecordingSession(
        windowRuntime: runtime,
        localState: { .init(recordingFolderPath: folder.path, twitchStreamKeyID: key.id) },
        twitchStreamKeyConfigurations: { [key] },
        twitchEnhancedBroadcasting: .init(
          client: try TwitchEnhancedBroadcastingUnitTestSuite.clientWithLandscapeTrack()))
      let destinations = try session.outputDestinations(for: workspace.outputSettings)
      let initial: WorkspaceRecordingState = resuming ? .paused : .idle
      session.state = initial
      session.confirmOutputStart = { _ in
        switch change {
        case .disableTwitch: workspace.outputSettings.twitchEnabled = false
        case .twitchKey: key.isBandwidthTest = false
        case .recordingFolder: folder.appendPathComponent(UUID().uuidString)
        }
        return true
      }
      let result = await session.startWithResult(confirmedDestinations: destinations)
      expectEqual(workspace.outputSettings.twitchEnabled, change != .disableTwitch)
      expectEqual(key.isBandwidthTest, change != .twitchKey)
      expectEqual(folder != FileManager.default.temporaryDirectory, change == .recordingFolder)
      expectEqual(session.state, initial)
      expectTrue(session.sessionOutputSettings == nil)
      guard case .failure(let error) = result else {
        Issue.record("The accepted plan authorized a changed destination")
        return
      }
      expectEqual(error.domain, "WorkspaceOutput")
      expectEqual(error.code, 4)
    }

    @Test("LUB-1029: Startup keeps captured settings until cleanup and next start")
    func startupKeepsCapturedSettingsUntilCleanupAndNextStart() async {
      var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      definition.displayName = "Test"
      var program = Ldtx_Workspace_V4_ProgramDefinition()
      program.internalID = 1
      program.displayName = "Program"
      definition.programs = [program]
      var workspace = WorkspaceV4Bundle(definition: definition, preferences: .init())
      workspace.outputSettings.youtubeEnabled = true
      workspace.outputSettings.youtubeSettings = .with { $0.ingestMode = .landscapeRtmps }
      let original = workspace.outputSettings
      let persistence = WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { workspace }, replaceWorkspace: { workspace = $0 })
      let capture = WorkspaceCaptureSessionCoordinator()
      let runtime = WorkspaceWindowRuntime(
        persistence: persistence, captureSessionCoordinator: capture)
      runtime.installRuntimes(
        landscape: ProgramRuntime(
          captureSessionCoordinator: capture),
        portrait: ProgramRuntime(
          captureSessionCoordinator: capture))
      defer { runtime.shutdown() }
      let session = WorkspaceV4RecordingSession(
        windowRuntime: runtime,
        streamKeyConfigurations: { throw CocoaError(.userCancelled) })
      var changed = false
      session.stateDidChange = { state in
        if state == .starting, !changed {
          changed = true
          workspace.outputSettings.youtubeSettings?.ingestMode = .portraitRtmps
        }
      }
      await session.start()
      expectTrue(changed)
      expectEqual(session.sessionOutputSettings, original)
      expectEqual(runtime.workspace.outputSettings.youtubeSettings?.ingestMode, .portraitRtmps)
      await session.stop()
      expectTrue(session.sessionOutputSettings == nil)
      await session.start()
      expectEqual(session.sessionOutputSettings, workspace.outputSettings)
      await session.stop()
      expectTrue(session.sessionOutputSettings == nil)
    }
  }
}
