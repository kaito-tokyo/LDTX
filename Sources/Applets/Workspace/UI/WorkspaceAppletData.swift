// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
import OSLog
import Observation

/// App-local data that could not be read. The stored bytes were kept under `backupKey`, so
/// the next write to `key` does not lose them.
public struct WorkspaceAppletDataUnreadableError: LocalizedError, Equatable {
  public let key: String
  public let backupKey: String

  public var errorDescription: String? {
    String(
      localized:
        "Some app settings for Workspaces could not be read and were reset. The unreadable data was kept as \(backupKey)."
    )
  }
}

private let appletDataLogger = Logger(
  subsystem: "tokyo.kaito.ldtx", category: "WorkspaceAppletData")

/// Persists app-local state for Workspace packages.
@MainActor
@Observable
public final class WorkspaceAppletData {
  public var savesVisionInputImages: [UUID: Bool] = [:] {
    didSet { persist(savesVisionInputImages, key: "save-vision-input-images") }
  }

  public var recordingFolderPaths: [UUID: String] = [:] {
    didSet {
      persist(recordingFolderPaths, key: "recording-folder-paths")
      for id in recordingFolderBookmarks.keys where recordingFolderPaths[id] != oldValue[id] {
        recordingFolderBookmarks[id] = nil
      }
    }
  }
  /// Security-scoped bookmarks for `recordingFolderPaths`; see ``SecurityScopedFolder``.
  /// A bookmark is dropped whenever its Workspace's path changes.
  @ObservationIgnored private var recordingFolderBookmarks: [UUID: Data] = [:] {
    didSet { persist(recordingFolderBookmarks, key: "recording-folder-bookmarks") }
  }
  public var landscapeYouTubeLiveStreamIDs: [UUID: String] = [:] {
    didSet { persist(landscapeYouTubeLiveStreamIDs, key: "landscape-youtube-live-stream-ids") }
  }
  public var portraitYouTubeLiveStreamIDs: [UUID: String] = [:] {
    didSet { persist(portraitYouTubeLiveStreamIDs, key: "portrait-youtube-live-stream-ids") }
  }
  /// The Twitch stream key configuration ID assigned to each Workspace, by external ID.
  public var twitchStreamKeyIDs: [UUID: String] = [:] {
    didSet { persist(twitchStreamKeyIDs, key: "twitch-stream-key-ids") }
  }

  private static func outputDataKey(_ key: String) -> String {
    "tokyo.kaito.ldtx.workspace.\(key).v1"
  }

  private func persist<Value: Encodable>(_ values: [UUID: Value], key: String) {
    write(key: Self.outputDataKey(key)) { try PropertyListEncoder().encode(values) }
  }

  /// Stores the encoded value, or logs why it cannot be encoded and keeps the stored data.
  private func write(key: String, _ encode: () throws -> Data) {
    do {
      userDefaults.set(try encode(), forKey: key)
    } catch {
      appletDataLogger.fault(
        "app-local data not written key=\(key, privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
      )
    }
  }

  /// Data that failed to load since the last ``takeLoadFailures()``.
  public private(set) var loadFailures: [WorkspaceAppletDataUnreadableError] = []

  /// Returns the load failures not yet reported, so that each is reported once.
  public func takeLoadFailures() -> [WorkspaceAppletDataUnreadableError] {
    defer { loadFailures = [] }
    return loadFailures
  }

  /// Decodes the data stored at `key`. Data that does not decode is copied to a backup key,
  /// unless an earlier failure already kept a copy there, and reported in ``loadFailures``.
  private func readStored<Value>(_ key: String, _ decode: (Data) throws -> Value) -> Value? {
    guard let data = userDefaults.data(forKey: key) else { return nil }
    do {
      return try decode(data)
    } catch {
      let backupKey = key + ".unreadable"
      if userDefaults.object(forKey: backupKey) == nil {
        userDefaults.set(data, forKey: backupKey)
      }
      appletDataLogger.error(
        "app-local data unreadable key=\(key, privacy: .public) backup=\(backupKey, privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
      )
      loadFailures.append(.init(key: key, backupKey: backupKey))
      return nil
    }
  }

  private func loadOutputData() {
    func load<Value: Decodable>(_ key: String) -> [UUID: Value] {
      readStored(Self.outputDataKey(key)) {
        try PropertyListDecoder().decode([UUID: Value].self, from: $0)
      } ?? [:]
    }
    savesVisionInputImages = load("save-vision-input-images")
    recordingFolderPaths = load("recording-folder-paths")
    recordingFolderBookmarks = load("recording-folder-bookmarks")
    landscapeYouTubeLiveStreamIDs = load("landscape-youtube-live-stream-ids")
    portraitYouTubeLiveStreamIDs = load("portrait-youtube-live-stream-ids")
    twitchStreamKeyIDs = load("twitch-stream-key-ids")
  }

  /// Selects a Workspace's recording folder, or restores the application default for nil.
  public func setRecordingFolder(_ url: URL?, for externalID: UUID) {
    recordingFolderPaths[externalID] = url?.standardizedFileURL.path
    recordingFolderBookmarks[externalID] = url.flatMap(SecurityScopedFolder.bookmark(for:))
  }

  public func migrateOutputData(from url: URL, externalID: UUID) {
    let path = url.standardizedFileURL.path
    guard var legacy = statesByWorkspacePath[path] else { return }
    if recordingFolderPaths[externalID] == nil {
      recordingFolderPaths[externalID] = legacy.recordingFolderPath
    }
    if landscapeYouTubeLiveStreamIDs[externalID] == nil {
      landscapeYouTubeLiveStreamIDs[externalID] = legacy.landscapeYouTubeLiveStreamID
    }
    if portraitYouTubeLiveStreamIDs[externalID] == nil {
      portraitYouTubeLiveStreamIDs[externalID] = legacy.portraitYouTubeLiveStreamID
    }
    legacy.recordingFolderPath = nil
    legacy.landscapeYouTubeLiveStreamID = nil
    legacy.portraitYouTubeLiveStreamID = nil
    setState(legacy, for: url)
  }

  public static let shared = WorkspaceAppletData()

  /// The physical device assigned to each resource, for every Workspace at once.
  ///
  /// The map is keyed by internal ID alone on purpose. Internal IDs of different Workspaces
  /// practically never meet, because ``WorkspaceInternalIDGenerator`` gives each one a millisecond
  /// no other ID of the app uses, and a copied package sharing its original's assignments is
  /// intended: it means the same devices on the same Mac. Entries are kept after a resource
  /// is deleted so that undoing the deletion restores its assignment.
  public private(set) var physicalDeviceIDsByResourceInternalID:
    [Int64: WorkspacePhysicalDeviceID] = [:]
  private static let assignmentsKey = "tokyo.kaito.ldtx.input-device-assignments.v1"

  public func physicalDeviceID(for internalID: Int64) -> WorkspacePhysicalDeviceID? {
    physicalDeviceIDsByResourceInternalID[internalID]
  }

  public func setPhysicalDeviceID(_ identifier: WorkspacePhysicalDeviceID?, for internalID: Int64) {
    var updated = physicalDeviceIDsByResourceInternalID
    updated[internalID] = identifier
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    write(key: Self.assignmentsKey) { try encoder.encode(updated) }
    physicalDeviceIDsByResourceInternalID = updated
  }

  private func loadAssignments() {
    guard
      let assignments = readStored(
        Self.assignmentsKey,
        {
          try PropertyListDecoder().decode([Int64: WorkspacePhysicalDeviceID].self, from: $0)
        })
    else { return }
    // Reading a Workspace rewrites IDs saved before sub numbers to sub number 1; an entry
    // already in that form wins over one that only maps to it.
    var migrated: [Int64: WorkspacePhysicalDeviceID] = [:]
    for (id, device) in assignments.sorted(by: { $0.key < $1.key }) {
      let entity = id > 0 ? LdtxInternalID.entityID(of: id) : id
      if id == entity || migrated[entity] == nil { migrated[entity] = device }
    }
    physicalDeviceIDsByResourceInternalID = migrated
  }

  private static let persistenceKey = "tokyo.kaito.ldtx.workspace-local-state.v2"
  private static let legacyPersistenceKey = "tokyo.kaito.ldtx.workspace-local-state.v1"
  private static let legacyAudioDeviceIdentifierVersionKey =
    "tokyo.kaito.ldtx.workspace-local-state.audio-device-identifier-version"

  @ObservationIgnored private var transientPaths: Set<String> = []

  public func registerTransientState(at url: URL) {
    transientPaths.insert(url.standardizedFileURL.path)
  }

  public func removeTransientState(at url: URL) {
    let path = url.standardizedFileURL.path
    transientPaths.remove(path)
    statesByWorkspacePath.removeValue(forKey: path)
  }

  private let userDefaults: UserDefaults
  private let streamKeyKeychainItem: DataProtectionKeychainItem
  private let twitchStreamKeyKeychainItem: DataProtectionKeychainItem
  private(set) var statesByWorkspacePath: [String: WorkspaceLocalState] = [:]
  public private(set) var youtubeStreamKeyConfigurations: [YouTubeRTMPSStreamKeyConfiguration] = []
  public private(set) var twitchStreamKeyConfigurations: [TwitchStreamKeyConfiguration] = []

  public convenience init(userDefaults: UserDefaults = .standard) {
    self.init(userDefaults: userDefaults, streamKeyKeychainOperations: .system)
  }

  convenience init(
    userDefaults: UserDefaults, streamKeyKeychainOperations: DataProtectionKeychainItem.Operations
  ) {
    self.init(
      userDefaults: userDefaults,
      streamKeyKeychainItem: DataProtectionKeychainItem(
        service: Self.streamKeyKeychainService, account: Self.streamKeyKeychainAccount,
        operations: streamKeyKeychainOperations))
  }

  /// - Parameter twitchStreamKeyKeychainItem: The item holding Twitch configurations; nil uses
  ///   the standard Twitch item with the operations of `streamKeyKeychainItem`.
  init(
    userDefaults: UserDefaults, streamKeyKeychainItem: DataProtectionKeychainItem,
    twitchStreamKeyKeychainItem: DataProtectionKeychainItem? = nil
  ) {
    self.userDefaults = userDefaults
    self.streamKeyKeychainItem = streamKeyKeychainItem
    self.twitchStreamKeyKeychainItem =
      twitchStreamKeyKeychainItem
      ?? DataProtectionKeychainItem(
        service: Self.twitchStreamKeyKeychainService, account: Self.streamKeyKeychainAccount,
        operations: streamKeyKeychainItem.operations)
    if let store = readStored(Self.persistenceKey, Self.decodeLocalStateStore(from:)) {
      statesByWorkspacePath = store.mapValues { $0.withEntityInternalIDs() }
    }
    loadOutputData()
    loadAssignments()
    userDefaults.removeObject(forKey: Self.legacyPersistenceKey)
    userDefaults.removeObject(forKey: Self.legacyAudioDeviceIdentifierVersionKey)
  }

  public func state(for workspaceURL: URL?, externalID: UUID?) -> WorkspaceLocalState {
    var state = workspaceURL.map { self.state(for: $0) } ?? .init()
    if let externalID {
      state.recordingFolderPath = recordingFolderPaths[externalID]
      state.savesVisionInputImages = savesVisionInputImages[externalID]
      state.recordingFolderBookmark = recordingFolderBookmarks[externalID]
      state.landscapeYouTubeLiveStreamID = landscapeYouTubeLiveStreamIDs[externalID]
      state.portraitYouTubeLiveStreamID = portraitYouTubeLiveStreamIDs[externalID]
      state.twitchStreamKeyID = twitchStreamKeyIDs[externalID]
    }
    return state
  }

  public func selectedProgram(
    in definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4, for workspaceURL: URL?
  ) -> Ldtx_Workspace_V4_ProgramDefinition? {
    let id = workspaceURL.map { state(for: $0).selectedProgramInternalID } ?? nil
    return definition.programs.first { $0.internalID == id } ?? definition.programs.first
  }

  public func state(for workspaceURL: URL) -> WorkspaceLocalState {
    statesByWorkspacePath[workspaceURL.standardizedFileURL.path] ?? .init()
  }

  public func setState(_ state: WorkspaceLocalState, for workspaceURL: URL) {
    var updatedStates = statesByWorkspacePath
    updatedStates[workspaceURL.standardizedFileURL.path] = state
    write(key: Self.persistenceKey) {
      try Self.encodeLocalStateStore(updatedStates.filter { !transientPaths.contains($0.key) })
    }
    statesByWorkspacePath = updatedStates
  }

  public func updateState(
    for workspaceURL: URL,
    _ mutation: (inout WorkspaceLocalState) -> Void
  ) {
    var state = state(for: workspaceURL)
    mutation(&state)
    setState(state, for: workspaceURL)
  }

  public func copyState(from sourceURL: URL, to destinationURL: URL) {
    setState(state(for: sourceURL), for: destinationURL)
  }

  public func loadYouTubeStreamKeyConfigurations() throws
    -> [YouTubeRTMPSStreamKeyConfiguration]
  {
    let configurations: [YouTubeRTMPSStreamKeyConfiguration] = try Self.loadStreamKeys(
      from: streamKeyKeychainItem, service: .youtube)
    youtubeStreamKeyConfigurations = configurations
    return configurations
  }

  public func saveYouTubeStreamKeyConfigurations(
    _ configurations: [YouTubeRTMPSStreamKeyConfiguration]
  ) throws {
    try Self.saveStreamKeys(configurations, to: streamKeyKeychainItem, service: .youtube)
    youtubeStreamKeyConfigurations = configurations
  }

  public func loadTwitchStreamKeyConfigurations() throws -> [TwitchStreamKeyConfiguration] {
    let configurations: [TwitchStreamKeyConfiguration] = try Self.loadStreamKeys(
      from: twitchStreamKeyKeychainItem, service: .twitch)
    twitchStreamKeyConfigurations = configurations
    return configurations
  }

  public func saveTwitchStreamKeyConfigurations(
    _ configurations: [TwitchStreamKeyConfiguration]
  ) throws {
    try Self.saveStreamKeys(configurations, to: twitchStreamKeyKeychainItem, service: .twitch)
    twitchStreamKeyConfigurations = configurations
  }

  /// Reads a stream-key collection; an absent item is an empty collection.
  private static func loadStreamKeys<Configuration: StoredStreamKeyConfiguration>(
    from item: DataProtectionKeychainItem, service: StreamKeyService
  ) throws -> [Configuration] {
    do {
      guard let data = try item.load() else { return [] }
      return try JSONDecoder().decode([Configuration].self, from: data)
    } catch {
      throw StreamKeyConfigurationError.loadFailed(service, cause: error.localizedDescription)
    }
  }

  /// Writes a stream-key collection whose entries all have valid destinations and distinct IDs
  /// and stream keys.
  private static func saveStreamKeys<Configuration: StoredStreamKeyConfiguration>(
    _ configurations: [Configuration], to item: DataProtectionKeychainItem,
    service: StreamKeyService
  ) throws {
    for configuration in configurations { _ = try configuration.destination() }
    guard Set(configurations.map(\.id)).count == configurations.count else {
      throw StreamKeyConfigurationError.saveFailed(
        service, cause: "Two configurations have the same ID.")
    }
    let streamKeys = configurations.map {
      $0.streamKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard Set(streamKeys).count == streamKeys.count else {
      throw StreamKeyConfigurationError.saveFailed(
        service, cause: "Two configurations have the same stream key.")
    }
    do {
      try item.save(JSONEncoder().encode(configurations))
    } catch {
      throw StreamKeyConfigurationError.saveFailed(service, cause: error.localizedDescription)
    }
  }

  /// The Keychain item holding the encoded stream-key collection. It lives in the data-protection
  /// keychain; a collection that earlier versions left in the legacy keychain is deleted rather
  /// than migrated, so users enter their stream keys again once.
  static let streamKeyKeychainService = "tokyo.kaito.ldtx.youtube-stream-keys"
  static let streamKeyKeychainAccount = "configurations"
  /// The Keychain item holding the encoded Twitch stream-key collection, under the same policy.
  static let twitchStreamKeyKeychainService = "tokyo.kaito.ldtx.twitch-stream-keys"

  private static func encodeLocalStateStore(
    _ statesByWorkspacePath: [String: WorkspaceLocalState]
  ) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    return try encoder.encode(statesByWorkspacePath)
  }

  private static func decodeLocalStateStore(from data: Data) throws
    -> [String: WorkspaceLocalState]
  {
    try PropertyListDecoder().decode([String: WorkspaceLocalState].self, from: data)
  }
}

/// A stream-key configuration that the app keeps in the Keychain.
protocol StoredStreamKeyConfiguration: Codable, Identifiable where ID == String {
  var streamKey: String { get }
  func destination() throws -> RTMPSDestination
}

extension YouTubeRTMPSStreamKeyConfiguration: StoredStreamKeyConfiguration {}
extension TwitchStreamKeyConfiguration: StoredStreamKeyConfiguration {}

/// The platform whose stream keys a Keychain item holds.
public enum StreamKeyService: String, Equatable, Sendable {
  case youtube = "YouTube"
  case twitch = "Twitch"
}

/// The stream keys of one platform could not be read from or written to the Keychain.
public enum StreamKeyConfigurationError: Error, LocalizedError, Equatable {
  case loadFailed(StreamKeyService, cause: String)
  case saveFailed(StreamKeyService, cause: String)

  public var errorDescription: String? {
    switch self {
    case .loadFailed(let service, let cause):
      "\(service.rawValue) stream key configurations could not be loaded from Keychain: \(cause)"
    case .saveFailed(let service, let cause):
      "\(service.rawValue) stream key configurations could not be saved to Keychain: \(cause)"
    }
  }
}
