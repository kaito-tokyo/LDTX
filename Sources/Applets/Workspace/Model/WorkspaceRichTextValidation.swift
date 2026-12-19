// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXRichText

/// A Dynamic Text variable names a Vision, or a Vision item, that the Workspace does not have.
public struct WorkspaceRichTextUnknownVariableError: LocalizedError, Equatable {
  public let key: LDTXVariableKey

  public init(key: LDTXVariableKey) { self.key = key }

  public var errorDescription: String? {
    "Dynamic Text refers to {{\(key.id)/\(key.sel)}}, which no Vision in this Workspace provides."
  }
}

extension Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
  /// Checks that every Dynamic Text holds valid RTFD and that each of its variables names an item
  /// of a Vision in this Workspace. Run it after ``normalizeRichTextVariableIDs()`` when reading.
  public func validateRichTextDocuments() throws {
    let registered = Set([LDTXVariableKey: String](definition: self).keys)
    for key in try richTextVariableKeys() where !registered.contains(key) {
      throw WorkspaceRichTextUnknownVariableError(key: key)
    }
  }

  /// The variables that the Dynamic Texts refer to. Throws when a Dynamic Text has no RTFD or
  /// holds RTFD that cannot be read.
  public func richTextVariableKeys() throws -> Set<LDTXVariableKey> {
    var keys: Set<LDTXVariableKey> = []
    for wrapper in videoComponents {
      guard case .dynamicText(let component) = wrapper.videoComponent else { continue }
      guard let rtfd = component.rtfdDocument else { throw NanopbError.malformed }
      _ = try LDTXRichTextDocument(rtfd: rtfd).expanded { reference in
        keys.insert(LDTXVariableKey(id: reference.id, sel: reference.sel))
        return ""
      }
    }
    return keys
  }
}

extension Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
  /// Points Dynamic Text variables at their Vision's entity ID.
  ///
  /// Reading rewrites every Vision ID to sub number 1, but variables live inside RTFD,
  /// which the Corelibs Reader cannot parse. A variable is changed only when its ID names
  /// no Vision and the ID with sub number 1 under the same millisecond part does.
  public mutating func normalizeRichTextVariableIDs() throws {
    let visionIDs = Set(visions.compactMap(\.internalID))
    for index in videoComponents.indices {
      guard case .dynamicText(var component) = videoComponents[index].videoComponent,
        let rtfd = component.rtfdDocument,
        let mapped = try LDTXRichTextDocument(rtfd: rtfd).mappingVariableIDs({ id in
          guard let old = Int64(id), old > 0, !visionIDs.contains(old) else { return id }
          let entity = LdtxInternalID.entityID(of: old)
          return visionIDs.contains(entity) ? String(entity) : id
        })
      else { continue }
      component.rtfdDocument = mapped.rtfd
      videoComponents[index].videoComponent = .dynamicText(component)
    }
  }
}
