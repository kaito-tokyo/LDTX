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
  /// Remember the most recently accepted order for each Program and Canvas.
  /// Updating this projection must not invalidate observers reading the Workspace.
  private final class OutputPresentation {
    var accepted: Ldtx_Workspace_V4_WorkspacePreferencesV4

    init(_ preferences: Ldtx_Workspace_V4_WorkspacePreferencesV4) { accepted = preferences }

    func project(
      _ live: Ldtx_Workspace_V4_WorkspacePreferencesV4, removedScreens: Set<Int64>
    ) -> Ldtx_Workspace_V4_WorkspacePreferencesV4 {
      accepted = WorkspaceV4PersistenceCoordinator.preferencesDuringOutput(
        live, membership: accepted, removedScreens: removedScreens)
      return accepted
    }
  }

  private var outputPresentation: OutputPresentation?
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
      outputPresentation?.project(live.preferences, removedScreens: deferredScreenRemovals())
      ?? live.preferences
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
      if outputPresentation == nil {
        outputPresentation = OutputPresentation(runtimeSnapshot().preferences)
      }
    } else {
      outputPresentation = nil
    }
  }

  /// A reload can remove both a layer and its presentation. Keep the last
  /// live order and settings, including edits since Start and earlier reloads.
  public func retainPresentationBeforeReload() {
    _ = outputPresentation?.project(
      runtimeSnapshot().preferences, removedScreens: deferredScreenRemovals())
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
    // A replacement is free to move in the editor. Its position can only
    // help disambiguate a change in copies of a layer shared across groups.
    var known = Set<Int64>()
    var sharedLayers = Set<Int64>()
    for group in previous.split(whereSeparator: screens.contains) {
      for id in group where known.contains(id) { sharedLayers.insert(id) }
      known.formUnion(group)
    }
    let shared = screens.intersection(proposed)
    let useBoundaries =
      !sharedLayers.isEmpty && !shared.isEmpty
      && previous.filter(sharedLayers.contains).sorted()
        != proposed.filter(sharedLayers.contains).sorted()
      && previous.filter(shared.contains) == proposed.filter(shared.contains)
    let boundaries: Set<Int64> = useBoundaries ? shared : []
    let oldSections = previous.split(
      omittingEmptySubsequences: false, whereSeparator: boundaries.contains)
    let newSections = proposed.split(
      omittingEmptySubsequences: false, whereSeparator: boundaries.contains)
    var result = previous
    for (old, new) in zip(oldSections, newSections) {
      let groups = old.split(whereSeparator: screens.contains)
      guard !groups.isEmpty else { continue }
      let rows = new.filter(known.contains)
      let counts = proposedGroupCounts(groups, rows: rows)
      var offset = 0
      for (group, count) in zip(groups, counts) {
        let candidate = rows[offset..<(offset + count)]
        offset += count
        guard group.count == count, group.sorted() == candidate.sorted() else { continue }
        result.replaceSubrange(group.indices, with: candidate)
      }
    }
    return result
  }

  /// Infer the missing boundaries without assigning a changed layer to
  /// every group that uses it. A group number here only determines the
  /// length to compare. A move across a screen still fails the membership check.
  private nonisolated static func proposedGroupCounts(
    _ groups: [ArraySlice<Int64>], rows: [Int64]
  ) -> [Int] {
    if groups.count == 1 { return [rows.count] }
    var owners: [Int64: [Int]] = [:]
    for (index, group) in groups.enumerated() {
      for id in group { owners[id, default: []].append(index) }
    }
    var totals: [Int64: Int] = [:]
    for id in rows { totals[id, default: 0] += 1 }
    if owners.mapValues(\.count) == totals { return groups.map(\.count) }
    // Valid Workspace files have unique layer IDs on each Program and Canvas.
    if owners.values.allSatisfy({ $0.count == 1 }) {
      return groups.map { group in group.reduce(0) { $0 + totals[$1, default: 0] } }
    }

    // Starting from the end, find the latest possible original occurrence
    // for each row. An extra copy before an intervening group must stay
    // before that group even if the same ID also occurs after it.
    var remaining = totals
    var upper: [Int64: Int] = [:]
    var latest = Array(repeating: 0, count: rows.count)
    var nextGroup = groups.count - 1
    for row in rows.indices.reversed() {
      let id = rows[row]
      guard let slots = owners[id] else { continue }
      remaining[id, default: 0] -= 1
      let rank = remaining[id, default: 0]
      let change = totals[id, default: 0] - slots.count
      let first = max(0, rank - max(0, change))
      var last = min(upper[id] ?? (slots.count - 1), rank + max(0, -change))
      while last > first && slots[last] > nextGroup { last -= 1 }
      latest[row] = last
      nextGroup = slots[last]
      upper[id] = change < 0 ? last - 1 : last
    }

    // Resolve ties in stack order. A deletion may skip an occurrence,
    // while a duplicate can reuse one but must never skip the next one.
    var counts = Array(repeating: 0, count: groups.count)
    var cursor: [Int64: Int] = [:]
    var previousGroup = 0
    for (row, id) in rows.enumerated() {
      if let slots = owners[id] {
        var index = min(cursor[id, default: 0], latest[row])
        if totals[id, default: 0] < slots.count {
          while index < latest[row] && slots[index] < previousGroup { index += 1 }
        }
        cursor[id] = index + 1
        previousGroup = slots[index]
      }
      counts[previousGroup] += 1
    }
    return counts
  }

  func replaceWorkspaceState(_ workspace: WorkspaceV4Bundle) throws {
    try replaceWorkspace(workspace)
  }

  private var currentWorkspace: WorkspaceV4Bundle { workspaceSnapshot() }

  /// Synchronizes the formal document URL without changing content or save state.
  public func setDocumentURL(_ url: URL?) { self.url = url }
}
