// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreImage
import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRichText
import LDTXVision
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
@testable import LDTXWorkspaceAppletUI
import LDTXYouTubeRTMPS
import Testing

@MainActor
@Suite("Workspace window runtime", .tags(.hard))
struct WorkspaceWindowRuntimeIntegrationTestSuite {
  @Test("LUB-1071: Variable store follows persisted adoption and rejects old results")
  func variableStoreFollowsPersistedAdoptionAndRejectsOldResults() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    var saved = runtime.workspace
    saved.definition.visions = [
      .with { $0.vision = .ocrVision(.with { $0.internalID = 11 }) },
      .with { $0.vision = .ldtxSceneDetectorVision(.with { $0.internalID = 22 }) },
    ]
    try runtime.persistenceCoordinator.adoptRuntimeWorkspace(saved)
    let text = LDTXVariableKey(visionID: 11, item: .text)
    let label = LDTXVariableKey(visionID: 22, item: .label)
    let confidence = LDTXVariableKey(visionID: 22, item: .confidence)
    let oldContext = runtime.visionFeatureContext
    oldContext.reportVariables(11, [.text: "recognized"])
    oldContext.reportVariables(22, [.label: "battle", .confidence: "0.8"])
    try expectEqual(runtime.readVariable(text), "recognized")
    try expectEqual(runtime.readVariable(label), "battle")
    try expectEqual(runtime.readVariable(confidence), "0.8")
    oldContext.reportFailure(22, CocoaError(.fileReadUnknown))
    try expectEqual(runtime.readVariable(label), "")
    try expectEqual(runtime.readVariable(confidence), "0")
    try expectEqual(runtime.readVariable(text), "recognized")

    // Updating editable content, including snapshot preparation for a failed save,
    // does not constitute persisted adoption.
    try runtime.editWorkspace { $0.definition.displayName = "Pending edit" }
    runtime.updateRuntimes()
    try expectEqual(runtime.readVariable(text), "recognized")
    try runtime.persistenceCoordinator.adoptRuntimeWorkspace(saved)
    try expectEqual(runtime.readVariable(text), "")
    expectTrue(!oldContext.isCurrent())
    oldContext.reportVariables(11, [.text: "stale"])
    try expectEqual(runtime.readVariable(text), "")
    let current = runtime.visionFeatureContext
    current.reportVariables(11, [.text: "new"])
    oldContext.reportFailure(11, CocoaError(.fileReadUnknown))
    try expectEqual(runtime.readVariable(text), "new")

    let other = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    try other.persistenceCoordinator.adoptRuntimeWorkspace(saved)
    try expectEqual(other.readVariable(text), "")
    saved.definition.visions.removeAll()
    try runtime.persistenceCoordinator.adoptRuntimeWorkspace(saved)
    expectTrue(runtime.variableStore.keys.isEmpty)
    #expect(throws: WorkspaceVariableError.unregisteredKey(text)) { try runtime.readVariable(text) }
  }

  @Test("LUB-1064: Classifying a Vision without an internal ID reports it with a specific error")
  func classifyingVisionWithoutInternalIDReportsIt() async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let (error, reports) = await collectingMissingInternalIDsAsync { () async -> (any Error)? in
      do {
        _ = try await runtime.classify(
          vision: .init(),
          frameForSceneDetector: { WorkspaceVisionAnalysisFrame(image: CIImage()) },
          classifyResult: { _ in .init(candidates: []) })
        return nil
      } catch { return error }
    }
    expectEqual(error as? WorkspaceRuntimeError, .missingInternalID)
    expectEqual(reports, ["Vision"])
  }

  @Test(
    "LUB-1052: Current manual classifications publish results and preserve cancellation state",
    arguments: ["success", "failure", "cancelled"])
  func currentManualClassification(outcome: String) async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let vision = Ldtx_Workspace_V4_LdtxSceneDetectorVision.with { $0.internalID = 22 }
    var workspace = runtime.workspace
    workspace.definition.visions = [.with { $0.vision = .ldtxSceneDetectorVision(vision) }]
    try runtime.persistenceCoordinator.adoptRuntimeWorkspace(workspace)
    runtime.visionFeatureContext.reportResult(22, "Previous result")
    runtime.visionFeatureContext.reportVariables(22, [.label: "Previous", .confidence: "0.5"])
    do {
      let result = try await runtime.classify(
        vision: vision, frameForSceneDetector: { WorkspaceVisionAnalysisFrame(image: CIImage()) },
        classifyResult: { _ in
          switch outcome {
          case "failure": throw CocoaError(.fileReadUnknown)
          case "cancelled": throw CancellationError()
          default: return .init(candidates: [.init(label: "Current", confidence: 0.8)])
          }
        })
      expectEqual(outcome, "success")
      expectEqual(result, "Current: 80.0%")
      expectEqual(runtime.visionResults[22], result)
      try expectEqual(runtime.readVariable(.init(visionID: 22, item: .label)), "Current")
      try expectEqual(runtime.readVariable(.init(visionID: 22, item: .confidence)), "0.8")
      expectTrue(runtime.visionFailureMessages[22] == nil)
    } catch {
      expectTrue(outcome != "success")
      if outcome == "cancelled" {
        expectTrue(error is CancellationError)
        expectEqual(runtime.visionResults[22], "Previous result")
        expectTrue(runtime.visionFailureMessages[22] == nil)
        try expectEqual(runtime.readVariable(.init(visionID: 22, item: .label)), "Previous")
      } else {
        expectTrue(!(error is CancellationError))
        expectTrue(runtime.visionResults[22] == nil)
        expectTrue(runtime.visionFailureMessages[22] != nil)
        try expectEqual(runtime.readVariable(.init(visionID: 22, item: .label)), "")
        try expectEqual(runtime.readVariable(.init(visionID: 22, item: .confidence)), "0")
      }
    }
  }

  @Test("LUB-1052: canvas updates preserve current values after reading an old snapshot")
  func preservesCurrentCanvasValues() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let id = try runtime.addProgram(displayName: "Independent")
    let first = try runtime.addVFXSource(displayName: "First")
    let second = try runtime.addVFXSource(displayName: "Second")
    try runtime.setVideoLayerOrder([first, second], forProgramInternalID: id, target: .landscape)
    try runtime.setVideoLayerOrder([second, first], forProgramInternalID: id, target: .portrait)
    let old = try WorkspaceProgramCanvasSnapshot(
      definition: runtime.definition, preferences: runtime.preferences,
      programInternalID: id, target: .landscape)
    var transform = Ldtx_Workspace_V4_BasicTransform()
    transform.translationX = .with {
      $0.num = 1
      $0.den = 4
    }
    transform.scaleX = .with {
      $0.num = 1
      $0.den = 1
    }
    transform.scaleY = .with {
      $0.num = 1
      $0.den = 1
    }
    try runtime.setBasicTransform(
      transform, forVideoLayerInternalID: first,
      programInternalID: id, target: .landscape)
    try runtime.setVideoLayerHidden(
      true, forVideoLayerInternalID: second,
      programInternalID: id, target: .portrait)
    try runtime.setMasterVolume(
      .with {
        $0.num = -6
        $0.den = 1
      }, programInternalID: id, target: .landscape)
    expectTrue(old.preferences.videoLayerTransforms.isEmpty)
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.videoLayerTransforms[first], transform)
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -60, den: 10)
      })
    expectEqual(runtime.preferences.portraitProgramPreferences[id]?.videoLayerHidden[second], true)
    expectEqual(
      runtime.preferences.portraitProgramPreferences[id]?.videoLayerTransforms.isEmpty, true)
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.videoLayerInternalIds, [first, second])
    expectEqual(
      runtime.preferences.portraitProgramPreferences[id]?.videoLayerInternalIds, [second, first])
  }

  @Test("LUB-1052: edits and removes independent canvas preferences")
  func editsIndependentCanvasPreferences() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let id = try runtime.addProgram(displayName: "Canvas Preferences")
    try runtime.setMasterVolume(
      .with {
        $0.num = -81
        $0.den = 25
      }, programInternalID: id, target: .landscape)
    try runtime.setMasterVolume(
      .with {
        $0.num = -9
        $0.den = 1
      }, programInternalID: id, target: .portrait)
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -32, den: 10)
      })
    expectEqual(
      runtime.preferences.portraitProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -90, den: 10)
      })
    try runtime.setMasterVolume(
      .with {
        $0.num = -6
        $0.den = 1
      }, programInternalID: id, target: .landscape)
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -60, den: 10)
      })
    expectEqual(
      runtime.preferences.portraitProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -90, den: 10)
      })
    let invalidValues: [Ldtx_Workspace_V4_Rational32] = [
      .with { $0.set(num: 1, den: 0) }, .with { $0.set(num: Int32.max, den: 1) },
    ]
    for invalid in invalidValues {
      #expect(throws: WorkspaceRuntimeError.invalidAudioMasterVolume) {
        try runtime.setMasterVolume(invalid, programInternalID: id, target: .landscape)
      }
    }
    expectEqual(
      runtime.preferences.landscapeProgramPreferences[id]?.audioMasterVolumeDecibels,
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -60, den: 10)
      })
    let inputID = try runtime.addAudioInputDevice(displayName: "Microphone")
    try runtime.setAudioChannelGain(
      .with {
        $0.num = -617
        $0.den = 50
      }, forAudioInputDeviceInternalID: inputID)
    expectEqual(
      runtime.preferences.audioChannelGainsDecibels[inputID],
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: -123, den: 10)
      })
    try runtime.setAudioChannelGain(
      .with {
        $0.num = 63
        $0.den = 50
      }, forAudioInputDeviceInternalID: inputID)
    expectEqual(
      runtime.preferences.audioChannelGainsDecibels[inputID],
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: 13, den: 10)
      })
    for invalid in invalidValues {
      #expect(throws: WorkspaceRuntimeError.invalidAudioChannelGain) {
        try runtime.setAudioChannelGain(invalid, forAudioInputDeviceInternalID: inputID)
      }
    }
    expectEqual(
      runtime.preferences.audioChannelGainsDecibels[inputID],
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: 13, den: 10)
      })
    #expect(
      performing: {
        try runtime.setAudioChannelGain(
          .with {
            $0.num = -6
            $0.den = 1
          }, forAudioInputDeviceInternalID: 999)
      },
      throws: {
        ($0 as? WorkspaceV4ValidationError)?.diagnostics.contains {
          $0.error == .missingAudioInputDevice(999)
        } == true
      })
    try runtime.removeProgram(internalID: id)
    expectTrue(runtime.preferences.landscapeProgramPreferences[id] == nil)
    expectTrue(runtime.preferences.portraitProgramPreferences[id] == nil)
    expectEqual(
      runtime.preferences.audioChannelGainsDecibels[inputID],
      Ldtx_Workspace_V4_Rational32.with {
        $0.set(num: 13, den: 10)
      })
    try runtime.removeInputDevice(internalID: inputID)
    expectTrue(runtime.preferences.audioChannelGainsDecibels[inputID] == nil)
  }

  @Test(
    "LUB-1052: resolves a selected single-Canvas V4 RTMPS destination",
    arguments: [
      Ldtx_Workspace_V4_YouTubeIngestMode.landscapeRtmps, .unspecified,
    ])
  func resolvesSingleCanvasRTMPSDestination(mode: Ldtx_Workspace_V4_YouTubeIngestMode) throws {
    var output = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    output.youtubeSettings = .with {
      $0.ingestMode = mode
    }
    let configuration = YouTubeRTMPSStreamKeyConfiguration(
      id: "landscape", name: "Landscape", streamURL: "rtmps://a.rtmp.youtube.com/live2",
      streamKey: "landscape-key")

    let destinations = try WorkspaceV4YouTubeRTMPSDestinationResolver.resolve(
      output: output, configurations: [configuration], landscapeStreamID: "landscape",
      portraitStreamID: nil)

    expectEqual(destinations.canvases, [.landscape])
    expectEqual(destinations.landscape?.streamName, "landscape-key")
  }

  @Test("LUB-1052: unspecified V4 RTMPS ingest mode requires a Landscape key")
  func unspecifiedIngestModeRequiresLandscapeKey() {
    let output = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    #expect(throws: WorkspaceV4YouTubeOutputError.missingLandscapeStreamKey) {
      try WorkspaceV4YouTubeRTMPSDestinationResolver.resolve(
        output: output, configurations: [], landscapeStreamID: nil, portraitStreamID: nil)
    }
  }

  @Test("LUB-1052: rejects V4 RTMPS without the selected Stream Key")
  func rejectsMissingRTMPSStreamKey() {
    var output = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
    output.youtubeSettings = .with {
      $0.ingestMode = .portraitRtmps
    }

    #expect(throws: WorkspaceV4YouTubeOutputError.missingPortraitStreamKey) {
      try WorkspaceV4YouTubeRTMPSDestinationResolver.resolve(
        output: output, configurations: [], landscapeStreamID: nil, portraitStreamID: nil)
    }
  }

  @Test("LUB-1052: resolves a V4 OCR Vision by internal ID")
  func resolvesV4VisionFromTheWindowRuntime() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    var vision = Ldtx_Workspace_V4_OcrVision()
    vision.internalID = 42
    vision.displayName = "OCR"
    vision.videoComponentInternalID = 1
    var videoInput = Ldtx_Workspace_V4_VfxSourceComponent()
    videoInput.internalID = 1
    videoInput.displayName = "Camera"
    var inputWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    inputWrapper.videoComponent = .vfxSource(videoInput)
    var wrapper = Ldtx_Workspace_V4_VisionWrapper()
    wrapper.vision = .ocrVision(vision)
    try runtime.editDefinition {
      $0.videoComponents = [inputWrapper]
      $0.visions = [wrapper]
    }

    expectEqual(runtime.visionFeatureContext.vision(42), vision)
  }

  @Test("LUB-1052: opens a package while model edits remain in memory")
  func opensV4PackageWithoutSavingRuntimeEdits() throws {
    let rootURL = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Unite.ldtxworkspace")
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture)
    let programID = try runtime.addProgram(displayName: "Main")

    try WorkspaceBundleWriterV4().write(runtime.workspace, to: packageURL)
    runtime.persistenceCoordinator.setDocumentURL(packageURL)
    expectEqual(runtime.url, packageURL)

    let reopened = try makeRuntime(capture: capture)
    try reopened.persistenceCoordinator.open(at: packageURL)
    expectEqual(reopened.definition.programs.map(\.displayName), ["Main"])
    expectEqual(reopened.selectedProgramInternalID, programID)
  }

  @Test("LUB-1052: installs the selected V4 Program directly into both runtimes")
  func installsSelectedProgramIntoRuntimes() throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture)
    let programID = try runtime.addProgram(displayName: "Main")
    let landscape = ProgramRuntime(
      captureSessionCoordinator: capture,
      scheduler: ManualProgramRuntimeScheduler())
    let portrait = ProgramRuntime(
      captureSessionCoordinator: capture,
      scheduler: ManualProgramRuntimeScheduler())
    runtime.installRuntimes(landscape: landscape, portrait: portrait)
    runtime.selectedProgramInternalID = programID

    expectEqual(landscape.programState.read { $0?.videoLayerProgramName }, "v4-\(programID)")
    expectEqual(portrait.programState.read { $0?.videoLayerProgramName }, "v4-\(programID)")
  }

  @Test("LUB-1052: selects the next Program after removing the current V4 Program")
  func selectsNextProgramAfterRemovingCurrentProgram() throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture)
    let first = try runtime.addProgram(displayName: "First")
    let second = try runtime.addProgram(displayName: "Second")
    runtime.selectedProgramInternalID = first

    try runtime.removeProgram(internalID: first)

    expectEqual(runtime.selectedProgramInternalID, second)
  }

  @Test("LUB-1052: keeps unsaved physical camera assignments in the V4 runtime")
  func keepsUnsavedPhysicalCameraAssignmentsInRuntime() throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let box = WorkspaceBox(cleanWorkspace(displayName: "Unite"))
    let suite = "WorkspaceRuntimeAssignments.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/tmp/WorkspaceWindowRuntimeTests-\(UUID()).ldtxworkspace")
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: { try box.replace($0) }, url: url)
    let windowRuntime = WorkspaceWindowRuntime(
      persistence: coordinator, captureSessionCoordinator: capture,
      physicalDeviceIDs: { appletData.physicalDeviceIDsByResourceInternalID },
      localState: { appletData.state(for: url) },
      selectProgram: { internalID in
        appletData.updateState(for: url) { $0.selectedProgramInternalID = internalID }
      })
    let videoComponentID = try windowRuntime.addVFXSource(displayName: "Camera")
    let programID = try windowRuntime.addProgram(displayName: "Main")
    try windowRuntime.setVideoLayerOrder(
      [videoComponentID], forProgramInternalID: programID, target: .landscape)
    let programRuntime = ProgramRuntime(
      captureSessionCoordinator: capture,
      scheduler: ManualProgramRuntimeScheduler())
    windowRuntime.installRuntimes(
      landscape: programRuntime,
      portrait: ProgramRuntime(
        captureSessionCoordinator: capture,
        scheduler: ManualProgramRuntimeScheduler()))
    windowRuntime.selectedProgramInternalID = programID

    appletData.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "camera-id"), for: videoComponentID)
    windowRuntime.updateRuntimes()

    expectEqual(
      appletData.physicalDeviceID(for: videoComponentID), .avCaptureDevice(uniqueID: "camera-id"))
    expectEqual(
      programRuntime.programState.read { $0?.cameraIDsByInputKey },
      ["v4-\(videoComponentID)": "camera-id"])
  }

  @Test("LUB-1052: reports a failed Canvas projection once instead of dropping it")
  func reportsFailedCanvasProjectionOnce() throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let box = WorkspaceBox(cleanWorkspace(displayName: "Unite"))
    let url = URL(fileURLWithPath: "/tmp/WorkspaceWindowRuntimeTests-\(UUID()).ldtxworkspace")
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: { try box.replace($0) }, url: url)
    let windowRuntime = WorkspaceWindowRuntime(
      persistence: coordinator, captureSessionCoordinator: capture)
    _ = try windowRuntime.addProgram(displayName: "Main")
    windowRuntime.installRuntimes(
      landscape: ProgramRuntime(
        captureSessionCoordinator: capture, scheduler: ManualProgramRuntimeScheduler()),
      portrait: ProgramRuntime(
        captureSessionCoordinator: capture, scheduler: ManualProgramRuntimeScheduler()))
    var workspace = coordinator.workspace
    workspace.definition.canvasConfiguration?.landscapeProfileID = "unsupported-profile"
    try coordinator.adoptRuntimeWorkspace(workspace)

    windowRuntime.updateRuntimes()
    windowRuntime.updateRuntimes()
    var reported: [String] = []
    windowRuntime.projectionFailureHandler = { reported.append($0.localizedDescription) }
    windowRuntime.updateRuntimes()

    expectEqual(reported.count, 1)
  }

  @Test("LUB-1052: uses local state at the document-provided URL")
  func usesLocalStateAtDocumentProvidedURL() throws {
    let rootURL = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let suiteName = "WorkspaceWindowRuntimeTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let capture = WorkspaceCaptureSessionCoordinator()
    let box = WorkspaceBox(cleanWorkspace(displayName: "Unite"))
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let originalURL = URL(
      fileURLWithPath: "/tmp/WorkspaceWindowRuntimeTests-\(UUID()).ldtxworkspace")
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: { try box.replace($0) },
      url: originalURL)
    let runtime = WorkspaceWindowRuntime(
      persistence: coordinator,
      captureSessionCoordinator: capture,
      physicalDeviceIDs: { appletData.physicalDeviceIDsByResourceInternalID },
      localState: { coordinator.url.map { appletData.state(for: $0) } ?? .init() })
    let videoComponentID = try runtime.addVFXSource(displayName: "Camera")
    appletData.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "camera-id"), for: videoComponentID)

    let destination = rootURL.appendingPathComponent("Unite.ldtxworkspace")
    appletData.copyState(from: originalURL, to: destination)
    runtime.persistenceCoordinator.setDocumentURL(destination)

    expectEqual(
      appletData.physicalDeviceID(for: videoComponentID), .avCaptureDevice(uniqueID: "camera-id"))
    expectEqual(
      appletData.physicalDeviceID(for: videoComponentID), .avCaptureDevice(uniqueID: "camera-id"))
  }

  @Test("LUB-1026: rejects V4 recording before a Program is selected")
  func rejectsRecordingWithoutASelectedProgram() async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture)
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)

    await recording.start()

    expectEqual(recording.state, .failed("Select a Program before starting recording."))
  }

  @Test("LUB-1026: retries V4 recording after correcting its validation")
  func retriesRecordingAfterCorrectingValidation() async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture)
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    await recording.start()
    let programID = try runtime.addProgram(displayName: "Main")
    runtime.selectedProgramInternalID = programID

    await recording.start()

    expectEqual(
      recording.state, .failed("Enable recording or streaming in Output settings."))
  }

  @Test("LUB-1052: does not start V4 YouTube output without a selected Program runtime")
  func rejectsYouTubeOutputWithoutARuntime() async throws {
    let capture = WorkspaceCaptureSessionCoordinator()
    let runtime = try makeRuntime(capture: capture, youtubeEnabled: true)
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    runtime.selectedProgramInternalID = try runtime.addProgram(displayName: "Main")

    await recording.start()

    expectEqual(recording.state, .failed("The selected Program runtime is unavailable."))
  }

  @Test("LUB-1026: joins concurrent recording-stop requests")
  func joinsConcurrentRecordingStops() async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    recording.state = .recording
    var transitions: [WorkspaceRecordingState] = []
    recording.stateDidChange = { transitions.append($0) }

    async let first: Void = recording.stop()
    async let second: Void = recording.stop()
    await first
    await second

    expectEqual(transitions, [.stopping, .idle])
    expectEqual(recording.state, .idle)
  }

  @Test("LUB-1026: pause finalizes output and permits a new start")
  func pausesAndRestartsOutput() async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    recording.state = .recording
    var transitions: [WorkspaceRecordingState] = []
    recording.stateDidChange = { transitions.append($0) }
    async let first: Void = recording.pause()
    async let second: Void = recording.pause()
    await first
    await second
    expectEqual(transitions, [.pausing, .paused])
    expectTrue(!recording.isRecording)
    await recording.start()
    expectEqual(recording.state, .failed("Select a Program before starting recording."))
    recording.state = .paused
    await recording.stop()
    expectEqual(recording.state, .idle)
  }

  @Test("LUB-1026: stop joins Pause finalization and leaves the session idle")
  func stopsWhilePausing() async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    recording.state = .recording
    var stopTask: Task<Void, Never>?
    recording.stateDidChange = { value in
      if value == .pausing {
        stopTask = Task { @MainActor in await recording.stop() }
      }
    }
    await recording.pause()
    await stopTask?.value
    expectEqual(recording.state, .idle)
  }

  @Test("LUB-1026: stopping preserves an output failure")
  func preservesOutputFailure() async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    recording.state = .failed("Output failed")
    await recording.pause()
    expectEqual(recording.state, .failed("Output failed"))
    await recording.stop()
    expectEqual(recording.state, .failed("Output failed"))
  }

  @Test("LUB-1026: Preserves failures reported during finalization", arguments: [false, true])
  func preservesFailuresReportedDuringFinalization(pausing: Bool) async throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let recording = WorkspaceV4RecordingSession(windowRuntime: runtime)
    recording.state = .recording
    var failureTask: Task<Void, Never>?
    var transitions: [WorkspaceRecordingState] = []
    recording.stateDidChange = { state in
      transitions.append(state)
      if state == .pausing || state == .stopping {
        failureTask = Task { @MainActor in
          await recording.fail(
            NSError(
              domain: "ShutdownTest", code: 1,
              userInfo: [NSLocalizedDescriptionKey: "Encoder shutdown failed"]))
        }
      }
    }
    if pausing { await recording.pause() } else { await recording.stop() }
    await failureTask?.value
    expectEqual(recording.state, .failed("Encoder shutdown failed"))
    expectEqual(transitions, [pausing ? .pausing : .stopping, .failed("Encoder shutdown failed")])
  }

  @Test("LUB-1052: A Vision that Dynamic Text refers to cannot be removed")
  func visionReferencedByDynamicTextCannotBeRemoved() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let source = try runtime.addVFXSource(displayName: "Camera")
    let vision = try runtime.addOcrVision(displayName: "OCR", videoComponentInternalID: source)
    let content = NSAttributedString(
      attachment: try LDTXVariableReference(id: String(vision), sel: "text").attachment())
    let rtfd = try LDTXRichTextDocument(content).rtfd
    var text = try WorkspaceResourceFactory.makeDynamicText(id: source + 100, name: "Text")
    guard case .dynamicText(var component) = text.videoComponent else {
      Issue.record("Missing dynamic text")
      return
    }
    component.rtfdDocument = rtfd
    text.videoComponent = .dynamicText(component)
    try runtime.editDefinition { $0.videoComponents.append(text) }
    let before = runtime.definition

    #expect(throws: WorkspaceRuntimeError.resourceInUse(vision)) {
      try runtime.removeVision(internalID: vision)
    }
    expectEqual(runtime.definition, before)
  }

  @Test("LUB-1052: Referenced components require explicit reference removal")
  func referencedComponentsRequireExplicitReferenceRemoval() throws {
    let runtime = try makeRuntime(capture: WorkspaceCaptureSessionCoordinator())
    let source = try runtime.addVFXSource(displayName: "Camera")
    let program = try runtime.addProgram(displayName: "Main")
    try runtime.setVideoLayerOrder([source], forProgramInternalID: program, target: .landscape)
    #expect(throws: WorkspaceRuntimeError.resourceInUse(source)) {
      try runtime.removeVideoComponent(internalID: source)
    }
    try runtime.setVideoLayerOrder([], forProgramInternalID: program, target: .landscape)
    let vision = try runtime.addOcrVision(displayName: "OCR", videoComponentInternalID: source)
    #expect(throws: WorkspaceRuntimeError.resourceInUse(source)) {
      try runtime.removeVideoComponent(internalID: source)
    }
    try runtime.removeVision(internalID: vision)
    let classifierID = source + 1
    try runtime.editDefinition {
      let index = $0.videoComponents.firstIndex { $0.internalID == source }!
      guard case .vfxSource(var component) = $0.videoComponents[index].videoComponent else {
        Issue.record("Missing VFX source")
        return
      }
      component.deviceWidth = 1920
      component.deviceHeight = 1080
      $0.videoComponents[index].videoComponent = .vfxSource(component)
      $0.visions.append(
        .with {
          $0.vision = .ldtxSceneDetectorVision(
            .with {
              $0.internalID = classifierID
              $0.displayName = "Classifier"
              $0.videoComponentInternalID = source
            })
        })
    }
    let before = runtime.definition
    #expect(throws: WorkspaceRuntimeError.resourceInUse(source)) {
      try runtime.removeVideoComponent(internalID: source)
    }
    expectEqual(runtime.definition, before)
    try runtime.removeVision(internalID: classifierID)
    try runtime.editDefinition {
      var canvas = $0.canvasConfiguration ?? .init()
      canvas.ptsMasterVfxSourceInternalID = source
      $0.canvasConfiguration = canvas
    }
    #expect(throws: WorkspaceRuntimeError.resourceInUse(source)) {
      try runtime.removeVideoComponent(internalID: source)
    }
    try runtime.editDefinition { $0.canvasConfiguration?.ptsMasterVfxSourceInternalID = nil }
    try runtime.removeVideoComponent(internalID: source)
    expectTrue(runtime.definition.videoComponents.isEmpty)
  }

  private final class WorkspaceBox {
    var workspace: WorkspaceV4Bundle
    init(_ workspace: WorkspaceV4Bundle) {
      self.workspace = workspace
    }
    func replace(_ value: WorkspaceV4Bundle) throws {
      try WorkspaceBundleValidatorV4.validate(value)
      workspace = value
    }
  }

  private func makeRuntime(
    capture: WorkspaceCaptureSessionCoordinator, youtubeEnabled: Bool = false
  ) throws -> WorkspaceWindowRuntime {
    var workspace = cleanWorkspace(displayName: "Unite")
    workspace.outputSettings.youtubeEnabled = youtubeEnabled
    let box = WorkspaceBox(workspace)
    var localState = WorkspaceLocalState()
    let coordinator = WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: { try box.replace($0) },
      url: URL(fileURLWithPath: "/tmp/WorkspaceWindowRuntimeTests-\(UUID()).ldtxworkspace"))
    return WorkspaceWindowRuntime(
      persistence: coordinator, captureSessionCoordinator: capture,
      localState: { localState },
      selectProgram: { localState.selectedProgramInternalID = $0 })
  }

  private func cleanWorkspace(displayName: String) -> WorkspaceV4Bundle {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.displayName = displayName
    definition.canvasConfiguration = .with {
      $0.landscapeProfileID = "sdr-landscape-1080p60"
      $0.portraitProfileID = "sdr-portrait-1080p60"
      $0.frameRate = 60
      $0.landscapeVideoBitRate = 6_000_000
      $0.portraitVideoBitRate = 6_000_000
    }
    let outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 = .with {
      $0.youtubeSettings = .with {
        $0.ingestMode = .landscapeRtmps
      }
    }
    return WorkspaceV4Bundle(
      definition: definition, preferences: .init(), outputSettings: outputSettings)
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
