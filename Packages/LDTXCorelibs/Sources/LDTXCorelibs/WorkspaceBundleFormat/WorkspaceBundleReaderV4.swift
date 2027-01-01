// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Reads Version 4 Workspace documents and imported model resources.
public struct WorkspaceBundleReaderV4 {
  public let bundleURL: URL

  public init(at bundleURL: URL) {
    self.bundleURL = bundleURL
  }

  var definitionURL: URL {
    bundleURL.appending(path: "definition.pb", directoryHint: .notDirectory)
  }

  var preferencesURL: URL {
    bundleURL.appending(path: "preferences.pb", directoryHint: .notDirectory)
  }

  public func read() throws -> WorkspaceV4Bundle {
    _ = try WorkspaceBundleValidatorV4(at: bundleURL).validate()

    let legacyDefinitionURL = bundleURL.appending(
      path: "workspace.json", directoryHint: .notDirectory)
    let legacyPreferencesURL = bundleURL.appending(
      path: "preferences.json", directoryHint: .notDirectory)
    guard
      !FileManager.default.fileExists(atPath: legacyDefinitionURL.path),
      !FileManager.default.fileExists(atPath: legacyPreferencesURL.path)
    else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: bundleURL])
    }

    var definitionEnvelope = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(
      serializedBytes: try Data(contentsOf: definitionURL))
    let preferencesEnvelope = try Ldtx_Envelope_WorkspacePreferencesEnvelope(
      serializedBytes: try Data(contentsOf: preferencesURL))
    let output = try readOutputSettings()
    guard
      case .workspaceDefinitionV4(let definition) = definitionEnvelope.workspaceDefinition,
      case .workspacePreferencesV4(let preferences) = preferencesEnvelope.workspacePreferences,
      let definitionExternalID = definitionEnvelope.externalIDAsUUID,
      isUUIDv7(definitionExternalID),
      let preferencesExternalID = preferencesEnvelope.externalIDAsUUID,
      isUUIDv7(preferencesExternalID), isUUIDv7(output.externalID)
    else {
      throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: bundleURL])
    }

    var workspace = try WorkspaceInternalIDNormalizerV4.normalize(
      WorkspaceV4Bundle(
        definitionExternalID: definitionExternalID.uuidString.lowercased(),
        preferencesExternalID: preferencesExternalID.uuidString.lowercased(),
        definition: definition,
        preferences: preferences,
        outputSettingsExternalID: output.externalID.uuidString.lowercased(),
        outputSettings: output.settings,
        visionModels: try WorkspaceModelFiles.read(at: bundleURL),
        images: try WorkspaceImageFiles.read(at: bundleURL),
        launcher: WorkspaceLauncher.read(at: bundleURL)))
    // Direct stored no dimensions and ignored layer scale. Preserve its effective
    // unit scale when opening it as an automatically sized screen component.
    for index in workspace.definition.videoComponents.indices {
      guard
        case .directScreenCaptureVideo(let legacy) =
          workspace.definition.videoComponents[index].videoComponent
      else { continue }
      workspace.definition.videoComponents[index].videoComponent = .screenCaptureVideo(
        .with {
          $0.internalID = legacy.internalID
          $0.displayName = legacy.displayName
          $0.hidesCursor = legacy.hidesCursor
        })
      guard let id = legacy.internalID else { continue }
      for key in [
        \Ldtx_Workspace_V4_WorkspacePreferencesV4.landscapeProgramPreferences,
        \.portraitProgramPreferences,
      ] {
        for program in workspace.preferences[keyPath: key].keys {
          workspace.preferences[keyPath: key][program]?.videoLayerTransforms[id]?.scaleX = nil
          workspace.preferences[keyPath: key][program]?.videoLayerTransforms[id]?.scaleY = nil
        }
      }
    }
    try WorkspaceBundleValidatorV4.validate(workspace)
    return workspace
  }

  private func readOutputSettings() throws -> WorkspaceOutputSettingsJSON {
    let url = bundleURL.appendingPathComponent(WorkspaceOutputSettingsJSON.fileName)
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch CocoaError.fileReadNoSuchFile {
      let legacy = bundleURL.appendingPathComponent(WorkspaceOutputSettingsJSON.legacyFileName)
      let envelope = try Ldtx_Envelope_WorkspaceOutputSettingsEnvelope(
        serializedBytes: Data(contentsOf: legacy))
      guard let id = envelope.externalIDAsUUID,
        case .workspaceOutputSettingsV4(let settings) = envelope.workspaceOutputSettings
      else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: legacy]) }
      return WorkspaceOutputSettingsJSON(externalID: id, settings: settings)
    }
    return try JSONDecoder().decode(WorkspaceOutputSettingsJSON.self, from: data)
  }

  private func isUUIDv7(_ value: UUID) -> Bool {
    value.uuid.6 >> 4 == 7 && value.uuid.8 & 0xc0 == 0x80
  }

}
