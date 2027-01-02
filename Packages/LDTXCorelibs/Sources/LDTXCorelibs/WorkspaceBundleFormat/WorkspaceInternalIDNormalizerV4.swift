// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

/// Rewrites every ID a Workspace read from its package defines to the entity ID of its
/// millisecond part, and every reference to such an ID with it.
///
/// Bundles written before sub numbers existed carry a random sub number. An ID that
/// already has sub number 1 is unchanged, so normalizing a current bundle changes nothing.
/// Two defined IDs that share a millisecond part, or a reference that would come to name
/// an entity it did not name before, are conflicts: the read is rejected with
/// `WorkspaceV4ValidationError` and nothing is rewritten. Tools that build a Workspace
/// from other sources normalize it before writing, so that the package is readable.
public enum WorkspaceInternalIDNormalizerV4 {
  public static func normalize(_ workspace: WorkspaceV4Bundle) throws -> WorkspaceV4Bundle {
    var definitions: [(path: String, id: Int64)] = []
    let definition = workspace.definition
    for (index, device) in definition.audioDevices.enumerated() {
      definitions.append(("definition.audio_devices[\(index)].internal_id", device.internalID ?? 0))
    }
    for (index, component) in definition.videoComponents.enumerated() {
      definitions.append(
        ("definition.video_components[\(index)].internal_id", component.internalID ?? 0))
    }
    for (index, program) in definition.programs.enumerated() {
      definitions.append(("definition.programs[\(index)].internal_id", program.internalID ?? 0))
    }
    for (index, vision) in definition.visions.enumerated() {
      definitions.append(("definition.visions[\(index)].internal_id", vision.internalID ?? 0))
    }
    for id in workspace.visionModels.keys.sorted() {
      definitions.append(("visionModels[\(id)]", id))
    }
    for id in workspace.images.keys.sorted() { definitions.append(("images[\(id)]", id)) }

    // Non-positive IDs are left for the validator to report.
    let defined = definitions.filter { $0.id > 0 }
    let definedIDs = Set(defined.map(\.id))
    var mapping: [Int64: Int64] = [:]
    for id in definedIDs { mapping[id] = LdtxInternalID.entityID(of: id) }
    if mapping.allSatisfy({ $0.key == $0.value }) { return workspace }

    var issues: [WorkspaceV4ValidationIssue] = []
    let owners = Dictionary(grouping: definedIDs, by: { mapping[$0]! })
    for (path, id) in defined where owners[mapping[id]!, default: []].count > 1 {
      issues.append(.init(path: path, entityID: id, error: .conflictingInternalID(id)))
    }

    var rewriter = Rewriter(mapping: mapping, definedIDs: definedIDs)
    var result = workspace
    rewriter.rewrite(&result)
    issues += rewriter.issues
    if !issues.isEmpty { throw WorkspaceV4ValidationError(diagnostics: issues) }
    return result
  }

  private struct Rewriter {
    let mapping: [Int64: Int64]
    let normalizedIDs: Set<Int64>
    let definedIDs: Set<Int64>
    var issues: [WorkspaceV4ValidationIssue] = []

    init(mapping: [Int64: Int64], definedIDs: Set<Int64>) {
      self.mapping = mapping
      self.normalizedIDs = Set(mapping.values)
      self.definedIDs = definedIDs
    }

    /// The rewritten form of `id`. An ID nothing defines stays as it is, unless it equals
    /// a rewritten ID and would therefore come to name that entity.
    mutating func map(_ id: Int64, path: String) -> Int64 {
      if let mapped = mapping[id] { return mapped }
      if id > 0, normalizedIDs.contains(id), !definedIDs.contains(id) {
        issues.append(.init(path: path, entityID: id, error: .conflictingInternalID(id)))
      }
      return id
    }

    mutating func map(_ id: Int64?, path: String) -> Int64? {
      id.map { map($0, path: path) }
    }

    mutating func mapKeys<Value>(_ values: [Int64: Value], path: String) -> [Int64: Value] {
      var result: [Int64: Value] = [:]
      for (id, value) in values.sorted(by: { $0.key < $1.key }) {
        let mapped = map(id, path: "\(path)[\(id)]")
        if result.updateValue(value, forKey: mapped) != nil {
          issues.append(
            .init(path: "\(path)[\(id)]", entityID: id, error: .conflictingInternalID(id)))
        }
      }
      return result
    }

    mutating func rewrite(_ workspace: inout WorkspaceV4Bundle) {
      rewrite(&workspace.definition)
      rewrite(&workspace.preferences)
      workspace.visionModels = mapKeys(workspace.visionModels, path: "visionModels")
      workspace.images = mapKeys(workspace.images, path: "images")
    }

    mutating func rewrite(_ definition: inout Ldtx_Workspace_V4_WorkspaceDefinitionV4) {
      for index in definition.audioDevices.indices {
        definition.audioDevices[index].internalID = map(
          definition.audioDevices[index].internalID,
          path: "definition.audio_devices[\(index)].internal_id")
      }
      for index in definition.programs.indices {
        definition.programs[index].internalID = map(
          definition.programs[index].internalID,
          path: "definition.programs[\(index)].internal_id")
      }
      for index in definition.videoComponents.indices {
        rewrite(
          &definition.videoComponents[index], path: "definition.video_components[\(index)]")
      }
      for index in definition.visions.indices {
        rewrite(&definition.visions[index], path: "definition.visions[\(index)]")
      }
      if var canvas = definition.canvasConfiguration {
        canvas.ptsMasterVfxSourceInternalID = map(
          canvas.ptsMasterVfxSourceInternalID,
          path: "definition.canvas_configuration.pts_master_vfx_source_internal_id")
        definition.canvasConfiguration = canvas
      }
    }

    mutating func rewrite(_ wrapper: inout Ldtx_Workspace_V4_VideoComponentWrapper, path: String) {
      let idPath = path + ".internal_id"
      switch wrapper.videoComponent {
      case .solidColorFill(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .solidColorFill(value)
      case .linearGradientFill(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .linearGradientFill(value)
      case .radialGradientFill(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .radialGradientFill(value)
      case .conicGradientFill(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .conicGradientFill(value)
      case .vfxSource(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .vfxSource(value)
      case .screenCaptureVideo(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .screenCaptureVideo(value)
      case .directScreenCaptureVideo(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .directScreenCaptureVideo(value)
      case .clock(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .clock(value)
      case .dynamicText(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .dynamicText(value)
      case .testPattern(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .testPattern(value)
      case .webWidget(var value):
        value.internalID = map(value.internalID, path: idPath)
        wrapper.videoComponent = .webWidget(value)
      case .image(var value):
        value.internalID = map(value.internalID, path: idPath)
        value.imageInternalID = map(value.imageInternalID, path: path + ".image.image_internal_id")
        wrapper.videoComponent = .image(value)
      case nil:
        break
      }
    }

    mutating func rewrite(_ wrapper: inout Ldtx_Workspace_V4_VisionWrapper, path: String) {
      let idPath = path + ".internal_id"
      switch wrapper.vision {
      case .ocrVision(var value):
        value.internalID = map(value.internalID, path: idPath)
        value.videoComponentInternalID = map(
          value.videoComponentInternalID, path: path + ".ocr_vision.video_component_internal_id")
        wrapper.vision = .ocrVision(value)
      case .ldtxSceneDetectorVision(var value):
        value.internalID = map(value.internalID, path: idPath)
        value.videoComponentInternalID = map(
          value.videoComponentInternalID,
          path: path + ".ldtx_scene_detector_vision.video_component_internal_id")
        value.modelInternalID = map(
          value.modelInternalID, path: path + ".ldtx_scene_detector_vision.model_internal_id")
        wrapper.vision = .ldtxSceneDetectorVision(value)
      case .liveTranscriptionVision(var value):
        value.internalID = map(value.internalID, path: idPath)
        value.audioInputDeviceInternalID = map(
          value.audioInputDeviceInternalID,
          path: path + ".live_transcription_vision.audio_input_device_internal_id")
        wrapper.vision = .liveTranscriptionVision(value)
      case nil:
        break
      }
    }

    mutating func rewrite(_ preferences: inout Ldtx_Workspace_V4_WorkspacePreferencesV4) {
      preferences.audioChannelGainsDecibels = mapKeys(
        preferences.audioChannelGainsDecibels, path: "preferences.audio_channel_gains_decibels")
      preferences.audioChannelMuted = mapKeys(
        preferences.audioChannelMuted, path: "preferences.audio_channel_muted")
      preferences.audioMixMembership = mapKeys(
        preferences.audioMixMembership, path: "preferences.audio_mix_membership")
      preferences.landscapeProgramPreferences = rewrite(
        preferences.landscapeProgramPreferences, path: "preferences.Landscape")
      preferences.portraitProgramPreferences = rewrite(
        preferences.portraitProgramPreferences, path: "preferences.Portrait")
    }

    mutating func rewrite(
      _ programs: [Int64: Ldtx_Workspace_V4_ProgramPreferences], path: String
    ) -> [Int64: Ldtx_Workspace_V4_ProgramPreferences] {
      var programs = programs
      for id in programs.keys {
        var preference = programs[id]!
        let p = "\(path)[\(id)]"
        preference.audioChannelMuted = mapKeys(
          preference.audioChannelMuted, path: p + ".audio_channel_muted")
        preference.videoLayerInternalIds = preference.videoLayerInternalIds.enumerated().map {
          map($0.element, path: p + ".video_layer_internal_ids[\($0.offset)]")
        }
        preference.videoLayerTransforms = mapKeys(
          preference.videoLayerTransforms, path: p + ".video_layer_transforms")
        preference.videoLayerHidden = mapKeys(
          preference.videoLayerHidden, path: p + ".video_layer_hidden")
        programs[id] = preference
      }
      return mapKeys(programs, path: path)
    }
  }
}
