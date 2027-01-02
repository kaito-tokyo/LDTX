// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import Observation

/// Projects the document's model into window-scoped runtimes.
@MainActor
@Observable
public final class WorkspaceV4PersistenceCoordinator {
  private let workspaceSnapshot: () -> WorkspaceV4Bundle
  private let runtimeSnapshot: () -> WorkspaceV4Bundle
  private var adoptedRuntimeWorkspace: WorkspaceV4Bundle?
  private var outputPreferences: Ldtx_Workspace_V4_WorkspacePreferencesV4?
  @ObservationIgnored public var deferredScreenRemovals: () -> Set<Int64> = { [] }
  private let replaceWorkspace: (WorkspaceV4Bundle) throws -> Void
  public private(set) var url: URL?
  var runtimeWorkspaceAdopted: ((WorkspaceV4Bundle) -> Void)?

  public init(
    workspaceSnapshot: @escaping () -> WorkspaceV4Bundle,
    replaceWorkspace: @escaping (WorkspaceV4Bundle) throws -> Void,
    url: URL? = nil,
    runtimeSnapshot: (() -> WorkspaceV4Bundle)? = nil
  ) {
    self.workspaceSnapshot = workspaceSnapshot
    self.runtimeSnapshot = runtimeSnapshot ?? workspaceSnapshot
    self.replaceWorkspace = replaceWorkspace
    self.url = url
  }

  var workspace: WorkspaceV4Bundle { currentWorkspace }
  /// Canonical persisted content, without pending live preferences or output settings.
  public var persistedWorkspace: WorkspaceV4Bundle? { adoptedRuntimeWorkspace }
  public var hasPersistedWorkspace: Bool { adoptedRuntimeWorkspace != nil }
  var runtimeWorkspace: WorkspaceV4Bundle {
    let live = runtimeSnapshot()
    guard var adopted = adoptedRuntimeWorkspace else { return live }
    adopted.preferences =
      outputPreferences.map {
        Self.preferencesDuringOutput(
          live.preferences, membership: $0, removedScreens: deferredScreenRemovals())
      } ?? live.preferences
    adopted.outputSettings = live.outputSettings
    return adopted
  }

  public func adoptRuntimeWorkspace(_ workspace: WorkspaceV4Bundle) throws {
    try Self.validateRuntimeWorkspace(workspace)
    adoptedRuntimeWorkspace = workspace
    runtimeWorkspaceAdopted?(workspace)
  }

  /// Checks what the runtime relies on before it adopts `workspace`. The render graph and the
  /// recording session key resources by internal ID and require those IDs to be valid and unique,
  /// so a Workspace that breaks them is a bug: it is reported through ``WorkspaceInternalID`` and
  /// rejected instead of crashing the runtime.
  public static func validateRuntimeWorkspace(_ workspace: WorkspaceV4Bundle) throws {
    let issues = WorkspaceBundleValidatorV4.internalIDIssues(in: workspace.definition)
    guard issues.isEmpty else {
      WorkspaceInternalID.reportRejectedChange(issues)
      throw WorkspaceV4ValidationError(diagnostics: issues)
    }
    try workspace.definition.validateRichTextDocuments()
  }

  func setOutputActive(_ active: Bool) {
    if active {
      if outputPreferences == nil { outputPreferences = runtimeSnapshot().preferences }
    } else {
      outputPreferences = nil
    }
  }

  /// A reload can remove both a layer and its presentation. Keep the last
  /// live order and settings, including edits since Start and earlier reloads.
  public func retainPresentationBeforeReload() {
    guard let outputPreferences else { return }
    self.outputPreferences = Self.preferencesDuringOutput(
      runtimeSnapshot().preferences, membership: outputPreferences,
      removedScreens: deferredScreenRemovals())
  }

  nonisolated static func preferencesDuringOutput(
    _ proposed: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    membership: Ldtx_Workspace_V4_WorkspacePreferencesV4,
    removedScreens: Set<Int64> = []
  ) -> Ldtx_Workspace_V4_WorkspacePreferencesV4 {
    var result = proposed
    func preserveMembership(
      _ values: inout [Int64: Ldtx_Workspace_V4_ProgramPreferences],
      _ baseline: [Int64: Ldtx_Workspace_V4_ProgramPreferences]
    ) {
      for id in Set(values.keys).union(baseline.keys) {
        let previous = baseline[id] ?? .init()
        var current = values[id] ?? .init()
        let expected = previous.videoLayerInternalIds
        let proposed = current.videoLayerInternalIds
        // Reusing a screen's ID for another component does not restore the
        // screen. Its new order or presentation could expose the old input.
        let retained = removedScreens.intersection(expected)
        if retained.isEmpty {
          guard proposed.sorted() != expected.sorted() else { continue }
          current.videoLayerInternalIds = expected
        } else {
          current.videoLayerInternalIds = orderAroundScreens(
            retained, previous: expected, proposed: proposed)
        }
        // Restoring an ID alone would reveal hidden or cropped content. Layers
        // still present keep their live settings, including explicit resets.
        for layer in Set(expected).subtracting(proposed).union(retained) {
          current.videoLayerTransforms[layer] = previous.videoLayerTransforms[layer]
          current.videoLayerHidden[layer] = previous.videoLayerHidden[layer]
        }
        values[id] = current
      }
    }
    preserveMembership(&result.landscapeProgramPreferences, membership.landscapeProgramPreferences)
    preserveMembership(&result.portraitProgramPreferences, membership.portraitProgramPreferences)
    return result
  }

  /// Keep each screen between the same layers, even when its editor row
  /// disappears or belongs to another component. Each side can reorder
  /// independently, including multiple occurrences of the same layer.
  private nonisolated static func orderAroundScreens(
    _ screens: Set<Int64>, previous: [Int64], proposed: [Int64]
  ) -> [Int64] {
    var remaining = proposed.filter { !screens.contains($0) }[...]
    var result = previous
    for group in previous.split(whereSeparator: screens.contains) {
      let next = remaining.prefix(group.count)
      guard next.count == group.count else { return previous }
      if group.sorted() == next.sorted() {
        result.replaceSubrange(group.indices, with: next)
      }
      remaining = remaining.dropFirst(group.count)
    }
    return remaining.isEmpty ? result : previous
  }

  func replaceWorkspaceState(_ workspace: WorkspaceV4Bundle) throws {
    try replaceWorkspace(workspace)
  }

  private var currentWorkspace: WorkspaceV4Bundle { workspaceSnapshot() }

  /// Synchronizes the formal document URL without changing content or save state.
  public func setDocumentURL(_ url: URL?) { self.url = url }
}
