// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRichText
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import OSLog

/// A renderer-only projection of one V4 Program. This is derived at the
/// rendering boundary and does not mutate persisted state.
public struct WorkspaceV4RenderGraph: Sendable {
  public var composite: CompositeProgramDefinition
  public var layerPreferences: [VideoLayerPreference]
  public var audioPreferences: ProgramPreferences

  public init(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    canvas: WorkspaceProgramCanvasSnapshot,
    variableStore: [LDTXVariableKey: String]? = nil,
    images: [Int64: URL] = [:]
  ) throws {
    let layerIDs = canvas.layerIDs
    let preference = canvas.preferences
    let transforms = preference.videoLayerTransforms
    let hidden = preference.videoLayerHidden
    let components = Self.componentsByInternalID(
      definition, variableStore: variableStore, images: images)
    let canvasWidth = Float(canvas.outputProfile.width)
    let canvasHeight = Float(canvas.outputProfile.height)
    var steps: [CompositeProgramStep] = []
    var layerPreferences: [VideoLayerPreference] = []
    // `video_layer_internal_ids` lists layers back to front, while composite
    // steps list them front to back, so the first ID becomes the last step.
    for internalID in layerIDs.reversed() {
      guard
        var component = components[internalID]
      else { throw WorkspaceV4RenderGraphError.missingVideoLayer(internalID) }
      let transform = transforms[internalID] ?? .init()
      let topInsetRational = Self.unitInterval(
        (transform.topInset?.float ?? 0), default: 0)
      let rightInsetRational = Self.unitInterval(
        (transform.rightInset?.float ?? 0), default: 0)
      let bottomInsetRational = Self.unitInterval(
        (transform.bottomInset?.float ?? 0), default: 0)
      let leftInsetRational = Self.unitInterval(
        (transform.leftInset?.float ?? 0), default: 0)
      // Translations are Canvas-normalized coordinates, not a bounded range: a
      // value outside [0, 1] places the origin outside the Canvas and the
      // compositor clips the part that falls outside.
      let translationXRational = Self.finite(
        (transform.translationX?.float ?? 0), default: 0
      )
      let translationYRational = Self.finite(
        (transform.translationY?.float ?? 0), default: 0
      )
      let scaleX = (transform.scaleX?.float ?? 1)
      let scaleY = (transform.scaleY?.float ?? 1)
      let name = WorkspaceRuntimeKey.key(for: internalID)
      if case .inputCameraDevice(var input) = component {
        input.sourceCropTop = topInsetRational * 100
        input.sourceCropRight = rightInsetRational * 100
        input.sourceCropBottom = bottomInsetRational * 100
        input.sourceCropLeft = leftInsetRational * 100
        input.destinationX = translationXRational * canvasWidth
        input.destinationY = translationYRational * canvasHeight
        input.destinationScaleX = scaleX
        input.destinationScaleY = scaleY
        component = .inputCameraDevice(input)
      }
      if case .image(var image) = component {
        // An Image is cropped and placed as a camera is, within the region that covers the Canvas.
        image.sourceCropTop = topInsetRational * 100
        image.sourceCropRight = rightInsetRational * 100
        image.sourceCropBottom = bottomInsetRational * 100
        image.sourceCropLeft = leftInsetRational * 100
        image.destinationX = translationXRational * canvasWidth
        image.destinationY = translationYRational * canvasHeight
        image.destinationScaleX = scaleX
        image.destinationScaleY = scaleY
        component = .image(image)
      }
      if case .textOverlay(var clock) = component {
        clock.destinationX = translationXRational
        clock.destinationY = translationYRational
        if clock.fontSize == nil {
          clock.destinationWidth *= 1_920 / canvasWidth
          clock.destinationHeight *= 1_080 / canvasHeight
        }
        clock.destinationWidth *= scaleX
        clock.destinationHeight *= scaleY
        component = .textOverlay(clock)
      }
      if case .webWidget(var widget) = component {
        // Like a font-sized Clock, the layer's translation is the origin and its scale applies
        // to the intrinsic size: the viewport, in Canvas pixels.
        widget.destinationX = translationXRational
        widget.destinationY = translationYRational
        widget.destinationWidth = Float(widget.viewportWidth) / canvasWidth * scaleX
        widget.destinationHeight = Float(widget.viewportHeight) / canvasHeight * scaleY
        component = .webWidget(widget)
      }
      steps.append(CompositeProgramStep(id: name, component: component))
      layerPreferences.append(
        VideoLayerPreference(
          componentName: name,
          destinationX: translationXRational,
          destinationY: translationYRational,
          destinationScaleX: scaleX,
          destinationScaleY: scaleY,
          isHidden: hidden[internalID] ?? false
        ))
    }
    let audioChannels = Self.audioChannels(definition)
    composite = CompositeProgramDefinition(steps: steps, audioChannels: audioChannels)
    self.layerPreferences = layerPreferences
    var audioPreferences = ProgramPreferences(
      masterVolume: Self.linearGain(
        (preference.audioMasterVolumeDecibels?.double
          ?? 0))
    )
    let gains = canvas.audioChannelGainsDecibels
    for channel in audioChannels {
      guard let id = WorkspaceRuntimeKey.internalID(in: channel.name) else { continue }
      audioPreferences.audioChannelGainsByName[channel.name] = Self.linearGain(
        (gains[id]?.double ?? 0))
      audioPreferences.audioMutedByInputDeviceName[channel.name] =
        canvas.silentAudioChannelIDs.contains(id)
    }
    audioPreferences.videoLayersByProgramName[
      WorkspaceRuntimeKey.key(for: canvas.programInternalID)] = layerPreferences
    self.audioPreferences = audioPreferences
  }

  /// The Program Clock for a V4 Clock component, before any layer transform applies.
  public static func clockComponent(_ clock: Ldtx_Workspace_V4_ClockComponent)
    -> TextOverlayComponent
  {
    TextOverlayComponent(
      fontSize: (clock.fontSize?.float ?? 48),
      showsSeconds: (clock.showsSeconds ?? false),
      uses24HourTime: (clock.uses24HourTime ?? false),
      foregroundRed: (clock.foregroundExtendedSrgbColor?.red ?? 0),
      foregroundGreen: (clock.foregroundExtendedSrgbColor?.green ?? 0),
      foregroundBlue: (clock.foregroundExtendedSrgbColor?.blue ?? 0),
      foregroundAlpha: (clock.foregroundExtendedSrgbColor?.alpha ?? 0),
      showsDate: (clock.showsDate ?? false),
      usesSystemTimeZone: (clock.utcOffsetMinutes == nil),
      utcOffsetMinutes: clock.utcOffsetMinutes ?? 0,
      outlines: clock.outlines.map {
        ClockTextOutline(
          thickness: ($0.thickness?.float ?? 0),
          color: colorString($0.extendedSrgbColor))
      })
  }

  /// The saved Web Widget components, keyed by the step name every canvas gives them.
  public static func webWidgetComponents(
    _ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4
  ) -> [String: WebWidgetComponent] {
    var components: [String: WebWidgetComponent] = [:]
    for (id, component) in componentsByInternalID(definition) {
      if case .webWidget(let widget) = component {
        components[WorkspaceRuntimeKey.key(for: id)] = widget
      }
    }
    return components
  }

  static func componentsByInternalID(
    _ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    variableStore: [LDTXVariableKey: String]? = nil,
    images: [Int64: URL] = [:]
  ) -> [Int64: ProgramComponent] {
    Dictionary(
      uniqueKeysWithValues: definition.videoComponents.compactMap {
        wrapper -> (Int64, ProgramComponent)? in
        guard let concrete = wrapper.videoComponent,
          let id = WorkspaceInternalID.checked(wrapper.internalID, of: "Video Component")
        else { return nil }
        switch concrete {
        case .solidColorFill(let fill):
          return (
            id,
            .fillSolidColor(
              FillSolidColorComponent(
                red: (fill.extendedSrgbColor?.red ?? 0),
                green: (fill.extendedSrgbColor?.green ?? 0),
                blue: (fill.extendedSrgbColor?.blue ?? 0),
                alpha: (fill.extendedSrgbColor?.alpha ?? 0)))
          )
        case .linearGradientFill(let fill):
          return (
            id,
            .fillLinearGradient(
              FillLinearGradientComponent(
                startX: (fill.startX?.float ?? 0),
                startY: (fill.startY?.float ?? 0),
                endX: (fill.endX?.float ?? 0),
                endY: (fill.endY?.float ?? 0),
                startRed: (fill.startExtendedSrgbColor?.red ?? 0),
                startGreen: (fill.startExtendedSrgbColor?.green ?? 0),
                startBlue: (fill.startExtendedSrgbColor?.blue ?? 0),
                startAlpha: (fill.startExtendedSrgbColor?.alpha ?? 0),
                endRed: (fill.endExtendedSrgbColor?.red ?? 0),
                endGreen: (fill.endExtendedSrgbColor?.green ?? 0),
                endBlue: (fill.endExtendedSrgbColor?.blue ?? 0),
                endAlpha: (fill.endExtendedSrgbColor?.alpha ?? 0)))
          )
        case .radialGradientFill(let fill):
          return (
            id,
            .fillRadialGradient(
              FillRadialGradientComponent(
                centerX: (fill.centerX?.float ?? 0),
                centerY: (fill.centerY?.float ?? 0),
                innerRadius: (fill.innerRadius?.float
                  ?? 0),
                outerRadius: (fill.outerRadius?.float
                  ?? 0), innerRed: (fill.innerExtendedSrgbColor?.red ?? 0),
                innerGreen: (fill.innerExtendedSrgbColor?.green ?? 0),
                innerBlue: (fill.innerExtendedSrgbColor?.blue ?? 0),
                innerAlpha: (fill.innerExtendedSrgbColor?.alpha ?? 0),
                outerRed: (fill.outerExtendedSrgbColor?.red ?? 0),
                outerGreen: (fill.outerExtendedSrgbColor?.green ?? 0),
                outerBlue: (fill.outerExtendedSrgbColor?.blue ?? 0),
                outerAlpha: (fill.outerExtendedSrgbColor?.alpha ?? 0)))
          )
        case .conicGradientFill(let fill):
          return (
            id,
            .fillConicGradient(
              FillConicGradientComponent(
                centerX: (fill.centerX?.float ?? 0),
                centerY: (fill.centerY?.float ?? 0),
                startAngleRadians: (fill.startAngleRadians?.float ?? 0),
                startRed: (fill.startExtendedSrgbColor?.red ?? 0),
                startGreen: (fill.startExtendedSrgbColor?.green ?? 0),
                startBlue: (fill.startExtendedSrgbColor?.blue ?? 0),
                startAlpha: (fill.startExtendedSrgbColor?.alpha ?? 0),
                endRed: (fill.endExtendedSrgbColor?.red ?? 0),
                endGreen: (fill.endExtendedSrgbColor?.green ?? 0),
                endBlue: (fill.endExtendedSrgbColor?.blue ?? 0),
                endAlpha: (fill.endExtendedSrgbColor?.alpha ?? 0)))
          )
        case .vfxSource(let source):
          return (
            id,
            .inputCameraDevice(
              InputDeviceComponent(inputDeviceID: WorkspaceRuntimeKey.key(for: id)))
          )
        case .screenCaptureVideo, .directScreenCaptureVideo:
          // Use the NV12 layer transform without assigning a physical camera.
          return (id, .inputCameraDevice(InputDeviceComponent()))
        case .clock(let clock):
          return (id, .textOverlay(clockComponent(clock)))
        case .dynamicText(let text):
          var overlay = TextOverlayComponent(
            destinationWidth: (text.width?.float ?? 0),
            destinationHeight: (text.height?.float ?? 0)
          )
          overlay.resolvedRTFD = text.rtfdDocument
          // The adopted Workspace passed validateRichTextDocuments, so expansion fails only on a
          // bug; the Dynamic Text then shows its unexpanded RTFD and the failure is logged.
          if let rtfd = text.rtfdDocument {
            do {
              let expanded = try LDTXRichTextDocument(rtfd: rtfd).expanded { reference in
                variableStore?[LDTXVariableKey(id: reference.id, sel: reference.sel)] ?? ""
              }
              overlay.resolvedRTFD = try LDTXRichTextDocument(expanded).rtfd
            } catch {
              renderGraphLogger.fault(
                "Dynamic Text expansion failed internalID=\(id, privacy: .public) error=\(error.localizedDescription, privacy: .public)"
              )
            }
          }
          return (id, .textOverlay(overlay))
        case .testPattern(let pattern): return (id, .testPattern)
        case .webWidget(let widget):
          return (
            id,
            .webWidget(
              WebWidgetComponent(
                url: widget.url ?? "",
                viewportWidth: Int(widget.viewportWidth ?? 0),
                viewportHeight: Int(widget.viewportHeight ?? 0),
                frameRate: widget.frameRate.map(Int.init) ?? WebWidgetComponent.defaultFrameRate,
                loopbackFetch: widget.loopbackFetch,
                capturesAudio: widget.capturesAudio ?? false
              ))
          )
        case .image(let image):
          return (
            id,
            .image(ImageComponent(imageURL: WorkspaceImageFiles.imageURL(for: image, in: images)))
          )
        }
      })
  }

  /// The Program audio channels: one per Audio Input Device, then one per Web Widget that
  /// captures audio. Each is named `v4-` and the source's internal id.
  public static func audioChannels(
    _ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4
  ) -> [ProgramAudioChannel] {
    let devices = definition.audioDevices.compactMap { device -> ProgramAudioChannel? in
      guard let id = WorkspaceInternalID.checked(device.internalID, of: "Audio Input Device") else {
        return nil
      }
      return ProgramAudioChannel(
        name: WorkspaceRuntimeKey.key(for: id),
        component: .inputAudioDevice(
          InputAudioDeviceComponent(inputDeviceID: WorkspaceRuntimeKey.key(for: id)))
      )
    }
    return devices
      + audioCapturingWebWidgetIDs(definition).map { id in
        ProgramAudioChannel(
          name: WorkspaceRuntimeKey.key(for: id),
          component: .webWidget(
            WebWidgetAudioChannelComponent(widgetName: WorkspaceRuntimeKey.key(for: id))))
      }
  }

  /// The internal ids of the Web Widgets whose page audio is captured, in definition order.
  public static func audioCapturingWebWidgetIDs(
    _ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4
  ) -> [Int64] {
    definition.videoComponents.compactMap { wrapper in
      guard case .webWidget(let widget) = wrapper.videoComponent, widget.capturesAudio == true
      else { return nil }
      return WorkspaceInternalID.checked(wrapper.internalID, of: "Video Component")
    }
  }

  public static func monitorPreferences(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    volumeDecibels: Double
  ) -> ProgramPreferences {
    var result = ProgramPreferences(masterVolume: linearGain(volumeDecibels))
    let ids =
      WorkspaceInternalID.checkedIDs(
        definition.audioDevices, of: "Audio Input Device", internalID: \.internalID)
      + audioCapturingWebWidgetIDs(definition)
    for id in ids {
      result.audioChannelGainsByName[WorkspaceRuntimeKey.key(for: id)] =
        linearGain(
          preferences.audioChannelGainsDecibels[id]?.double ?? 0)
    }
    return result
  }

  private static func linearGain(_ decibels: Double) -> Double {
    ProgramPreferences.linearAudioChannelGain(fromDecibels: decibels)
  }

  private static func colorString(_ color: Ldtx_Workspace_V4_Color?) -> String {
    return String(
      format: "#%02X%02X%02X%02X", colorComponent(color?.red ?? 0),
      colorComponent(color?.green ?? 0),
      colorComponent(color?.blue ?? 0), colorComponent(color?.alpha ?? 0))
  }

  private static func colorComponent(_ value: Float) -> Int {
    guard value.isFinite else { return 0 }
    return Int((min(max(value, 0), 1) * 255).rounded())
  }

  private static func unitInterval(_ value: Float, default defaultValue: Float) -> Float {
    guard value.isFinite else { return defaultValue }
    return min(max(value, 0), 1)
  }

  private static func finite(_ value: Float, default defaultValue: Float) -> Float {
    value.isFinite ? value : defaultValue
  }

}

extension WorkspaceV4RenderGraph {
  /// The Workspace clock timing: the Workspace frame rate and the PTS master's physical camera.
  /// Every Canvas of the Workspace renders on this one clock.
  public static func clockConfiguration(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID] = [:]
  ) -> WorkspaceProgramClockConfiguration {
    let configuredRate = definition.canvasConfiguration?.frameRate ?? 0
    return WorkspaceProgramClockConfiguration(
      frameRate: configuredRate == 0
        ? WorkspaceCanvasTarget.landscape.defaultProfile.frameRate : Int(configuredRate),
      videoPTSMasterCameraID: videoPTSMasterCameraID(
        definition: definition, physicalDeviceIDs: physicalDeviceIDs))
  }

  private static func videoPTSMasterCameraID(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID]
  ) -> String? {
    guard let masterID = definition.canvasConfiguration?.ptsMasterVfxSourceInternalID,
      case .avCaptureDevice(let id)? = physicalDeviceIDs[masterID]
    else { return nil }
    return id
  }

  /// Builds the runtime configuration from V4 documents and path-local device
  /// assignments. The persisted V4 documents remain authoritative.
  public static func runtimeConfiguration(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    canvas: WorkspaceProgramCanvasSnapshot,
    physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID] = [:],
    timeSeconds: Float
  ) throws -> ProgramRuntimeConfiguration {
    try runtimeProjection(
      definition: definition, canvas: canvas,
      physicalDeviceIDs: physicalDeviceIDs, timeSeconds: timeSeconds
    ).configuration
  }

  public static func runtimeProjection(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    canvas: WorkspaceProgramCanvasSnapshot,
    physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID] = [:],
    timeSeconds: Float,
    variableStore: [LDTXVariableKey: String]? = nil,
    images: [Int64: URL] = [:]
  ) throws -> WorkspaceV4RuntimeProjection {
    let graph = try Self(
      definition: definition, canvas: canvas, variableStore: variableStore, images: images)
    let layerIDs = canvas.layerIDs
    let resolvedProfile = canvas.outputProfile
    let frameRate = canvas.frameRate
    var cameraIDs: [String: String] = [:]
    var inputDeviceNames: [String: String] = [:]
    var screenIDs: [String: Int64] = [:]
    let layerIDSet = Set(layerIDs)
    for wrapper in definition.videoComponents {
      if case .vfxSource(let source) = wrapper.videoComponent {
        guard let id = WorkspaceInternalID.checked(source.internalID, of: "VFX Source"),
          layerIDSet.contains(id)
        else { continue }
        let key = WorkspaceRuntimeKey.key(for: id)
        inputDeviceNames[key] = source.displayName
        if case .avCaptureDevice(let physicalID) = physicalDeviceIDs[id] {
          cameraIDs[key] = physicalID
        }
        continue
      }
      guard let id = wrapper.internalID, layerIDSet.contains(id) else { continue }
      let key = WorkspaceRuntimeKey.key(for: id)
      switch wrapper.videoComponent {
      case .screenCaptureVideo, .directScreenCaptureVideo:
        screenIDs[key] = id
      default: break
      }
    }
    let masterCameraID = videoPTSMasterCameraID(
      definition: definition, physicalDeviceIDs: physicalDeviceIDs)
    return WorkspaceV4RuntimeProjection(
      configuration: ProgramRuntimeConfiguration(
        composite: graph.composite,
        audioChannels: graph.composite.audioChannels,
        outputProfile: resolvedProfile,
        canvasWidth: resolvedProfile.width,
        canvasHeight: resolvedProfile.height,
        outputWidth: resolvedProfile.width,
        outputHeight: resolvedProfile.height,
        frameRate: frameRate,
        timeSeconds: timeSeconds,
        videoPTSMasterCameraID: masterCameraID,
        cameraIDsByInputKey: cameraIDs,
        screenCaptureIDsByInputKey: screenIDs,
        inputDeviceNamesByInputKey: inputDeviceNames,
        cameraInputColorOverrides: [:],
        backgroundRemovalInputKeys: backgroundRemovalInputKeys(
          definition: definition, layerIDs: layerIDs),
        videoLayerProgramName: WorkspaceRuntimeKey.key(for: canvas.programInternalID)
      ),
      preferences: graph.audioPreferences
    )
  }

  /// Projects one component without any Program transforms or visibility preferences.
  static func componentConfiguration(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4, componentID: Int64,
    physicalDeviceIDs: [Int64: WorkspacePhysicalDeviceID], width: Int = 1920, height: Int = 1080,
    variableStore: [LDTXVariableKey: String]? = nil
  ) throws -> ProgramRuntimeConfiguration {
    guard
      var component = componentsByInternalID(definition, variableStore: variableStore)[componentID]
    else {
      throw WorkspaceV4RenderGraphError.missingVideoLayer(componentID)
    }
    if case .textOverlay(var clock) = component {
      clock.destinationWidth = 1
      clock.destinationHeight = 1
      component = .textOverlay(clock)
    }
    if case .webWidget(var widget) = component, width > 0, height > 0 {
      // The component on its own is drawn at its intrinsic size, like a Clock at Scale 1.
      widget.destinationWidth = Float(widget.viewportWidth) / Float(width)
      widget.destinationHeight = Float(widget.viewportHeight) / Float(height)
      component = .webWidget(widget)
    }
    let key = WorkspaceRuntimeKey.key(for: componentID)
    var cameraIDs: [String: String] = [:]
    if case .avCaptureDevice(let id)? = physicalDeviceIDs[componentID] {
      cameraIDs[key] = id
    }
    return ProgramRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [.init(id: key, component: component)]),
      audioChannels: [], canvasWidth: width, canvasHeight: height,
      outputWidth: width, outputHeight: height, frameRate: 60,
      timeSeconds: Float(ProcessInfo.processInfo.systemUptime), videoPTSMasterCameraID: nil,
      cameraIDsByInputKey: cameraIDs, cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: backgroundRemovalInputKeys(
        definition: definition, layerIDs: [componentID]))
  }

  private static func backgroundRemovalInputKeys(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    layerIDs: [Int64]
  ) -> Set<String> {
    Set(
      definition.videoComponents.compactMap { wrapper -> String? in
        guard case .vfxSource(let source)? = wrapper.videoComponent,
          let sourceID = WorkspaceInternalID.checked(source.internalID, of: "VFX Source"),
          layerIDs.contains(sourceID),
          source.effects.contains(where: { effect in
            guard case .backgroundRemoval(let removal)? = effect.videoEffect else { return false }
            return removal.model == .mediapipeLandscape
          })
        else { return nil }
        return WorkspaceRuntimeKey.key(for: sourceID)
      })
  }
}

extension CompositeProgramDefinition {
  /// The images that this composite's Image steps draw.
  var imageURLs: Set<URL> {
    Set(
      steps.compactMap {
        guard case .image(let image) = $0.component else { return nil }
        return image.imageURL
      })
  }
}

public struct WorkspaceV4RuntimeProjection: Sendable {
  public var configuration: ProgramRuntimeConfiguration
  public var preferences: ProgramPreferences
}

public enum WorkspaceV4RenderGraphError: LocalizedError, Equatable {
  case missingProgram(Int64)
  case missingVideoLayer(Int64)
  case unsupportedOutputProfile(String)

  public var errorDescription: String? {
    switch self {
    case .missingProgram:
      "The selected Program is unavailable. Select another Program."
    case .missingVideoLayer:
      "A video layer is unavailable. Save the Workspace and check the Program’s video layers."
    case .unsupportedOutputProfile:
      "This output profile is unsupported. Check the Canvas settings."
    }
  }
}

private let renderGraphLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "RenderGraph")
