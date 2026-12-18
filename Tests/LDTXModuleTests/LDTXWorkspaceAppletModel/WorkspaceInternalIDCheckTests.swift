// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletModel
import Synchronization
import Testing

private final class MissingInternalIDReports: Sendable {
  let entries = Mutex<[String]>([])
}

/// Collects the reports that ``WorkspaceInternalID`` sends while `body` runs.
func collectingMissingInternalIDs<T>(_ body: () throws -> T) rethrows -> (T, [String]) {
  let reports = MissingInternalIDReports()
  let report: WorkspaceInternalID.Report = { kind, index, _, _ in
    reports.entries.withLock { $0.append(index.map { "\(kind)@\($0)" } ?? "\(kind)") }
  }
  let value = try WorkspaceInternalID.$report.withValue(report) { try body() }
  return (value, reports.entries.withLock { $0 })
}

/// Collects the reports that ``WorkspaceInternalID`` sends while asynchronous `body` runs.
func collectingMissingInternalIDsAsync<T>(
  isolation: isolated (any Actor)? = #isolation, _ body: () async throws -> T
) async rethrows -> (T, [String]) {
  let reports = MissingInternalIDReports()
  let report: WorkspaceInternalID.Report = { kind, index, _, _ in
    reports.entries.withLock { $0.append(index.map { "\(kind)@\($0)" } ?? "\(kind)") }
  }
  let value = try await WorkspaceInternalID.$report.withValue(report) { try await body() }
  return (value, reports.entries.withLock { $0 })
}

@Suite("Workspace internal ID check", .tags(.easy))
struct WorkspaceInternalIDCheckUnitTestSuite {
  @Test("LUB-1064: A present internal ID passes the check without a report")
  func presentIDPasses() {
    let (id, reports) = collectingMissingInternalIDs {
      WorkspaceInternalID.checked(42, of: "Vision")
    }
    expectEqual(id, 42)
    expectEqual(reports, [])
  }

  @Test("LUB-1064: A missing internal ID is reported with its kind and position")
  func missingIDIsReported() {
    let (id, reports) = collectingMissingInternalIDs {
      let id = WorkspaceInternalID.checked(nil, of: "Vision")
      WorkspaceInternalID.reportMissing(kind: "Program", at: 3)
      return id
    }
    expectEqual(id, nil)
    expectEqual(reports, ["Vision", "Program@3"])
  }

  @Test("LUB-1064: Variables are registered only for Visions with internal IDs")
  func variablesReportVisionsWithoutIDs() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.visions = [
      .with { $0.vision = .ocrVision(.with { $0.internalID = 5 }) },
      .with { $0.vision = .ocrVision(.init()) },
    ]
    let (variables, reports) = collectingMissingInternalIDs {
      [LDTXVariableKey: String](definition: definition)
    }
    expectEqual(variables.keys.compactMap(\.visionID), [5])
    expectEqual(reports, ["Vision"])
  }

  @Test("LUB-1064: An internal ID list reports each resource without one by its position")
  func idListsReportMissingIDs() {
    let ids: [Int64?] = [3, nil, 7, nil]
    let (checked, reports) = collectingMissingInternalIDs {
      WorkspaceInternalID.checkedIDs(ids, of: "Program") { $0 }
    }
    expectEqual(checked, [3, 7])
    expectEqual(reports, ["Program@1", "Program@3"])
  }

  @Test("LUB-1064: Allocation reports a resource without an internal ID and avoids the others")
  @MainActor
  func allocationReportsMissingIDs() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.programs = [.with { $0.internalID = LdtxInternalID.make(milliseconds: 0) }, .init()]
    var milliseconds: Int64 = 0
    let generator = WorkspaceInternalIDGenerator(
      clock: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) },
      sleep: { _ in milliseconds += 1 })
    let (id, reports) = collectingMissingInternalIDs { generator.next(in: definition) }
    expectEqual(id, LdtxInternalID.make(milliseconds: 1))
    expectEqual(reports, ["Program@1"])
  }
}
