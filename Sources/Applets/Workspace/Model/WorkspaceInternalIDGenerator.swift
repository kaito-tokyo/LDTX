// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

/// Issues entity IDs, each with sub number 1 under a millisecond part no other ID uses.
///
/// Every ID of the app comes from `shared`, so two IDs issued in one millisecond never
/// coincide, whichever part of the app asks.
@MainActor
public final class WorkspaceInternalIDGenerator {
  public static let shared = WorkspaceInternalIDGenerator()

  private let clock: () -> Date
  private let sleep: (TimeInterval) -> Void
  private var issuedMilliseconds: Set<Int64> = []

  public convenience init() {
    self.init(clock: Date.init, sleep: { Thread.sleep(forTimeInterval: $0) })
  }

  init(clock: @escaping () -> Date, sleep: @escaping (TimeInterval) -> Void) {
    self.clock = clock
    self.sleep = sleep
  }

  public func next(existingIDs: Set<Int64> = []) -> Int64 {
    let taken = Set(existingIDs.map(LdtxInternalID.milliseconds(of:)))
    while true {
      let milliseconds =
        Int64(max(0, clock().timeIntervalSince1970 * 1_000)) & LdtxInternalID.maximumMilliseconds
      if !taken.contains(milliseconds), issuedMilliseconds.insert(milliseconds).inserted {
        return LdtxInternalID.make(milliseconds: milliseconds)
      }
      // Intentionally block MainActor for 1 ms before generating another candidate.
      sleep(0.001)
    }
  }

  public func next(
    in definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4, additionalIDs: Set<Int64> = []
  ) -> Int64 {
    let ids = Set(
      WorkspaceInternalID.checkedIDs(
        definition.audioDevices, of: "Audio Input Device", internalID: \.internalID)
    )
    .union(
      WorkspaceInternalID.checkedIDs(
        definition.videoComponents, of: "Video Component", internalID: \.internalID)
    )
    .union(
      WorkspaceInternalID.checkedIDs(definition.programs, of: "Program", internalID: \.internalID)
    )
    .union(
      WorkspaceInternalID.checkedIDs(definition.visions, of: "Vision", internalID: \.internalID)
    )
    .union(additionalIDs)
    return next(existingIDs: ids)
  }

  /// An ID unused by the entities, models and images of `workspace`.
  public func next(in workspace: WorkspaceV4Bundle) -> Int64 {
    next(
      in: workspace.definition,
      additionalIDs: Set(workspace.visionModels.keys).union(workspace.images.keys))
  }
}
