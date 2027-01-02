// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRichText
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
import Testing

@MainActor
@Suite("Version 4 Workspace render graph", .tags(.easy))
struct WorkspaceV4RenderGraphUnitTestSuite {
  @Test("LUB-1087: Unselected screen captures keep their layer order without obscuring the Program")
  func unselectedScreenCaptures() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = 1 }]
    definition.videoComponents = [
      .with { $0.videoComponent = .screenCaptureVideo(.with { $0.internalID = 2 }) },
      .with { $0.videoComponent = .directScreenCaptureVideo(.with { $0.internalID = 3 }) },
    ]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [2, 3]
    let canvas = try WorkspaceProgramCanvasSnapshot(
      definition: definition, preferences: preferences, programInternalID: 1, target: .landscape)
    let graph = try WorkspaceV4RenderGraph(definition: definition, canvas: canvas)
    expectEqual(graph.composite.steps.map(\.name), ["v4-3", "v4-2"])
    guard case .inputCameraDevice(let direct) = graph.composite.steps.first?.component,
      case .inputCameraDevice(let layer) = graph.composite.steps.last?.component
    else {
      Issue.record("Expected two NV12 inputs")
      return
    }
    expectTrue(direct.inputDeviceID == nil)
    expectTrue(layer.inputDeviceID == nil)
    let config = try WorkspaceV4RenderGraph.runtimeConfiguration(
      definition: definition, canvas: canvas, timeSeconds: 0)
    expectEqual(config.screenCaptureIDsByInputKey, ["v4-2": 2, "v4-3": 3])
    expectTrue(config.cameraIDsByInputKey.isEmpty)
    expectTrue(config.videoPTSMasterCameraID == nil)
    expectTrue(config.audioChannels.isEmpty)
  }

  @Test("LUB-1072: An unavailable layer explains how to recover without speaking internal IDs")
  func missingLayerDescription() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = 1 }]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [12345]
    let canvas = try WorkspaceProgramCanvasSnapshot(
      definition: definition, preferences: preferences, programInternalID: 1, target: .landscape)
    do {
      _ = try WorkspaceV4RenderGraph(definition: definition, canvas: canvas)
      Issue.record("Expected an unavailable layer")
    } catch {
      expectEqual(error as? WorkspaceV4RenderGraphError, .missingVideoLayer(12345))
      expectTrue(error.localizedDescription.contains("Save the Workspace"))
      expectTrue(!error.localizedDescription.contains("12345"))
    }
  }

  @Test("LUB-1064: Audio channels report an Audio Input Device without an internal ID")
  func audioChannelsReportDeviceWithoutID() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [.with { $0.internalID = 7 }, .init()]
    let (channels, reports) = collectingMissingInternalIDs {
      WorkspaceV4RenderGraph.audioChannels(definition)
    }
    expectEqual(channels.map(\.name), ["v4-7"])
    expectEqual(reports, ["Audio Input Device"])
  }

  @Test("LUB-1072: Monitor configuration does not require programs")
  func monitorConfigurationDoesNotRequirePrograms() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [.with { $0.internalID = 7 }]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelGainsDecibels[7] = .with { $0.set(num: -120, den: 10) }
    preferences.landscapeProgramPreferences[99] = .with {
      $0.audioChannelMuted[7] = true
      $0.audioMasterVolumeDecibels = .with { $0.set(num: -600, den: 10) }
    }
    let channels = WorkspaceV4RenderGraph.audioChannels(definition)
    expectEqual(channels.map(\.name), ["v4-7"])
    let monitor = WorkspaceV4RenderGraph.monitorPreferences(
      definition: definition, preferences: preferences, volumeDecibels: -6)
    expectEqual(
      monitor.audioChannelGainsByName["v4-7"],
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -12))
    expectEqual(monitor.masterVolume, ProgramPreferences.linearAudioChannelGain(fromDecibels: -6))
    expectTrue(monitor.audioMutedByInputDeviceName.isEmpty)
    definition.programs = [.with { $0.internalID = 100 }]
    expectEqual(WorkspaceV4RenderGraph.audioChannels(definition).map(\.name), channels.map(\.name))
  }

  @Test("Web Widgets that capture audio are audio sources")
  func audioCapturingWebWidgetsAreAudioSources() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [.with { $0.internalID = 7 }]
    definition.videoComponents = [Int64(31), 32].map { id in
      .with {
        $0.videoComponent = .webWidget(
          .with {
            $0.internalID = id
            $0.url = "https://example.com/widget"
            $0.viewportWidth = 320
            $0.viewportHeight = 180
            if id == 31 { $0.capturesAudio = true }
          })
      }
    }
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelGainsDecibels[31] = .with { $0.set(num: -60, den: 10) }

    let channels = WorkspaceV4RenderGraph.audioChannels(definition)
    expectEqual(channels.map(\.name), ["v4-7", "v4-31"])
    expectEqual(
      channels.last?.component,
      .webWidget(WebWidgetAudioChannelComponent(widgetName: "v4-31")))
    expectEqual(WorkspaceV4RenderGraph.audioCapturingWebWidgetIDs(definition), [31])
    let monitor = WorkspaceV4RenderGraph.monitorPreferences(
      definition: definition, preferences: preferences, volumeDecibels: 0)
    expectEqual(
      monitor.audioChannelGainsByName["v4-31"],
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -6))
    let components = WorkspaceV4RenderGraph.webWidgetComponents(definition)
    expectTrue(components["v4-31"]?.capturesAudio == true)
    expectTrue(components["v4-32"]?.capturesAudio == false)
  }

  @Test("LUB-1072: Distinguishes missing and zero scale") func distinguishesMissingAndZeroScale()
    throws
  {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    var component = Ldtx_Workspace_V4_VideoComponentWrapper()
    component.videoComponent = .testPattern(.with { $0.internalID = 2 })
    definition.videoComponents = [component]
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 1
    definition.programs = [program]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [2]
    func graph() throws -> WorkspaceV4RenderGraph {
      try WorkspaceV4RenderGraph(
        definition: definition,
        canvas:
          WorkspaceProgramCanvasSnapshot(
            definition: definition, preferences: preferences,
            programInternalID: 1, target: .landscape))
    }
    try expectEqual(graph().layerPreferences.first?.destinationScaleX, 1)
    preferences.landscapeProgramPreferences[1, default: .init()]
      .videoLayerTransforms[2, default: .init()].scaleX = .with {
        $0.num = 0
        $0.den = 1
      }
    try expectEqual(graph().layerPreferences.first?.destinationScaleX, 0)
  }

  @Test("LUB-1072: Keeps translations outside the canvas as coordinates")
  func keepsOutOfCanvasTranslations() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    var component = Ldtx_Workspace_V4_VideoComponentWrapper()
    component.videoComponent = .vfxSource(.with { $0.internalID = 2 })
    definition.videoComponents = [component]
    definition.programs = [.with { $0.internalID = 1 }]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerInternalIds = [2]
    preferences.landscapeProgramPreferences[1, default: .init()].videoLayerTransforms[2] = .with {
      $0.translationX = .with { $0.set(num: -480, den: 1920) }
      $0.translationY = .with { $0.set(num: 1620, den: 1080) }
    }
    let graph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences,
        programInternalID: 1, target: .landscape))
    expectEqual(graph.layerPreferences.first?.destinationX, -0.25)
    expectEqual(graph.layerPreferences.first?.destinationY, 1.5)
    guard case .inputCameraDevice(let input) = graph.composite.steps.first?.component else {
      Issue.record("Expected a VFX Source step")
      return
    }
    expectEqual(input.destinationX, -480)
    expectEqual(input.destinationY, 1620)
  }

  @Test("LUB-1072: Clock font size is independent of the target canvas", arguments: [false, true])
  func preservesClockDimensions(explicitFontSize: Bool) throws {
    var clock = Ldtx_Workspace_V4_ClockComponent()
    clock.internalID = 1
    if explicitFontSize { clock.fontSize = .with { $0.set(num: 48, den: 1) } }
    clock.foregroundExtendedSrgbColor = .with {
      $0.red = 0.25
      $0.green = 0.5
      $0.blue = 1
      $0.alpha = 0.75
    }
    var wrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    wrapper.videoComponent = .clock(clock)
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [program]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .with { $0.videoLayerInternalIds = [1] }
    preferences.portraitProgramPreferences[7] = .with { $0.videoLayerInternalIds = [1] }
    definition.videoComponents = [wrapper]
    for target in [WorkspaceCanvasTarget.landscape, .portrait] {
      let canvas = try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: target)
      let graph = try WorkspaceV4RenderGraph(definition: definition, canvas: canvas)
      guard case .textOverlay(let value) = graph.composite.steps.first?.component else {
        Issue.record("Clock component missing")
        return
      }
      expectEqual(value.fontSize, 48)
      expectEqual(value.destinationWidth, 1)
      expectEqual(value.destinationHeight, 1)
      expectTrue(
        value.foregroundRed == 0.25 && value.foregroundGreen == 0.5
          && value.foregroundBlue == 1 && value.foregroundAlpha == 0.75)
    }
  }

  @Test("LUB-1072: resolves independent canvas snapshots without sharing preferences")
  func resolvesCanvasSnapshots() throws {
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [program]
    definition.canvasConfiguration = .with {
      $0.landscapeVideoBitRate = 8_000_000
      $0.portraitVideoBitRate = 4_000_000
      $0.frameRate = 30
    }
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .init()
    preferences.landscapeProgramPreferences[7, default: .init()].videoLayerInternalIds = [1, 2]
    preferences.portraitProgramPreferences[7, default: .init()].videoLayerInternalIds = [2, 1]
    preferences.landscapeProgramPreferences[7]?.videoLayerHidden[1] = true
    let landscape = try WorkspaceProgramCanvasSnapshot(
      definition: definition, preferences: preferences, programInternalID: 7, target: .landscape)
    let portrait = try WorkspaceProgramCanvasSnapshot(
      definition: definition, preferences: preferences, programInternalID: 7, target: .portrait)
    expectEqual(landscape.layerIDs, [1, 2])
    expectEqual(portrait.layerIDs, [2, 1])
    expectEqual(landscape.preferences.videoLayerHidden[1], true)
    expectTrue(portrait.preferences.videoLayerHidden.isEmpty)
    expectEqual(landscape.outputProfile.width, 1920)
    expectEqual(portrait.outputProfile.height, 1920)
    expectEqual(landscape.outputProfile.videoBitRate, 8_000_000)
    expectEqual(portrait.outputProfile.videoBitRate, 4_000_000)
    expectTrue(landscape.frameRate == 30 && portrait.frameRate == 30)
  }

  @Test("LUB-1072: canvases without a bit rate use the default", arguments: [nil, 0] as [UInt32?])
  func canvasesWithoutBitRateUseDefault(bitRate: UInt32?) throws {
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [program]
    definition.canvasConfiguration = .with {
      $0.landscapeVideoBitRate = bitRate
      $0.portraitVideoBitRate = bitRate
    }
    for target in [WorkspaceCanvasTarget.landscape, .portrait] {
      let canvas = try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: .init(), programInternalID: 7, target: target)
      expectEqual(canvas.outputProfile.videoBitRate, 17_000_000)
    }
  }

  @Test("LUB-1072: projects V4 layer IDs and transforms directly for rendering")
  func projectsV4RenderGraph() throws {
    var video = Ldtx_Workspace_V4_VfxSourceComponent()
    video.internalID = 11
    var input = Ldtx_Workspace_V4_VideoComponentWrapper()
    input.videoComponent = .vfxSource(video)
    var audio = Ldtx_Workspace_V4_AudioInputDevice()
    audio.internalID = 12
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [program]
    definition.videoComponents = [input]
    definition.audioDevices = [audio]
    var transform = Ldtx_Workspace_V4_BasicTransform()
    transform.translationX = .with {
      $0.num = 1
      $0.den = 4
    }
    transform.translationY = .with {
      $0.num = 1
      $0.den = 2
    }
    transform.scaleX = .with {
      $0.num = 3
      $0.den = 4
    }
    transform.scaleY = .with {
      $0.num = 3
      $0.den = 5
    }
    var preference = Ldtx_Workspace_V4_ProgramPreferences()
    var portraitPreference = Ldtx_Workspace_V4_ProgramPreferences()
    preference.videoLayerTransforms = [11: transform]
    preference.audioMasterVolumeDecibels = .with {
      $0.num = -16
      $0.den = 5
    }
    // The deprecated per-Program mute no longer reaches the runtime.
    preference.audioChannelMuted = [12: false]
    portraitPreference.audioMasterVolumeDecibels = .with {
      $0.num = -91
      $0.den = 10
    }
    portraitPreference.audioChannelMuted = [12: true]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.audioChannelGainsDecibels = [
      12: .with {
        $0.num = -123
        $0.den = 10
      }
    ]
    preferences.setAudioChannel(12, joins: false, mix: .landscape)
    preference.videoLayerInternalIds = [11]
    preferences.landscapeProgramPreferences = [7: preference]
    portraitPreference.videoLayerInternalIds = [11]
    preferences.portraitProgramPreferences = [7: portraitPreference]

    let graph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape))

    expectEqual(graph.composite.steps.map(\.name), ["v4-11"])
    expectEqual(graph.layerPreferences.first?.destinationX, 0.25)
    expectEqual(graph.layerPreferences.first?.destinationScaleY, 0.6)
    expectEqual(graph.composite.audioChannels.map(\.name), ["v4-12"])
    expectEqual(
      graph.audioPreferences.masterVolume,
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -3.2))
    expectEqual(
      graph.audioPreferences.audioChannelGainsByName["v4-12"],
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -12.3))
    expectEqual(graph.audioPreferences.audioMutedByInputDeviceName["v4-12"], true)

    let portraitGraph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .portrait))
    expectEqual(
      portraitGraph.audioPreferences.masterVolume,
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -9.1))
    expectEqual(
      portraitGraph.audioPreferences.audioChannelGainsByName["v4-12"],
      ProgramPreferences.linearAudioChannelGain(fromDecibels: -12.3))
    expectEqual(portraitGraph.audioPreferences.audioMutedByInputDeviceName["v4-12"], false)

    preferences.audioChannelMuted[12] = true
    let mutedPortraitGraph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .portrait))
    expectEqual(mutedPortraitGraph.audioPreferences.audioMutedByInputDeviceName["v4-12"], true)
    preferences.audioChannelMuted = [:]

    let configuration = try WorkspaceV4RenderGraph.runtimeConfiguration(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape),
      physicalDeviceIDs: [
        11: .avCaptureDevice(uniqueID: "camera-id")
      ], timeSeconds: 1)
    expectEqual(configuration.cameraIDsByInputKey, ["v4-11": "camera-id"])
    expectEqual(configuration.composite.steps.map(\.name), ["v4-11"])
    expectEqual(configuration.frameRate, ProgramOutputProfile.sdr1080p60.frameRate)

    let mismatchedDeviceConfiguration = try WorkspaceV4RenderGraph.runtimeConfiguration(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape),
      physicalDeviceIDs: [
        11: .coreAudioDevice(uid: "microphone-instead-of-camera")
      ], timeSeconds: 1)
    expectTrue(mismatchedDeviceConfiguration.cameraIDsByInputKey.isEmpty)
  }

  @Test("LUB-1072: projects a V4 background-removal VFX effect into the runtime")
  func projectsBackgroundRemovalEffect() throws {
    var removal = Ldtx_Workspace_V4_BackgroundRemovalVfxEffect()
    removal.model = .mediapipeLandscape
    var effect = Ldtx_Workspace_V4_VideoEffectWrapper()
    effect.videoEffect = .backgroundRemoval(removal)
    var source = Ldtx_Workspace_V4_VfxSourceComponent()
    source.internalID = 12
    source.effects = [effect]
    var component = Ldtx_Workspace_V4_VideoComponentWrapper()
    component.videoComponent = .vfxSource(source)
    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [component]
    definition.programs = [program]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .with { $0.videoLayerInternalIds = [12] }

    let configuration = try WorkspaceV4RenderGraph.runtimeConfiguration(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape),
      timeSeconds: 1)
    let step = try require(configuration.composite.steps.first)
    let renderingKey = configuration.composite.inputCameraDeviceMappingKey(for: step)
    expectEqual(configuration.backgroundRemovalInputKeys, [renderingKey])
    let assignedConfiguration = try WorkspaceV4RenderGraph.runtimeProjection(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape),
      physicalDeviceIDs: [12: .avCaptureDevice(uniqueID: "camera")], timeSeconds: 1
    ).configuration
    expectEqual(assignedConfiguration.cameraIDsByInputKey[renderingKey], "camera")
  }

  @Test("LUB-1072: projects every V4 fill component into the rendering graph")
  func projectsFillComponents() throws {
    var solid = Ldtx_Workspace_V4_FillSolidColorComponent()
    solid.internalID = 20
    var solidWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    solidWrapper.videoComponent = .solidColorFill(solid)

    var linear = Ldtx_Workspace_V4_FillLinearGradientComponent()
    linear.internalID = 21
    var linearWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    linearWrapper.videoComponent = .linearGradientFill(linear)

    var radial = Ldtx_Workspace_V4_FillRadialGradientComponent()
    radial.internalID = 22
    var radialWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    radialWrapper.videoComponent = .radialGradientFill(radial)

    var conic = Ldtx_Workspace_V4_FillConicGradientComponent()
    conic.internalID = 23
    var conicWrapper = Ldtx_Workspace_V4_VideoComponentWrapper()
    conicWrapper.videoComponent = .conicGradientFill(conic)

    var program = Ldtx_Workspace_V4_ProgramDefinition()
    program.internalID = 7
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [program]
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .with {
      $0.videoLayerInternalIds = [20, 21, 22, 23]
    }
    definition.videoComponents = [solidWrapper, linearWrapper, radialWrapper, conicWrapper]

    let graph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape))

    // Preferences list layers back to front; composite steps list them front to back.
    expectEqual(graph.composite.steps.map(\.name), ["v4-23", "v4-22", "v4-21", "v4-20"])
    expectEqual(
      graph.composite.steps.map { step in
        switch step.component {
        case .fillSolidColor: "solid"
        case .fillLinearGradient: "linear"
        case .fillRadialGradient: "radial"
        case .fillConicGradient: "conic"
        default: "other"
        }
      }, ["conic", "radial", "linear", "solid"])
  }

  @Test("LUB-1072: Places a Web Widget layer at its viewport size on either canvas")
  func placesWebWidgetLayerAtViewportSize() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = 7 }]
    definition.videoComponents = [
      .with { $0.videoComponent = .solidColorFill(.with { $0.internalID = 30 }) },
      .with {
        $0.videoComponent = .webWidget(
          .with {
            $0.internalID = 31
            $0.url = "https://example.com/widget"
            $0.viewportWidth = 800
            $0.viewportHeight = 600
          })
      },
    ]
    let transform = Ldtx_Workspace_V4_BasicTransform.with {
      $0.translationX = .with { $0.set(num: 1, den: 4) }
      $0.translationY = .with { $0.set(num: 1, den: 2) }
      $0.scaleX = .with { $0.set(num: 3, den: 2) }
      $0.scaleY = .with { $0.set(num: 1, den: 2) }
    }
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .with {
      $0.videoLayerInternalIds = [30, 31]
      $0.videoLayerTransforms[31] = transform
    }
    preferences.portraitProgramPreferences[7] = preferences.landscapeProgramPreferences[7]

    for (target, canvasWidth, canvasHeight) in [
      (WorkspaceCanvasTarget.landscape, Float(1_920), Float(1_080)),
      (.portrait, 1_080, 1_920),
    ] {
      let graph = try WorkspaceV4RenderGraph(
        definition: definition,
        canvas: try WorkspaceProgramCanvasSnapshot(
          definition: definition, preferences: preferences, programInternalID: 7, target: target))

      expectEqual(graph.composite.steps.map(\.name), ["v4-31", "v4-30"])
      expectEqual(graph.layerPreferences.map(\.componentName), ["v4-31", "v4-30"])
      guard case .webWidget(let widget) = graph.composite.steps.first?.component else {
        Issue.record("Expected a Web Widget step")
        return
      }
      expectEqual(widget.url, "https://example.com/widget")
      expectEqual(widget.viewportWidth, 800)
      expectEqual(widget.viewportHeight, 600)
      expectEqual(widget.frameRate, WebWidgetComponent.defaultFrameRate)
      expectEqual(widget.destinationX, 0.25)
      expectEqual(widget.destinationY, 0.5)
      expectTrue(abs(widget.destinationWidth - 800 / canvasWidth * 1.5) < 1e-6)
      expectTrue(abs(widget.destinationHeight - 600 / canvasHeight * 0.5) < 1e-6)
    }
  }

  @Test("LUB-1072: Places an Image layer like a VFX Source and resolves its saved image")
  func placesImageLayerLikeVfxSource() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = 7 }]
    definition.videoComponents = [
      .with {
        $0.videoComponent = .image(
          .with {
            $0.internalID = 30
            $0.imageInternalID = 9
          })
      },
      .with { $0.videoComponent = .image(.with { $0.internalID = 31 }) },
    ]
    let transform = Ldtx_Workspace_V4_BasicTransform.with {
      $0.translationX = .with { $0.set(num: 1, den: 4) }
      $0.translationY = .with { $0.set(num: -1, den: 2) }
      $0.scaleX = .with { $0.set(num: 3, den: 2) }
      $0.scaleY = .with { $0.set(num: 1, den: 2) }
      $0.leftInset = .with { $0.set(num: 1, den: 10) }
      $0.bottomInset = .with { $0.set(num: 1, den: 5) }
    }
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.portraitProgramPreferences[7] = .with {
      $0.videoLayerInternalIds = [30, 31]
      $0.videoLayerTransforms[30] = transform
    }
    let url = URL(fileURLWithPath: "/tmp/Images/9/Background.png")
    let graph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7,
        target: .portrait),
      images: [9: url])

    expectEqual(graph.composite.steps.map(\.name), ["v4-31", "v4-30"])
    guard case .image(let unassigned) = graph.composite.steps.first?.component,
      case .image(let image) = graph.composite.steps.last?.component
    else {
      Issue.record("Expected Image steps")
      return
    }
    expectEqual(unassigned, ImageComponent())
    expectEqual(
      image,
      ImageComponent(
        imageURL: url, sourceCropBottom: 20, sourceCropLeft: 10, destinationX: 270,
        destinationY: -960, destinationScaleX: 1.5, destinationScaleY: 0.5))
  }

  @Test("LUB-1072: Projects a Web Widget component on its own at its viewport size")
  func projectsWebWidgetComponentAtViewportSize() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.videoComponents = [
      .with {
        $0.videoComponent = .webWidget(
          .with {
            $0.internalID = 31
            $0.url = "https://example.com/widget"
            $0.viewportWidth = 960
            $0.viewportHeight = 270
            $0.frameRate = 24
          })
      }
    ]

    let configuration = try WorkspaceV4RenderGraph.componentConfiguration(
      definition: definition, componentID: 31, physicalDeviceIDs: [:])

    guard case .webWidget(let widget) = configuration.composite.steps.first?.component else {
      Issue.record("Expected a Web Widget step")
      return
    }
    expectEqual(widget.frameRate, 24)
    expectEqual(widget.destinationX, 0)
    expectEqual(widget.destinationY, 0)
    expectEqual(widget.destinationWidth, 0.5)
    expectEqual(widget.destinationHeight, 0.25)
  }

  @Test("LUB-1072: Draws the last video layer ID in front")
  func drawsLastVideoLayerIDInFront() throws {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = 7 }]
    definition.videoComponents = [30, 31].map { id in
      .with { $0.videoComponent = .solidColorFill(.with { $0.internalID = id }) }
    }
    var preferences = Ldtx_Workspace_V4_WorkspacePreferencesV4()
    preferences.landscapeProgramPreferences[7] = .with { $0.videoLayerInternalIds = [30, 31] }

    let graph = try WorkspaceV4RenderGraph(
      definition: definition,
      canvas: try WorkspaceProgramCanvasSnapshot(
        definition: definition, preferences: preferences, programInternalID: 7, target: .landscape))

    // The first composite step is drawn on top, so the frontmost ID comes first.
    expectEqual(graph.composite.steps.first?.name, "v4-31")
    expectEqual(graph.composite.steps.last?.name, "v4-30")
  }
}
