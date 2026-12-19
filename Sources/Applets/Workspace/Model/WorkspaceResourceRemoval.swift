// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

/// The resources a Workspace can delete.
public enum WorkspaceRemovableResource: Equatable, Sendable {
  case videoComponent
  case audioDevice
  case vision
}

/// Why a resource cannot be deleted.
public enum WorkspaceResourceRemovalError: LocalizedError, Equatable {
  /// A Vision reads the video component or audio device, or a Dynamic Text shows the Vision.
  case inUse(Int64)
  case missing(Int64)

  public var errorDescription: String? {
    switch self {
    case .inUse: "The resource is used by a Vision or a Dynamic Text."
    case .missing: "The resource no longer exists in this Workspace."
    }
  }
}

extension Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
  /// True when a Vision reads the video component or audio device `id`.
  public func isVisionInput(_ id: Int64) -> Bool {
    visions.contains { wrapper in
      switch wrapper.vision {
      case .ocrVision(let vision): vision.videoComponentInternalIDIfPresent == id
      case .ldtxSceneDetectorVision(let vision): vision.videoComponentInternalIDIfPresent == id
      case .liveTranscriptionVision(let vision): vision.audioInputDeviceInternalIDIfPresent == id
      case nil: false
      }
    }
  }

  /// True when a Dynamic Text shows a value of the Vision `id`. Throws when a Dynamic Text
  /// cannot be read.
  public func isShownByDynamicText(_ id: Int64) throws -> Bool {
    try richTextVariableKeys().contains { $0.visionID == id }
  }
}

extension WorkspaceV4Bundle {
  /// Deletes a resource in one edit, the single rule every delete follows.
  ///
  /// A video component or audio device that a Vision reads, and a Vision that a Dynamic Text
  /// shows, is not deleted: the error names it. Any other reference is removed with the resource:
  /// its layers in every Program, its place as the presentation time master, and its audio mix
  /// settings. App-local device assignments are kept so that Undo restores them.
  public mutating func removeResource(_ id: Int64, kind: WorkspaceRemovableResource) throws {
    switch kind {
    case .videoComponent, .audioDevice:
      guard !definition.isVisionInput(id) else { throw WorkspaceResourceRemovalError.inUse(id) }
    case .vision:
      guard try !definition.isShownByDynamicText(id) else {
        throw WorkspaceResourceRemovalError.inUse(id)
      }
    }
    let removed: Bool
    switch kind {
    case .videoComponent:
      removed = Self.remove(id, from: &definition.videoComponents, \.internalID)
      if removed, definition.canvasConfiguration?.ptsMasterVfxSourceInternalID == id {
        definition.canvasConfiguration?.ptsMasterVfxSourceInternalID = nil
      }
    case .audioDevice:
      removed = Self.remove(id, from: &definition.audioDevices, \.internalID)
    case .vision:
      removed = Self.remove(id, from: &definition.visions, \.internalID)
    }
    guard removed else { throw WorkspaceResourceRemovalError.missing(id) }

    preferences.audioChannelGainsDecibels.removeValue(forKey: id)
    preferences.audioChannelMuted.removeValue(forKey: id)
    preferences.audioMixMembership.removeValue(forKey: id)
    func removingReferences(_ program: Ldtx_Workspace_V4_ProgramPreferences)
      -> Ldtx_Workspace_V4_ProgramPreferences
    {
      var program = program
      program.videoLayerInternalIds.removeAll { $0 == id }
      program.videoLayerTransforms.removeValue(forKey: id)
      program.videoLayerHidden.removeValue(forKey: id)
      // A Web Widget is also an audio source.
      program.audioChannelMuted.removeValue(forKey: id)
      return program
    }
    preferences.landscapeProgramPreferences = preferences.landscapeProgramPreferences.mapValues(
      removingReferences)
    preferences.portraitProgramPreferences = preferences.portraitProgramPreferences.mapValues(
      removingReferences)
  }

  /// Removes the elements whose internal ID is `id`; true when there were any.
  private static func remove<Element>(
    _ id: Int64, from elements: inout [Element], _ internalID: KeyPath<Element, Int64?>
  ) -> Bool {
    let before = elements.count
    elements.removeAll { $0[keyPath: internalID] == id }
    return elements.count != before
  }
}
