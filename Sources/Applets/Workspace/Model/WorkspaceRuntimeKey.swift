// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs

/// The String key under which the Program runtime knows a Workspace resource.
///
/// The Program runtime names its steps, audio channels, input mappings, Web Widgets and video
/// layer sets by String. A Workspace resource appears there under the key that ``key(for:)``
/// derives from its internal ID, and ``internalID(in:)`` reads that ID back.
public enum WorkspaceRuntimeKey {
  private static let prefix = "v4-"

  /// The runtime key of the resource with `internalID`.
  public static func key(for internalID: Int64) -> String {
    "\(prefix)\(internalID)"
  }

  /// The internal ID that `key` was derived from, or nil when `key` is not a runtime key.
  public static func internalID(in key: String) -> Int64? {
    guard key.hasPrefix(prefix) else { return nil }
    return Int64(key.dropFirst(prefix.count))
  }

  /// The Core Audio device UID assigned to each Audio Input Device of `definition`, keyed by
  /// the device's runtime key. Devices without a Core Audio assignment are left out.
  public static func coreAudioDeviceUIDs(
    of definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    physicalDeviceID: (Int64) -> WorkspacePhysicalDeviceID?
  ) -> [String: String] {
    var uids: [String: String] = [:]
    for id in WorkspaceInternalID.checkedIDs(
      definition.audioDevices, of: "Audio Input Device", internalID: \.internalID)
    {
      guard case .coreAudioDevice(let uid)? = physicalDeviceID(id) else { continue }
      uids[key(for: id)] = uid
    }
    return uids
  }
}
