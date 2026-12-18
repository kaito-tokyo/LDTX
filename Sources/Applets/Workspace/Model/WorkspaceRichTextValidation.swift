// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXRichText

extension Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
  public func validateRichTextDocuments() throws {
    for wrapper in videoComponents {
      if case .dynamicText(let component) = wrapper.videoComponent {
        guard let document = component.rtfdDocument else { throw NanopbError.malformed }
        _ = try LDTXRichTextDocument(rtfd: document)
      }
    }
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
