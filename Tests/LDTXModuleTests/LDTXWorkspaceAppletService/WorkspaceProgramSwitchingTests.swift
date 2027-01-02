// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
import Testing

@MainActor
@Suite(.tags(.hard), .serialized)
struct WorkspaceProgramSwitchingIntegrationTestSuite {
  @Test("LUB-1052: A failed switch keeps both Canvases and their timing until retry")
  func failedSwitchKeepsBothCanvases() throws {
    var bundle = WorkspaceV4Bundle(
      definition: .with {
        $0.programs = [.with { $0.internalID = 100 }, .with { $0.internalID = 101 }]
      }, preferences: .init())
    var local = WorkspaceLocalState(selectedProgramInternalID: 100)
    let capture = WorkspaceCaptureSessionCoordinator()
    let clock = WorkspaceProgramClock(captureSessionCoordinator: capture, runsTimer: false)
    let landscape = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let portrait = ProgramRuntime(captureSessionCoordinator: capture, clock: clock)
    let workspace = WorkspaceWindowRuntime(
      persistence: WorkspaceV4PersistenceCoordinator(
        workspaceSnapshot: { bundle }, replaceWorkspace: { bundle = $0 }),
      captureSessionCoordinator: capture, localState: { local })
    defer { workspace.shutdown() }
    var failures = 0
    workspace.projectionFailureHandler = { _ in failures += 1 }
    workspace.installRuntimes(landscape: landscape, portrait: portrait)
    func check(_ program: String, rate: Int) {
      expectEqual(clock.currentConfiguration?.frameRate, rate)
      for runtime in [landscape, portrait] {
        let current = runtime.programState.read { $0?.videoLayerProgramName }
        expectEqual(current, program)
      }
    }
    check("v4-100", rate: 60)
    local.selectedProgramInternalID = 101
    bundle.definition.canvasConfiguration = .with {
      $0.frameRate = 30
      $0.portraitProfileID = "unsupported-profile"
    }
    workspace.updateRuntimes()
    check("v4-100", rate: 60)
    expectEqual(failures, 1)
    bundle.definition.canvasConfiguration?.portraitProfileID = "sdr-portrait-1080p60"
    workspace.updateRuntimes()
    check("v4-101", rate: 30)
    expectEqual(failures, 1)
  }

  @Test("LUB-1052: Checking another Program leaves the current Canvas overlays intact")
  func checkingProgramKeepsOverlays() async throws {
    var bundle = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    let persistence = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { bundle }, replaceWorkspace: { bundle = $0 })
    let capture = WorkspaceCaptureSessionCoordinator()
    let workspace = WorkspaceWindowRuntime(
      persistence: persistence, captureSessionCoordinator: capture)
    defer { workspace.shutdown() }
    let first = try workspace.addProgram(displayName: "First")
    let second = try workspace.addProgram(displayName: "Second")
    let clock = try workspace.addClock(displayName: "Clock")
    let name = "v4-\(clock)"
    let targets: [WorkspaceCanvasTarget] = [.landscape, .portrait]
    for target in targets {
      try workspace.setVideoLayerOrder([clock], forProgramInternalID: first, target: target)
    }
    for target in targets {
      let producer = workspace.overlayProducer(for: target)
      producer.waitForPendingUpdates()
      let placement = try require(producer.textures.placement(forStepNamed: name))
      // A selection is projected for validation before either Canvas switches.
      _ = try workspace.runtimeProjection(programInternalID: second, target: target)
      producer.waitForPendingUpdates()
      expectEqual(producer.textures.placement(forStepNamed: name), placement)
    }
    try workspace.removeProgram(internalID: first)
    for target in targets {
      let producer = workspace.overlayProducer(for: target)
      producer.waitForPendingUpdates()
      expectTrue(producer.textures.placement(forStepNamed: name) == nil)
    }
  }

  @Test(
    "LUB-1052: Recording continues in one package after program change", arguments: [false, true])
  func recordingContinuesInOnePackageAfterProgramChange(preserveFailure: Bool) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.displayName = "Switch Test"
    definition.canvasConfiguration = .with {
      $0.landscapeProfileID = "sdr-landscape-1080p60"
      $0.portraitProfileID = "sdr-portrait-1080p60"
      $0.frameRate = 30
      $0.landscapeVideoBitRate = 1_000_000
      $0.portraitVideoBitRate = 1_000_000
    }
    let outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 = .with {
      $0.recordingEnabled = true
      $0.recordingSettings = .with {
        $0.recordsLandscape = true
        $0.recordsPortrait = true
      }
    }
    var workspace = WorkspaceV4Bundle(
      definition: definition, preferences: .init(), outputSettings: outputSettings)
    var local = WorkspaceLocalState(recordingFolderPath: directory.path)
    let persistence = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { workspace },
      replaceWorkspace: { workspace = $0 },
      url: directory.appendingPathComponent("Test.ldtxworkspace"))
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = WorkspaceWindowRuntime(
      persistence: persistence,
      captureSessionCoordinator: capture, localState: { local },
      selectProgram: { local.selectedProgramInternalID = $0 })
    let landscape = ProgramRuntime(
      captureSessionCoordinator: capture)
    let portrait = ProgramRuntime(
      captureSessionCoordinator: capture)
    runtime.installRuntimes(landscape: landscape, portrait: portrait)
    let first = try runtime.addProgram(displayName: "First")
    let second = try runtime.addProgram(displayName: "Second")
    var color = Ldtx_Workspace_V4_Color()
    color.blue = 1
    color.alpha = 1
    let fill = try runtime.addSolidColorFill(displayName: "Blue", color: color)
    let clock = try runtime.addClock(displayName: "Clock")
    for target in [WorkspaceCanvasTarget.landscape, .portrait] {
      try runtime.setVideoLayerOrder([fill], forProgramInternalID: first, target: target)
      try runtime.setVideoLayerOrder([clock], forProgramInternalID: second, target: target)
    }
    let audio = try runtime.addAudioInputDevice(displayName: "Unavailable Audio")
    try runtime.setAudioChannelGain(
      .with {
        $0.num = -12
        $0.den = 1
      }, forAudioInputDeviceInternalID: audio)
    try runtime.setAudioChannel(audio, joins: false, mix: .portrait)
    local.selectedProgramInternalID = first
    runtime.updateRuntimes()
    landscape.startPreview()
    portrait.startPreview()
    let session = WorkspaceV4RecordingSession(windowRuntime: runtime, localState: { local })
    await session.start()
    guard session.state == .recording else {
      let state = session.state
      await session.stop()
      landscape.stopPreview()
      portrait.stopPreview()
      runtime.shutdown()
      Issue.record("Recording did not start: \(state)")
      return
    }
    func recordingPackages() throws -> [URL] {
      try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ).filter { $0.pathExtension == "ldtxrecord" }
    }
    var startedPackages = try recordingPackages()
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while startedPackages.isEmpty && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
      startedPackages = try recordingPackages()
    }
    expectEqual(startedPackages.count, 1)
    let package = try require(startedPackages.first)
    try await Task.sleep(for: .milliseconds(350))
    local.selectedProgramInternalID = second
    runtime.updateRuntimes()
    try session.reconfigureProgramOutput()
    for (target, installedRuntime) in [
      (WorkspaceCanvasTarget.landscape, runtime.landscapeRuntime),
      (WorkspaceCanvasTarget.portrait, runtime.portraitRuntime),
    ] {
      let expected = try runtime.runtimeProjection(programInternalID: second, target: target)
      let actual = try require(installedRuntime?.programState.read { $0 })
      expectEqual(
        actual.composite.steps.map(\.id), expected.configuration.composite.steps.map(\.id))
      expectEqual(actual.audioChannels.count, 1)
    }
    try await Task.sleep(for: .milliseconds(350))
    expectEqual(session.state, .recording)
    try expectEqual(recordingPackages(), [package])
    expectTrue(runtime.landscapeRuntime === landscape)
    expectTrue(runtime.portraitRuntime === portrait)
    if preserveFailure {
      landscape.clearProgram()
      #expect(throws: (any Error).self) { try session.reconfigureProgramOutput() }
      expectEqual(session.state, .stopping)
      expectTrue(!session.state.canStart)
      try expectEqual(recordingPackages(), [package])
      await session.start()
      expectEqual(session.state, .stopping)
      try expectEqual(recordingPackages(), [package])
      await session.stop()
      expectEqual(session.state, .failed("The selected Program audio could not be applied."))
    } else {
      await session.stop()
      expectEqual(session.state, .idle)
    }
    let packages = try recordingPackages()
    expectEqual(packages.map { $0.resolvingSymlinksInPath() }, [package.resolvingSymlinksInPath()])
    expectTrue(
      FileManager.default.fileExists(
        atPath: package.appendingPathComponent("landscape.fragmented.mp4").path))
    expectTrue(
      FileManager.default.fileExists(
        atPath: package.appendingPathComponent("portrait.fragmented.mp4").path))
    landscape.stopPreview()
    portrait.stopPreview()
    runtime.shutdown()
  }
}
