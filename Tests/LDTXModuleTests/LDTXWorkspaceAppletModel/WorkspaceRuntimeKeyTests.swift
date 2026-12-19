// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
@testable import LDTXWorkspaceAppletModel
import Testing

@Suite("Workspace runtime key", .tags(.easy))
struct WorkspaceRuntimeKeyUnitTestSuite {
  @Test("LUB-1064: A runtime key reads back the internal ID it was derived from")
  func runtimeKeyRoundTrips() {
    let id = LdtxInternalID.make(milliseconds: 1_800_000_000_000)
    expectEqual(WorkspaceRuntimeKey.internalID(in: WorkspaceRuntimeKey.key(for: id)), id)
    expectTrue(WorkspaceRuntimeKey.internalID(in: "Desk Mic") == nil)
    expectTrue(WorkspaceRuntimeKey.internalID(in: "v4-") == nil)
  }

  @Test("LUB-1064: Core Audio UIDs are keyed by the runtime keys of Audio Input Devices")
  func coreAudioDeviceUIDsUseRuntimeKeys() {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [
      .with { $0.internalID = 3 }, .with { $0.internalID = 32771 }, .with { $0.internalID = 65539 },
    ]
    let assignments: [Int64: WorkspacePhysicalDeviceID] = [
      3: .coreAudioDevice(uid: "mic"), 32771: .avCaptureDevice(uniqueID: "camera"),
    ]
    let uids = WorkspaceRuntimeKey.coreAudioDeviceUIDs(of: definition) { assignments[$0] }
    expectEqual(uids, [WorkspaceRuntimeKey.key(for: 3): "mic"])
  }
}
