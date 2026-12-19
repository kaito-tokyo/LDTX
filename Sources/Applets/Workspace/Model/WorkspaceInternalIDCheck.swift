// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import os

/// Checks the internal IDs of Workspace resources.
///
/// A resource's internal ID is never `nil` by rule. The proto types admit `nil`, but one appearing
/// in the app is a bug: the bundle validator rejects it on read and write. Code that needs an ID
/// checks it here instead of skipping the resource silently, so the bug is reported. A debug build
/// stops at an assertion; a release build records a fault and the caller leaves the resource out.
/// Only the resource's kind, its position when known, and the checking call site are logged, never
/// its name.
public enum WorkspaceInternalID {
  public typealias Report =
    @Sendable (
      _ kind: StaticString, _ index: Int?, _ fileID: StaticString, _ line: UInt
    ) -> Void

  /// Receives every missing internal ID. Tests bind it to observe reports without the assertion.
  @TaskLocal public static var report: Report = reportByDefault

  /// Returns `id`, reporting it when it is missing.
  public static func checked(
    _ id: Int64?, of kind: StaticString, fileID: StaticString = #fileID, line: UInt = #line
  ) -> Int64? {
    guard let id else {
      report(kind, nil, fileID, line)
      return nil
    }
    return id
  }

  /// The internal IDs of `resources` in order. Each resource without one is reported by its
  /// position and left out.
  public static func checkedIDs<Resource>(
    _ resources: [Resource], of kind: StaticString, internalID: (Resource) -> Int64?,
    fileID: StaticString = #fileID, line: UInt = #line
  ) -> [Int64] {
    resources.enumerated().compactMap { index, resource in
      guard let id = internalID(resource) else {
        report(kind, index, fileID, line)
        return nil
      }
      return id
    }
  }

  /// Reports a resource without an internal ID, at `index` in its list when known.
  public static func reportMissing(
    kind: StaticString, at index: Int? = nil, fileID: StaticString = #fileID, line: UInt = #line
  ) {
    report(kind, index, fileID, line)
  }

  public typealias ChangeReport = @Sendable (_ issues: [WorkspaceV4ValidationIssue]) -> Void

  /// Receives the internal ID issues of every rejected edit or runtime adoption. Tests bind it to
  /// observe rejections without the assertion.
  @TaskLocal public static var reportRejectedChange: ChangeReport = reportRejectedChangeByDefault

  /// The internal ID issues that `edited` has and `current` lacks. An edit that introduces one is
  /// a bug and is not applied; ``reportRejectedChange`` receives the issues.
  public static func issuesIntroduced(
    by edited: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    over current: Ldtx_Workspace_V4_WorkspaceDefinitionV4
  ) -> [WorkspaceV4ValidationIssue] {
    let issues = WorkspaceBundleValidatorV4.internalIDIssues(in: edited)
    guard !issues.isEmpty else { return [] }
    let existing = WorkspaceBundleValidatorV4.internalIDIssues(in: current)
    return issues.filter { !existing.contains($0) }
  }

  private static let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "InternalID")

  private static func reportRejectedChangeByDefault(_ issues: [WorkspaceV4ValidationIssue]) {
    // Field paths and integrity errors carry positions and IDs, never names.
    let summary = issues.map { "\($0.path): \($0.error)" }.joined(separator: "; ")
    #if DEBUG
      assertionFailure("A Workspace change was rejected for its internal IDs: \(summary)")
    #else
      logger.fault(
        "A Workspace change was rejected for its internal IDs: \(summary, privacy: .public)")
    #endif
  }

  private static func reportByDefault(
    kind: StaticString, index: Int?, fileID: StaticString, line: UInt
  ) {
    let position = index.map { " at index \($0)" } ?? ""
    #if DEBUG
      assertionFailure(
        "The \(kind)\(position) has no internal ID.", file: fileID, line: line)
    #else
      logger.fault(
        "The \(String(describing: kind), privacy: .public)\(position, privacy: .public) has no internal ID (\(String(describing: fileID), privacy: .public):\(line, privacy: .public))."
      )
    #endif
  }
}
