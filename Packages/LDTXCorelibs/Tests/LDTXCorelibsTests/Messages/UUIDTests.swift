// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXMessages
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite
struct UUIDUnitTestSuite {
  @Test("LUB-1000: Uses rfc9562 byte order") func usesRFC9562ByteOrder() throws {
    let uuid = try require(UUID(uuidString: "01912345-6789-7abc-8def-0123456789ab"))
    var definition = Ldtx_Envelope_WorkspaceDefinitionEnvelope()
    definition.externalIDAsUUID = uuid
    expectEqual(
      definition.externalID,
      Data([
        0x01, 0x91, 0x23, 0x45, 0x67, 0x89, 0x7a, 0xbc,
        0x8d, 0xef, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab,
      ]))
    expectEqual(definition.externalIDAsUUID, uuid)
    let restored = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(
      serializedBytes: definition.serializedData())
    expectTrue((restored.externalID != nil))
    expectEqual(restored.externalIDAsUUID, uuid)
    var preferences = Ldtx_Envelope_WorkspacePreferencesEnvelope()
    preferences.externalIDAsUUID = uuid
    try expectEqual(
      Ldtx_Envelope_WorkspacePreferencesEnvelope(
        serializedBytes: preferences.serializedData()
      ).externalIDAsUUID, uuid)
  }

  @Test("LUB-1000: Rejects invalid lengths", arguments: [0, 15, 17])
  func rejectsInvalidLengths(count: Int) {
    var definition = Ldtx_Envelope_WorkspaceDefinitionEnvelope()
    definition.externalID = Data(repeating: 0, count: count)
    expectTrue(definition.externalIDAsUUID == nil)
    var preferences = Ldtx_Envelope_WorkspacePreferencesEnvelope()
    preferences.externalID = definition.externalID
    expectTrue(preferences.externalIDAsUUID == nil)
  }
  @Test("LUB-1000: Unset external IDs read as nil UUID") func unsetExternalIDsReadAsNilUUID() throws
  {
    let zero = Data(repeating: 0, count: 16)
    let definition = Ldtx_Envelope_WorkspaceDefinitionEnvelope()
    let preferences = Ldtx_Envelope_WorkspacePreferencesEnvelope()
    let output = Ldtx_Envelope_WorkspaceOutputSettingsEnvelope()
    expectTrue(definition.externalID == nil)
    expectTrue(preferences.externalID == nil)
    expectTrue(output.externalID == nil)
    expectTrue(definition.externalIDAsUUID == nil)
    expectTrue(
      (definition.externalID == nil) && (preferences.externalID == nil)
        && (output.externalID == nil))
    try expectTrue(definition.serializedData().isEmpty)
    try expectTrue(preferences.serializedData().isEmpty)
    try expectTrue(output.serializedData().isEmpty)
    var explicit = definition
    explicit.externalID = zero
    expectTrue((explicit.externalID != nil))
    let restored = try Ldtx_Envelope_WorkspaceDefinitionEnvelope(
      serializedBytes: explicit.serializedData())
    expectTrue((restored.externalID != nil))
    expectEqual(restored.externalID, zero)
    explicit.externalID = nil
    expectTrue((explicit.externalID == nil))
    expectTrue(explicit.externalID == nil)
  }

}
