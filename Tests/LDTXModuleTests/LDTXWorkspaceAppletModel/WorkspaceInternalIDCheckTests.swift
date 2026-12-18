// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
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
}
