// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletUI
import Testing

@MainActor
@Suite(.tags(.easy))
struct WorkspaceAppletDataPropertyListUnitTestSuite {
  private struct LegacyLocalState: Codable {
    var state: WorkspaceLocalState
    var physicalDeviceIDsByInputDeviceInternalID: [String: [String: [String: String]]]?

    enum CodingKeys: String, CodingKey {
      case physicalDeviceIDsByInputDeviceInternalID
    }

    init(state: WorkspaceLocalState) {
      self.state = state
    }

    init(from decoder: any Decoder) throws {
      state = try WorkspaceLocalState(from: decoder)
      let container = try decoder.container(keyedBy: CodingKeys.self)
      physicalDeviceIDsByInputDeviceInternalID = try container.decodeIfPresent(
        [String: [String: [String: String]]].self,
        forKey: .physicalDeviceIDsByInputDeviceInternalID)
    }

    func encode(to encoder: any Encoder) throws {
      try state.encode(to: encoder)
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encodeIfPresent(
        physicalDeviceIDsByInputDeviceInternalID,
        forKey: .physicalDeviceIDsByInputDeviceInternalID)
    }
  }

  @Test("LUB-1057: Unreadable app-local data is kept aside and reported once")
  func unreadableDataIsKeptAndReported() throws {
    let suite = UUID().uuidString
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let key = "tokyo.kaito.ldtx.workspace-local-state.v2"
    let corrupt = Data("not a property list".utf8)
    defaults.set(corrupt, forKey: key)

    let data = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(data.loadFailures.map(\.key), [key])
    expectEqual(data.takeLoadFailures().map(\.backupKey), [key + ".unreadable"])
    expectTrue(data.takeLoadFailures().isEmpty)

    // A later write replaces the main key, but the unreadable bytes stay in the backup.
    data.setState(.init(selectedProgramInternalID: 1), for: URL(fileURLWithPath: "/tmp/A"))
    expectEqual(defaults.data(forKey: key + ".unreadable"), corrupt)

    // A second failure keeps the first backup instead of overwriting it.
    defaults.set(Data("other".utf8), forKey: key)
    _ = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(defaults.data(forKey: key + ".unreadable"), corrupt)
  }

  @Test("LUB-1057: Transient local state is only persisted after save")
  func transientLocalStateIsOnlyPersistedAfterSave() throws {
    let suite = UUID().uuidString
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let data = WorkspaceAppletData(userDefaults: defaults)
    let transient = URL(string: "ldtx-untitled://workspace/test")!
    let saved = URL(fileURLWithPath: "/tmp/Saved.ldtxworkspace")
    data.registerTransientState(at: transient)
    data.setState(.init(selectedProgramInternalID: 1_376_259), for: transient)
    expectEqual(data.state(for: transient).selectedProgramInternalID, 1_376_259)
    expectTrue(
      WorkspaceAppletData(userDefaults: defaults).state(for: transient).selectedProgramInternalID
        == nil)
    data.copyState(from: transient, to: saved)
    expectEqual(
      WorkspaceAppletData(userDefaults: defaults).state(for: saved).selectedProgramInternalID,
      1_376_259)
  }

  @Test("LUB-1057: Runtime state uses external assignments without changing path state")
  func runtimeStateUsesExternalAssignmentsWithoutChangingPathState() throws {
    let suite = "RuntimeLocalState.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let data = WorkspaceAppletData(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/tmp/RuntimeLocalState.ldtxworkspace")
    let externalID = UUID()
    var original = WorkspaceLocalState()
    original.monitorVolume = -12
    original.selectedProgramInternalID = 123
    original.recordingFolderPath = "/tmp/legacy-recordings"
    data.setState(original, for: url)
    data.recordingFolderPaths[externalID] = "/tmp/current-recordings"
    data.landscapeYouTubeLiveStreamIDs[externalID] = "landscape"
    let runtime = data.state(for: url, externalID: externalID)
    expectEqual(runtime.monitorVolume, -12)
    expectEqual(runtime.selectedProgramInternalID, 123)
    expectEqual(runtime.recordingFolderPath, "/tmp/current-recordings")
    expectEqual(runtime.landscapeYouTubeLiveStreamID, "landscape")
    expectEqual(data.state(for: url), original)
    expectEqual(data.state(for: url, externalID: nil), original)
  }

  @Test("LUB-1057: Persists recording folder in applet data")
  func persistsRecordingFolderInAppletData() throws {
    let suiteName = "RecordingFolderTest.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let externalID = UUID()
    let otherID = UUID()
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    appletData.recordingFolderPaths[externalID] = "/tmp/recordings"
    appletData.recordingFolderPaths[otherID] = "/tmp/other-recordings"
    appletData.landscapeYouTubeLiveStreamIDs[externalID] = "landscape"
    appletData.portraitYouTubeLiveStreamIDs[externalID] = "portrait"
    let restored = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(restored.recordingFolderPaths[externalID], "/tmp/recordings")
    expectEqual(restored.landscapeYouTubeLiveStreamIDs[externalID], "landscape")
    expectEqual(restored.portraitYouTubeLiveStreamIDs[externalID], "portrait")
    restored.recordingFolderPaths[externalID] = nil
    let reopened = WorkspaceAppletData(userDefaults: defaults)
    expectTrue(reopened.recordingFolderPaths[externalID] == nil)
    expectEqual(reopened.recordingFolderPaths[otherID], "/tmp/other-recordings")
  }

  @Test("Vision image saving is opt-in and persisted per Workspace")
  func persistsVisionImageSaving() throws {
    let suiteName = "VisionImageSavingTest.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let externalID = UUID()
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    expectTrue(appletData.state(for: nil, externalID: externalID).savesVisionInputImages != true)
    appletData.savesVisionInputImages[externalID] = true
    let restored = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(restored.state(for: nil, externalID: externalID).savesVisionInputImages, true)
    expectTrue(restored.state(for: nil, externalID: UUID()).savesVisionInputImages != true)
  }

  @Test("Selected recording folder persists a bookmark that a path change discards")
  func selectedRecordingFolderPersistsBookmark() throws {
    let suiteName = "RecordingFolderBookmarkTest.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "LDTXTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let externalID = UUID()
    let appletData = WorkspaceAppletData(userDefaults: defaults)

    appletData.setRecordingFolder(folder, for: externalID)
    let restored = WorkspaceAppletData(userDefaults: defaults)
    let state = restored.state(for: nil, externalID: externalID)

    expectEqual(state.recordingFolderPath, folder.standardizedFileURL.path)
    expectTrue(state.recordingFolderBookmark != nil)
    expectEqual(
      state.recordingFolderURL?.resolvingSymlinksInPath().path,
      folder.resolvingSymlinksInPath().path)

    restored.recordingFolderPaths[externalID] = "/tmp/other-recordings"
    let changed = WorkspaceAppletData(userDefaults: defaults)
      .state(for: nil, externalID: externalID)
    expectTrue(changed.recordingFolderBookmark == nil)
    expectEqual(changed.recordingFolderURL?.path, "/tmp/other-recordings")

    restored.setRecordingFolder(nil, for: externalID)
    let reset = WorkspaceAppletData(userDefaults: defaults)
      .state(for: nil, externalID: externalID)
    expectTrue(reset.recordingFolderPath == nil)
    expectTrue(reset.recordingFolderBookmark == nil)
    expectTrue(reset.recordingFolderURL == nil)
  }

  @Test("LUB-1057: Migrates output assignments to external ID once")
  func migratesOutputAssignmentsToExternalIDOnce() throws {
    let suiteName = "OutputMigrationTest.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/tmp/LegacyWorkspace.ldtxworkspace")
    let externalID = UUID()
    appletData.setState(
      .init(
        recordingFolderPath: "/tmp/legacy",
        monitorVolume: -12, landscapeYouTubeLiveStreamID: "legacy-stream"), for: url)
    appletData.migrateOutputData(from: url, externalID: externalID)
    expectEqual(appletData.recordingFolderPaths[externalID], "/tmp/legacy")
    expectEqual(appletData.landscapeYouTubeLiveStreamIDs[externalID], "legacy-stream")
    expectEqual(appletData.state(for: url).monitorVolume, -12)
    appletData.recordingFolderPaths[externalID] = nil
    appletData.migrateOutputData(from: url, externalID: externalID)
    expectTrue(appletData.recordingFolderPaths[externalID] == nil)
  }

  @Test("LUB-1057: Persists monitor volume with local state")
  func persistsMonitorVolumeWithLocalState() throws {
    let state = WorkspaceLocalState(monitorVolume: -12.5)
    let data = try PropertyListEncoder().encode(state)
    try expectEqual(
      PropertyListDecoder().decode(WorkspaceLocalState.self, from: data).monitorVolume, -12.5)
    let legacy = try PropertyListEncoder().encode(WorkspaceLocalState())
    try expectTrue(
      PropertyListDecoder().decode(WorkspaceLocalState.self, from: legacy).monitorVolume == nil)
  }

  @Test("LUB-1057: Ignores legacy assignments while retaining other local fields")
  func ignoresLegacyAssignmentsWhileRetainingOtherLocalFields() throws {
    let state = WorkspaceLocalState(
      selectedProgramInternalID: 17,
      monitorAudioInputDeviceInternalIDs: [5],
      landscapeYouTubeLiveStreamID: "landscape", portraitYouTubeLiveStreamID: "portrait")
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    var legacy = LegacyLocalState(state: state)
    legacy.physicalDeviceIDsByInputDeviceInternalID = [
      "3": ["avCaptureDevice": ["uniqueID": "legacy-camera"]]
    ]
    let oldData = try encoder.encode(legacy)
    try expectEqual(PropertyListDecoder().decode(WorkspaceLocalState.self, from: oldData), state)
    let newData = try encoder.encode(
      try PropertyListDecoder().decode(WorkspaceLocalState.self, from: oldData))
    let new = try PropertyListDecoder().decode(LegacyLocalState.self, from: newData)
    expectTrue(new.physicalDeviceIDsByInputDeviceInternalID == nil)
  }
}
