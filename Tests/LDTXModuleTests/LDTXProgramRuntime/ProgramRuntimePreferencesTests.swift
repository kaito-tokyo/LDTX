// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXProgramRuntime
import Testing

@Suite(.tags(.hard))
struct ProgramRuntimePreferencesUnitTestSuite {
  @Test("LUB-1052: Shared program state publishes a revisioned runtime projection")
  func sharedProgramStatePublishesARevisionedRuntimeProjection() throws {
    let state = ProgramRuntimeState()
    let initialRevision = state.opaqueRevisionID
    state.replace(with: runtimeConfiguration(componentName: "First"))

    expectEqual(state.read { $0?.composite.steps.first?.name }, "First")
    let firstRevision = state.opaqueRevisionID
    expectEqual(firstRevision, initialRevision + 1)

    state.replace(with: runtimeConfiguration(componentName: "First"))
    expectEqual(state.opaqueRevisionID, firstRevision)

    state.replace(with: runtimeConfiguration(componentName: "Second"))
    expectEqual(state.read { $0?.composite.steps.first?.name }, "Second")
    expectEqual(state.opaqueRevisionID, firstRevision + 1)
  }

  @Test("LUB-1052: Shared program state preserves runtime values without serialization")
  func sharedProgramStatePreservesRuntimeValuesWithoutSerialization() throws {
    var configuration = runtimeConfiguration(componentName: "Clock")
    var clock = TextOverlayComponent(
      destinationX: 0.3, destinationY: 0.4,
      destinationWidth: 0.5, destinationHeight: 0.6,
      showsSeconds: false, uses24HourTime: false
    )
    clock.outlines = [
      ClockTextOutline(thickness: 1, color: "#000000"),
      ClockTextOutline(thickness: 2, color: "#ffffff"),
      ClockTextOutline(thickness: 3, color: "#ff0000"),
    ]
    configuration.composite.steps = [
      CompositeProgramStep(id: "Clock", component: .textOverlay(clock)),
      CompositeProgramStep(id: "Clock", component: .testPattern),
    ]
    configuration.audioChannels = [ProgramAudioChannel(component: .silentAudio)]
    configuration.outputProfile = configuration.outputProfile.withVideoBitRate(12_345_678)
    let state = ProgramRuntimeState(configuration: configuration)
    let stored = try require(state.read { $0 })
    expectEqual(stored.composite.steps, [configuration.composite.steps[0]])
    expectEqual(stored.composite.audioChannels, configuration.audioChannels)
    expectEqual(stored.audioChannels, configuration.audioChannels)
    expectEqual(stored.outputProfile, configuration.outputProfile)
  }

  @Test("LUB-1052: Output profile only updates replace the runtime configuration")
  func outputProfileOnlyUpdatesReplaceTheRuntimeConfiguration() throws {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    var configuration = runtimeConfiguration(componentName: "Camera")
    runtime.updateProgram(configuration)
    let revision = runtime.programState.opaqueRevisionID

    configuration.outputProfile = configuration.outputProfile.withVideoBitRate(12_345_678)
    runtime.updateProgram(configuration)

    let stored = try require(runtime.programState.read { $0 })
    expectEqual(stored.outputProfile, configuration.outputProfile)
    expectEqual(runtime.programState.opaqueRevisionID, revision + 1)
    runtime.updateProgram(configuration)
    expectEqual(runtime.programState.opaqueRevisionID, revision + 1)
  }

  @Test("LUB-1052: Output consumption does not freeze or replace the shared program")
  func outputConsumptionDoesNotFreezeOrReplaceTheSharedProgram() throws {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    runtime.updateProgram(runtimeConfiguration(componentName: "Before Output"))
    runtime.beginOutput()
    runtime.updateProgram(runtimeConfiguration(componentName: "During Output"))

    expectEqual(runtime.programState.read { $0?.composite.steps.first?.name }, "During Output")
    runtime.endOutput()
  }

  @Test("LUB-1052: Workspace preferences state is shared by every program runtime")
  func workspacePreferencesStateIsSharedByEveryProgramRuntime() {
    let preferencesState = ProgramPreferencesState()
    let first = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
      programPreferencesState: preferencesState
    )
    let second = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator(),
      programPreferencesState: preferencesState
    )

    first.updateProgramPreferences(
      ProgramPreferences(videoHiddenByInputDeviceName: ["Camera": true])
    )

    expectTrue(first.programPreferencesState === second.programPreferencesState)
    expectTrue(second.programPreferencesState.read { $0.isVideoHidden(inputDeviceName: "Camera") })
  }

  @Test("LUB-1052: Visibility updates do not rebuild the video input pipeline")
  func visibilityUpdatesDoNotRebuildTheVideoInputPipeline() throws {
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let initialPipelineID = try require(renderer.videoPipelineIDForTesting)

    renderer.updateProgramPreferences(
      ProgramPreferences(videoHiddenByInputDeviceName: ["Camera": true])
    )
    expectEqual(renderer.videoPipelineIDForTesting, initialPipelineID)

    renderer.updateProgramPreferences(
      ProgramPreferences(videoHiddenByInputDeviceName: ["Camera": false])
    )
    expectEqual(renderer.videoPipelineIDForTesting, initialPipelineID)
  }

  @Test("LUB-1052: Hidden layers are removed from composition including camera inputs")
  func hiddenLayersAreRemovedFromCompositionIncludingCameraInputs() {
    let composite = CompositeProgramDefinition(steps: [
      CompositeProgramStep(id: "Camera", component: .inputCameraDevice(InputDeviceComponent())),
      CompositeProgramStep(id: "Solid", component: .fillSolidColor(FillSolidColorComponent())),
      CompositeProgramStep(
        id: "Linear", component: .fillLinearGradient(FillLinearGradientComponent())),
      CompositeProgramStep(
        id: "Radial", component: .fillRadialGradient(FillRadialGradientComponent())),
      CompositeProgramStep(
        id: "Conic", component: .fillConicGradient(FillConicGradientComponent())),
      CompositeProgramStep(id: "Clock", component: .textOverlay(TextOverlayComponent())),
      CompositeProgramStep(id: "Pattern", component: .testPattern),
    ])
    let hiddenLayers = composite.steps.map {
      VideoLayerPreference(componentName: $0.name, isHidden: true)
    }
    let preferences = ProgramPreferences(videoLayersByProgramName: [
      "Main": hiddenLayers,
      "Other": [VideoLayerPreference(componentName: "Camera", isHidden: false)],
    ])

    let main = compositeApplyingVideoLayerVisibility(
      composite,
      preferences: preferences,
      programName: "Main"
    )
    let other = compositeApplyingVideoLayerVisibility(
      composite,
      preferences: preferences,
      programName: "Other"
    )

    expectTrue(main.steps.isEmpty)
    expectEqual(other.steps, composite.steps)
  }

  @Test("LUB-1052: Destination updates do not replace the input pipeline state")
  func destinationUpdatesDoNotReplaceTheInputPipelineState() {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let initial = runtimeConfiguration(componentName: "Camera", destinationX: 0)
    runtime.updateProgram(initial)
    let pipelineRevision = runtime.programState.opaqueRevisionID
    let destinationRevision = runtime.programDestinationState.opaqueRevisionID

    runtime.updateProgram(runtimeConfiguration(componentName: "Camera", destinationX: 120))

    expectEqual(runtime.programState.opaqueRevisionID, pipelineRevision)
    expectEqual(runtime.programDestinationState.opaqueRevisionID, destinationRevision + 1)
    expectEqual(runtime.programDestinationState.destination(forStepNamed: "Camera")?.x, 120)
  }

  @Test("LUB-1052: Duplicate destination step names use the first destination")
  func duplicateDestinationStepNamesUseTheFirstDestination() {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let privateName = "ISSUE220_PRIVATE_STEP_患者名_OCR"
    var configuration = runtimeConfiguration(componentName: privateName, destinationX: 120)
    configuration.composite.steps.append(
      CompositeProgramStep(
        id: privateName,
        component: .inputCameraDevice(InputDeviceComponent(destinationX: 240))
      )
    )

    runtime.updateProgram(configuration)

    expectEqual(runtime.programDestinationState.destination(forStepNamed: privateName)?.x, 120)
    expectEqual(runtime.programState.read { $0?.composite.steps.count }, 1)
  }

  @Test(
    "LUB-1052: Destination updates apply clock placement without replacing input pipeline state")
  func destinationUpdatesApplyClockPlacementWithoutReplacingInputPipelineState() throws {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    var initial = runtimeConfiguration(componentName: "Camera")
    initial.composite.steps = [
      CompositeProgramStep(
        id: "Clock",
        component: .textOverlay(TextOverlayComponent(destinationX: 0.1, destinationY: 0.2))
      )
    ]
    runtime.updateProgram(initial)
    let pipelineRevision = runtime.programState.opaqueRevisionID

    var updated = initial
    updated.composite.steps[0].component = .textOverlay(
      TextOverlayComponent(
        destinationX: 0.3,
        destinationY: 0.4,
        destinationWidth: 0.5,
        destinationHeight: 0.6
      ))
    runtime.updateDestinations(from: updated.composite)

    let applied = runtime.programDestinationState.applying(to: initial.composite)
    let component = try require(applied.steps.first?.component)
    guard case .textOverlay(let clock) = component else {
      Issue.record("Expected Clock")
      return
    }
    expectEqual(runtime.programState.opaqueRevisionID, pipelineRevision)
    expectEqual(clock.destinationX, 0.3)
    expectEqual(clock.destinationY, 0.4)
    expectEqual(clock.destinationWidth, 0.5)
    expectEqual(clock.destinationHeight, 0.6)
  }

  private func runtimeConfiguration(
    componentName: String,
    destinationX: Float = 0
  ) -> ProgramRuntimeConfiguration {
    ProgramRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(
          id: componentName,
          component: .inputCameraDevice(
            InputDeviceComponent(destinationX: destinationX)
          )
        )
      ]),
      audioChannels: [],
      canvasWidth: 320,
      canvasHeight: 180,
      outputWidth: 320,
      outputHeight: 180,
      frameRate: 60,
      timeSeconds: 0,
      videoPTSMasterCameraID: nil,
      cameraIDsByInputKey: [:],
      cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: []
    )
  }
}
