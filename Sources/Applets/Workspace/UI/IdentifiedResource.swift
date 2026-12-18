// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletModel

/// A Workspace resource paired with its checked internal ID, for lists that key rows by it.
///
/// ``list(_:internalID:reportMissingID:)`` checks every resource where a list is built, reports a
/// resource without an internal ID through ``WorkspaceInternalID`` and leaves it out, so the views
/// after the check never handle `nil`.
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

/// Reports a resource without an internal ID at `index` in its list.
func reportMissingInternalID(kind: StaticString, at index: Int) {
  WorkspaceInternalID.reportMissing(kind: kind, at: index)
}
