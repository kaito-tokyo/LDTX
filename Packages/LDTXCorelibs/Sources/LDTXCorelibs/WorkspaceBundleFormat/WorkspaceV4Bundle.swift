// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

public struct WorkspaceV4Bundle: Equatable, Sendable {
  public var definitionExternalID: String?
  public var preferencesExternalID: String?
  public var outputSettingsExternalID: String?
  public var definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4
  public var preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4
  public var outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4
  public var visionModels: [Int64: URL]
  /// Image files shown by Image Video Components, keyed by image ID.
  public var images: [Int64: URL]
  /// Links the user opens with this Workspace. Not part of output; see `WorkspaceLauncher`.
  public var launcher: WorkspaceLauncher

  public init(
    definitionExternalID: String? = nil,
    preferencesExternalID: String? = nil,
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    outputSettingsExternalID: String? = nil,
    outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 = .init(),
    visionModels: [Int64: URL] = [:],
    images: [Int64: URL] = [:],
    launcher: WorkspaceLauncher = WorkspaceLauncher()
  ) {
    self.definitionExternalID = definitionExternalID
    self.preferencesExternalID = preferencesExternalID
    self.definition = definition
    self.preferences = preferences
    self.outputSettingsExternalID = outputSettingsExternalID
    self.outputSettings = outputSettings
    self.visionModels = visionModels
    self.images = images
    self.launcher = launcher
  }
}
