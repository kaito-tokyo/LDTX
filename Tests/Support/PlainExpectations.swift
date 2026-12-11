// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

// Plain-function replacements for Swift Testing's #expect and #require.
// The macros expand into large closures that dominate test build time; these
// functions record the same issues through Issue.record without expansion.
// Keep a copy in sync at
// Packages/LDTXCorelibs/Tests/LDTXCorelibsTests/PlainExpectations.swift.

import Testing

/// The error thrown by `require` when a requirement fails.
struct RequirementFailure: Error, CustomStringConvertible {
  let description: String
}

private func location(
  _ fileID: String, _ filePath: String, _ line: Int, _ column: Int
) -> SourceLocation {
  SourceLocation(fileID: fileID, filePath: filePath, line: line, column: column)
}

/// Records an issue when `condition` is false.
func expectTrue(
  _ condition: Bool, _ comment: Comment? = nil,
  fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column
) {
  if !condition {
    Issue.record(
      comment ?? "Expectation failed", sourceLocation: location(fileID, filePath, line, column))
  }
}

/// Records an issue showing both values when `actual` differs from `expected`.
func expectEqual<T: Equatable>(
  _ actual: T, _ expected: T, _ comment: Comment? = nil,
  fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column
) {
  if actual != expected {
    var message =
      "Expectation failed: \(String(describing: actual)) == \(String(describing: expected))"
    if let comment { message += ": \(comment.rawValue)" }
    Issue.record(
      Comment(rawValue: message), sourceLocation: location(fileID, filePath, line, column))
  }
}

/// Returns `value`, or ends the test by throwing when it is nil.
@discardableResult
func require<T>(
  _ value: T?, _ comment: Comment? = nil,
  fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column
) throws -> T {
  guard let value else {
    throw RequirementFailure(
      description: "\(comment?.rawValue ?? "Required value was nil") at \(fileID):\(line):\(column)"
    )
  }
  return value
}

/// Ends the test by throwing when `condition` is false.
func require(
  _ condition: Bool, _ comment: Comment? = nil,
  fileID: String = #fileID, filePath: String = #filePath, line: Int = #line, column: Int = #column
) throws {
  if !condition {
    throw RequirementFailure(
      description: "\(comment?.rawValue ?? "Requirement failed") at \(fileID):\(line):\(column)")
  }
}
