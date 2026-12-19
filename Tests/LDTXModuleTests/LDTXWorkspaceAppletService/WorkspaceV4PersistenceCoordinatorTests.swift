// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
@testable import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
@testable import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletStore
@testable import LDTXWorkspaceAppletUI
import LDTXYouTubeRTMPS
import Observation
import Security
import Synchronization
import Testing

@MainActor
@Suite("Version 4 Workspace persistence coordinator", .tags(.medium))
struct WorkspaceV4PersistenceCoordinatorIntegrationTestSuite {
  @Test("LUB-1029: Persisted baseline remains independent of pending live settings")
  func persistedBaselineRemainsIndependentOfPendingLiveSettings() throws {
    let saved = cleanWorkspace(displayName: "Saved")
    let box = WorkspaceBox(saved)
    let coordinator = makeCoordinator(box)
    try coordinator.adoptRuntimeWorkspace(saved)
    box.workspace.preferences.audioChannelGainsDecibels[7, default: .init()].set(num: -10, den: 10)
    box.workspace.outputSettings.recordingEnabled = true
    expectTrue(coordinator.runtimeWorkspace != saved)
    expectEqual(coordinator.persistedWorkspace, saved)
    expectEqual(coordinator.runtimeWorkspace.preferences, box.workspace.preferences)
    expectEqual(coordinator.runtimeWorkspace.outputSettings, box.workspace.outputSettings)
  }

  @Test("LUB-1064: The runtime rejects a Workspace with duplicate internal IDs instead of crashing")
  func runtimeRejectsDuplicateInternalIDs() throws {
    let saved = cleanWorkspace(displayName: "Saved")
    let coordinator = makeCoordinator(WorkspaceBox(saved))
    try coordinator.adoptRuntimeWorkspace(saved)
    var duplicated = saved
    duplicated.definition.audioDevices = [
      .with { $0.internalID = 3 }, .with { $0.internalID = 3 },
    ]
    let rejected = Mutex<[[String]]>([])
    let report: WorkspaceInternalID.ChangeReport = { issues in
      rejected.withLock { $0.append(issues.map(\.path)) }
    }
    WorkspaceInternalID.$reportRejectedChange.withValue(report) {
      #expect(throws: WorkspaceV4ValidationError.self) {
        try coordinator.adoptRuntimeWorkspace(duplicated)
      }
    }
    expectEqual(coordinator.runtimeWorkspace.definition, saved.definition)
    expectEqual(
      rejected.withLock { $0 },
      [["definition.audio_devices[0].internal_id", "definition.audio_devices[1].internal_id"]])
  }

  @Test("LUB-1064: Generated IDs are entity IDs of the current millisecond without sleeping")
  func generatedIDsAreEntityIDsOfTheCurrentMillisecondWithoutSleeping() {
    let milliseconds: Int64 = 1_800_000_000_000
    let generator = WorkspaceInternalIDGenerator(
      clock: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) },
      sleep: { _ in Issue.record("Unexpected collision sleep") })
    let id = generator.next()
    expectEqual(id, (milliseconds << 15) | 3)
    expectEqual(LdtxInternalID.milliseconds(of: id), milliseconds)
    expectEqual(LdtxInternalID.sub(of: id), 1)
  }

  @Test("LUB-1064: Generated IDs block one millisecond for every collision and read clock again")
  func generatedIDsBlockOneMillisecondForEveryCollisionAndReadClockAgain() {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var sleeps: [TimeInterval] = []
    var clockReads = 0
    let generator = WorkspaceInternalIDGenerator(
      clock: {
        clockReads += 1
        return now
      },
      sleep: { duration in
        sleeps.append(duration)
        if sleeps.count == 2 { now = now.addingTimeInterval(1) }
      })
    let first = generator.next()
    let second = generator.next()
    expectTrue(first != second)
    expectEqual(sleeps, [0.001, 0.001])
    expectEqual(clockReads, 4)
    expectEqual(LdtxInternalID.milliseconds(of: second), 1_800_000_001_000)
  }

  @Test(
    "LUB-1064: Generated IDs avoid the millisecond of every workspace resource and additional ID")
  func generatedIDsAvoidTheMillisecondOfEveryWorkspaceResourceAndAdditionalID() {
    var milliseconds: Int64 = 1_800_000_000_000
    func id(_ offset: Int64, sub: Int64) -> Int64 {
      LdtxInternalID.make(milliseconds: 1_800_000_000_000 + offset, sub: sub)
    }
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.audioDevices = [.with { $0.internalID = id(0, sub: 1) }]
    definition.videoComponents = [
      .with { $0.videoComponent = .vfxSource(.with { $0.internalID = id(1, sub: 2) }) }
    ]
    definition.programs = [.with { $0.internalID = id(2, sub: 1) }]
    definition.visions = [.with { $0.vision = .ocrVision(.with { $0.internalID = id(3, sub: 9) }) }]
    var sleeps: [TimeInterval] = []
    let generator = WorkspaceInternalIDGenerator(
      clock: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) },
      sleep: {
        sleeps.append($0)
        milliseconds += 1
      })
    let generated = generator.next(in: definition, additionalIDs: [id(4, sub: 1)])
    expectEqual(generated, id(5, sub: 1))
    expectEqual(sleeps, Array(repeating: 0.001, count: 5))
  }

  @Test("LUB-1064: Generated IDs for a Workspace avoid its model and image IDs")
  func generatedIDsAvoidModelAndImageIDs() {
    var milliseconds: Int64 = 1_800_000_000_000
    func id(_ offset: Int64) -> Int64 {
      LdtxInternalID.make(milliseconds: 1_800_000_000_000 + offset)
    }
    var workspace = WorkspaceV4Bundle(definition: .init(), preferences: .init())
    workspace.definition.programs = [.with { $0.internalID = id(0) }]
    workspace.visionModels[id(1)] = URL(fileURLWithPath: "/Model.mlmodel")
    workspace.images[id(2)] = URL(fileURLWithPath: "/Image.png")
    let generator = WorkspaceInternalIDGenerator(
      clock: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) },
      sleep: { _ in milliseconds += 1 })
    expectEqual(generator.next(in: workspace), id(3))
  }

  @Test("LUB-1064: Generated IDs reject issued milliseconds after clock rollback")
  func generatedIDsRejectIssuedMillisecondsAfterClockRollback() {
    let original: Int64 = 1_800_000_000_000
    var milliseconds = original
    var sleeps: [TimeInterval] = []
    let generator = WorkspaceInternalIDGenerator(
      clock: { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) },
      sleep: {
        sleeps.append($0)
        milliseconds += 2
      })
    let first = generator.next()
    milliseconds = original + 1_000
    let second = generator.next()
    milliseconds = original
    let third = generator.next()
    expectEqual(Set([first, second, third]).count, 3)
    expectEqual(LdtxInternalID.milliseconds(of: third), original + 2)
    expectEqual(sleeps, [0.001])
  }

  private final class ObservationFlag: @unchecked Sendable {
    var didChange = false
  }

  @Test("LUB-1029: loads a package without writing or replacing current edits")
  func loadsWithoutWritingOrMarkingSaved() throws {
    let rootURL = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: rootURL) }
    let packageURL = rootURL.appendingPathComponent("Workspace.ldtxworkspace")
    let box = WorkspaceBox(cleanWorkspace(displayName: "Unite"))
    let coordinator = makeCoordinator(box)

    try WorkspaceBundleWriterV4().write(box.workspace, to: packageURL)
    let reloaded = try coordinator.load(at: packageURL)

    expectEqual(reloaded.definition.displayName, "Unite")
    box.workspace.definition.displayName = "Pending"
    try expectEqual(coordinator.load(at: packageURL).definition.displayName, "Unite")
    expectEqual(coordinator.workspace.definition.displayName, "Pending")
  }

  @Test("LUB-1057: keeps app-local state keyed by package path and reloads it")
  func keysAndReloadsAppLocalStateByPackagePath() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let original = URL(fileURLWithPath: "/tmp/Original.ldtxworkspace")
    let savedAs = URL(fileURLWithPath: "/tmp/SavedAs.ldtxworkspace")
    appletData.setState(WorkspaceLocalState(selectedProgramInternalID: 229_379), for: original)
    expectEqual(appletData.state(for: original).selectedProgramInternalID, 229_379)
    expectTrue(appletData.state(for: savedAs).selectedProgramInternalID == nil)

    let reopenedAppletData = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(reopenedAppletData.state(for: original).selectedProgramInternalID, 229_379)
    expectTrue(reopenedAppletData.state(for: savedAs).selectedProgramInternalID == nil)
  }

  @Test("Reloaded app-local state and device assignments move to sub number 1")
  func reloadedAppLocalStateMovesToSubNumberOne() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/tmp/Legacy.ldtxworkspace")
    let program = LdtxInternalID.make(milliseconds: 1_800_000_000_000, sub: 9)
    let audio = LdtxInternalID.make(milliseconds: 1_800_000_000_001, sub: 2)
    let camera = LdtxInternalID.make(milliseconds: 1_800_000_000_002, sub: 3)
    let current = LdtxInternalID.entityID(of: camera)
    appletData.setState(
      WorkspaceLocalState(
        selectedProgramInternalID: program, monitorAudioInputDeviceInternalIDs: [audio]),
      for: url)
    appletData.setPhysicalDeviceID(.coreAudioDevice(uid: "mic"), for: audio)
    appletData.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "old"), for: camera)
    appletData.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "new"), for: current)

    let reopened = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(
      reopened.state(for: url).selectedProgramInternalID, LdtxInternalID.entityID(of: program))
    expectEqual(
      reopened.state(for: url).monitorAudioInputDeviceInternalIDs,
      [LdtxInternalID.entityID(of: audio)])
    expectEqual(
      reopened.physicalDeviceID(for: LdtxInternalID.entityID(of: audio)),
      .coreAudioDevice(uid: "mic"))
    expectEqual(reopened.physicalDeviceID(for: current), .avCaptureDevice(uniqueID: "new"))
    expectEqual(reopened.physicalDeviceIDsByResourceInternalID.count, 2)
  }

  @Test("LUB-1057: publishes app-local state changes to observers")
  func publishesAppLocalStateChanges() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let workspaceURL = URL(fileURLWithPath: "/tmp/Observable.ldtxworkspace")
    let observationFlag = ObservationFlag()

    withObservationTracking {
      _ = appletData.state(for: workspaceURL).selectedProgramInternalID
    } onChange: {
      observationFlag.didChange = true
    }

    appletData.setState(WorkspaceLocalState(selectedProgramInternalID: 7), for: workspaceURL)

    expectTrue(observationFlag.didChange)
    expectEqual(appletData.state(for: workspaceURL).selectedProgramInternalID, 7)
  }

  @Test("LUB-1057: persists all app-local fields deterministically")
  func persistsAllAppLocalFields() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let url = URL(fileURLWithPath: "/tmp/Workspace.ldtxworkspace")
    let state = WorkspaceLocalState(
      selectedProgramInternalID: 1_376_259,
      monitorAudioInputDeviceInternalIDs: [163843],
      landscapeYouTubeLiveStreamID: "landscape",
      portraitYouTubeLiveStreamID: "portrait")
    appletData.setState(state, for: url)
    let reopened = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(reopened.state(for: url), state)
  }

  @Test("LUB-1057: Device assignments persist independently of workspace ur ls")
  func deviceAssignmentsPersistIndependentlyOfWorkspaceURLs() throws {
    let suite = "SharedDeviceAssignments.\(UUID())"
    let defaults = try require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    let first = URL(fileURLWithPath: "/tmp/First.ldtxworkspace")
    let second = URL(fileURLWithPath: "/tmp/Second.ldtxworkspace")
    appletData.setState(.init(selectedProgramInternalID: 229379), for: first)
    appletData.setPhysicalDeviceID(.avCaptureDevice(uniqueID: "camera"), for: 98307)
    appletData.setPhysicalDeviceID(.coreAudioDevice(uid: "mic"), for: 163843)
    appletData.copyState(from: first, to: second)
    let reopened = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(reopened.physicalDeviceID(for: 98307), .avCaptureDevice(uniqueID: "camera"))
    expectEqual(reopened.physicalDeviceID(for: 163843), .coreAudioDevice(uid: "mic"))
    expectTrue(reopened.physicalDeviceID(for: 131075) == nil)
    expectEqual(reopened.state(for: second).selectedProgramInternalID, 229379)
    reopened.setPhysicalDeviceID(nil, for: 98307)
    expectTrue(WorkspaceAppletData(userDefaults: defaults).physicalDeviceID(for: 98307) == nil)
    expectEqual(
      WorkspaceAppletData(userDefaults: defaults).physicalDeviceID(for: 163843),
      .coreAudioDevice(uid: "mic"))
    defaults.set(Data([0xff]), forKey: "tokyo.kaito.ldtx.input-device-assignments.v1")
    expectTrue(
      WorkspaceAppletData(userDefaults: defaults).physicalDeviceIDsByResourceInternalID.isEmpty)
  }

  @Test("LUB-1057: Discards old Protobuf store and persists new local state")
  func discardsOldProtobufStoreAndPersistsNewLocalState() throws {
    let suiteName = "WorkspaceAppletDataPropertyListTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let oldKey = "tokyo.kaito.ldtx.workspace-local-state.v1"
    let newKey = "tokyo.kaito.ldtx.workspace-local-state.v2"
    // Protobuf fixture: one path-keyed state with selected Program ID 42.
    let path = Array("/tmp/Workspace.ldtxworkspace".utf8)
    let entry = [UInt8(0x0a), UInt8(path.count)] + path + [0x12, 0x02, 0x08, 0x2a]
    let oldData = Data([UInt8(0x0a), UInt8(entry.count)] + entry)
    defaults.set(oldData, forKey: oldKey)

    let url = URL(fileURLWithPath: "/tmp/Workspace.ldtxworkspace")
    let appletData = WorkspaceAppletData(userDefaults: defaults)
    expectEqual(appletData.state(for: url), WorkspaceLocalState())

    let state = WorkspaceLocalState(
      selectedProgramInternalID: 557059,
      monitorAudioInputDeviceInternalIDs: [163843],
      landscapeYouTubeLiveStreamID: "landscape",
      portraitYouTubeLiveStreamID: "portrait")
    appletData.setState(state, for: url)

    expectTrue(defaults.data(forKey: oldKey) == nil)
    expectEqual(defaults.data(forKey: newKey)?.starts(with: Data("bplist".utf8)), true)
    expectEqual(WorkspaceAppletData(userDefaults: defaults).state(for: url), state)
  }

  @Test("LUB-1057: persists stream key configurations through the Keychain interface")
  func persistsStreamKeyConfigurations() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    let appletData = WorkspaceAppletData(
      userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
    let configurations = [
      YouTubeRTMPSStreamKeyConfiguration(
        id: "landscape", name: "Landscape", streamURL: "rtmps://a.rtmp.youtube.com/live2",
        streamKey: "example-key")
    ]

    try appletData.saveYouTubeStreamKeyConfigurations(configurations)

    try expectEqual(appletData.loadYouTubeStreamKeyConfigurations(), configurations)
    expectEqual(appletData.youtubeStreamKeyConfigurations, configurations)
  }

  @Test("LUB-1057: rejects duplicate stream keys before writing to Keychain")
  func rejectsDuplicateStreamKeys() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    let appletData = WorkspaceAppletData(
      userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
    let configurations = ["one", "two"].map { id in
      YouTubeRTMPSStreamKeyConfiguration(
        id: id, name: id, streamURL: "rtmps://a.rtmp.youtube.com/live2", streamKey: "same-key")
    }

    #expect(
      throws: StreamKeyConfigurationError.saveFailed(
        .youtube, cause: "Two configurations have the same stream key.")
    ) {
      try appletData.saveYouTubeStreamKeyConfigurations(configurations)
    }
    expectTrue(keychain.items.isEmpty)
  }

  @Test("Stores stream key configurations in the data-protection keychain")
  func storesStreamKeyConfigurationsInTheDataProtectionKeychain() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    let key = FakeDataProtectionKeychain.Key(
      dataProtection: true, service: WorkspaceAppletData.streamKeyKeychainService,
      account: WorkspaceAppletData.streamKeyKeychainAccount)
    keychain.seed(key, .init(data: Data("[]".utf8), accessibility: nil))
    let appletData = WorkspaceAppletData(
      userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
    let configurations = [
      YouTubeRTMPSStreamKeyConfiguration(
        id: "landscape", name: "Landscape", streamURL: "rtmps://a.rtmp.youtube.com/live2",
        streamKey: "example-key")
    ]

    try appletData.saveYouTubeStreamKeyConfigurations(configurations)

    expectEqual(Array(keychain.items.keys), [key])
    expectEqual(
      keychain.items[key]?.accessibility, DataProtectionKeychainItem.accessibility as String)
  }

  @Test("Deletes a legacy stream key collection instead of migrating it")
  func deletesALegacyStreamKeyCollectionInsteadOfMigratingIt() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    let configurations = [
      YouTubeRTMPSStreamKeyConfiguration(
        id: "landscape", name: "Landscape", streamURL: "rtmps://a.rtmp.youtube.com/live2",
        streamKey: "legacy-key")
    ]
    keychain.seed(
      .init(
        dataProtection: false, service: WorkspaceAppletData.streamKeyKeychainService,
        account: WorkspaceAppletData.streamKeyKeychainAccount),
      .init(data: try JSONEncoder().encode(configurations), accessibility: nil))
    let appletData = WorkspaceAppletData(
      userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)

    try expectTrue(appletData.loadYouTubeStreamKeyConfigurations().isEmpty)
    expectTrue(appletData.youtubeStreamKeyConfigurations.isEmpty)
    expectTrue(keychain.items.isEmpty)
  }

  @Test("Maps stream key Keychain failures without exposing key material")
  func mapsStreamKeyKeychainFailures() throws {
    let suiteName = "WorkspaceV4PersistenceCoordinatorTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    let appletData = WorkspaceAppletData(
      userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
    let configurations = [
      YouTubeRTMPSStreamKeyConfiguration(
        id: "landscape", name: "Landscape", streamURL: "rtmps://a.rtmp.youtube.com/live2",
        streamKey: "secret-key")
    ]

    keychain.fail("copyMatching", with: errSecMissingEntitlement)
    let missingEntitlement = DataProtectionKeychainItem.StatusError(
      status: errSecMissingEntitlement
    ).localizedDescription
    // The Keychain's own reason is kept, and the platform is named.
    #expect(
      throws: StreamKeyConfigurationError.loadFailed(.youtube, cause: missingEntitlement)
    ) {
      try appletData.loadYouTubeStreamKeyConfigurations()
    }
    keychain.fail("update", with: errSecMissingEntitlement)
    let error = #expect(
      throws: StreamKeyConfigurationError.saveFailed(.youtube, cause: missingEntitlement)
    ) {
      try appletData.saveYouTubeStreamKeyConfigurations(configurations)
    }
    expectEqual(error?.localizedDescription.contains("secret-key"), false)
    expectEqual(error?.localizedDescription.contains("OSStatus \(errSecMissingEntitlement)"), true)
    expectTrue(appletData.youtubeStreamKeyConfigurations.isEmpty)
  }

  private final class WorkspaceBox {
    var workspace: WorkspaceV4Bundle
    init(_ workspace: WorkspaceV4Bundle) {
      self.workspace = workspace
    }
    func replace(_ value: WorkspaceV4Bundle) throws {
      try WorkspaceBundleValidatorV4.validate(value)
      workspace = value
    }
  }

  private func makeCoordinator(_ box: WorkspaceBox, url: URL? = nil)
    -> WorkspaceV4PersistenceCoordinator
  {
    return WorkspaceV4PersistenceCoordinator(
      workspaceSnapshot: { box.workspace },
      replaceWorkspace: { try box.replace($0) },
      url: url)
  }

  private func cleanWorkspace(displayName: String) -> WorkspaceV4Bundle {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    definition.displayName = displayName
    definition.canvasConfiguration = .with {
      $0.landscapeProfileID = "sdr-landscape-1080p60"
      $0.portraitProfileID = "sdr-portrait-1080p60"
      $0.frameRate = 60
      $0.landscapeVideoBitRate = 6_000_000
      $0.portraitVideoBitRate = 6_000_000
    }
    let outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4 = .with {
      $0.youtubeSettings = .with {
        $0.ingestMode = .landscapeRtmps
      }
    }
    return WorkspaceV4Bundle(
      definition: definition, preferences: .init(), outputSettings: outputSettings)
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
