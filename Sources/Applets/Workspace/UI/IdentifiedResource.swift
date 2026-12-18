// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import os

/// A Workspace resource paired with its checked internal ID, for lists that key rows by it.
///
/// A resource's internal ID is never `nil` by rule. The proto types admit `nil`, but one appearing
/// in the app is a bug. ``list(_:internalID:reportMissingID:)`` checks every resource where a list
/// is built, reports a resource without an internal ID and leaves it out, so the views after the
/// check never handle `nil`.
struct IdentifiedResource<Definition>: Identifiable {
  let id: Int64
  let definition: Definition

  static func list(
    _ definitions: [Definition], internalID: (Definition) -> Int64?,
    reportMissingID: (_ index: Int) -> Void
  ) -> [IdentifiedResource] {
    definitions.enumerated().compactMap { index, definition in
      guard let id = internalID(definition) else {
        reportMissingID(index)
        return nil
      }
      return IdentifiedResource(id: id, definition: definition)
    }
  }
}

private let resourceListLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "ResourceList")

/// Reports a resource without an internal ID. A debug build stops at an assertion; a release build
/// records a fault. Only the resource's kind and position are logged, never its name.
func reportMissingInternalID(kind: StaticString, at index: Int) {
  #if DEBUG
    assertionFailure("The \(kind) at index \(index) has no internal ID.")
  #else
    resourceListLogger.fault(
      "The \(String(describing: kind), privacy: .public) at index \(index, privacy: .public) has no internal ID."
    )
  #endif
}
