// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import Security
import Testing

@MainActor
@Suite("Twitch stream key settings", .tags(.easy))
struct TwitchStreamKeySettingsModelIntegrationTestSuite {
  @Test("Adds and edits configurations seen by the shared AppletData")
  func addsAndEditsConfigurations() throws {
    try withAppletData { appletData, keychain, defaults in
      let model = TwitchStreamKeySettingsModel(appletData: appletData)
      let added = try model.save(
        .init(id: "main", name: " Main ", serverURL: " \(Self.defaultURL) ", streamKey: " key\n"))
      expectEqual(added.name, "Main")
      expectEqual(added.serverURL, Self.defaultURL)
      expectEqual(added.streamKey, "key")
      expectEqual(appletData.twitchStreamKeyConfigurations, [added])

      var edited = added
      edited.name = "Renamed"
      try model.save(edited)

      let reloaded = WorkspaceAppletData(
        userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
      try expectEqual(reloaded.loadTwitchStreamKeyConfigurations().map(\.name), ["Renamed"])
      try expectEqual(reloaded.loadYouTubeStreamKeyConfigurations(), [])
    }
  }

  @Test("Twitch configurations use their own Keychain item")
  func usesSeparateKeychainItem() throws {
    try withAppletData { appletData, keychain, _ in
      try TwitchStreamKeySettingsModel(appletData: appletData).save(
        .init(id: "twitch", name: "Twitch", streamKey: "twitch-key"))
      try YouTubeStreamKeySettingsModel(appletData: appletData).save(
        .init(
          id: "youtube", name: "YouTube", streamURL: "rtmps://a.rtmps.youtube.com/live2",
          streamKey: "youtube-key"))

      expectEqual(
        Set(keychain.items.keys.map(\.service)),
        ["tokyo.kaito.ldtx.twitch-stream-keys", "tokyo.kaito.ldtx.youtube-stream-keys"])
      expectEqual(appletData.twitchStreamKeyConfigurations.map(\.id), ["twitch"])
      expectEqual(appletData.youtubeStreamKeyConfigurations.map(\.id), ["youtube"])
    }
  }

  @Test("Bandwidth test and normal keys are separate saved configurations")
  func savesSeparateBandwidthTestKey() throws {
    try withAppletData { appletData, keychain, defaults in
      let model = TwitchStreamKeySettingsModel(appletData: appletData)
      let normal = try model.save(.init(id: "main", name: "Main", streamKey: "example-key"))
      var test = TwitchStreamKeyConfiguration(id: "test", name: "Test", streamKey: normal.streamKey)
      test.isBandwidthTest = true
      try model.save(test)

      let reloaded = WorkspaceAppletData(
        userDefaults: defaults, streamKeyKeychainOperations: keychain.operations)
      let stored = try reloaded.loadTwitchStreamKeyConfigurations()
      expectEqual(stored.map(\.streamKey), ["example-key", "example-key?bandwidthtest=true"])
      expectEqual(stored.map(\.isBandwidthTest), [false, true])

      test.isBandwidthTest = false
      expectEqual(test.streamKey, normal.streamKey)
      #expect(throws: StreamKeySettingsError.self) { try model.save(test) }
    }
  }

  @Test("Deleting a configuration keeps Workspace assignments")
  func deletingKeepsAssignments() throws {
    try withAppletData { appletData, _, _ in
      let model = TwitchStreamKeySettingsModel(appletData: appletData)
      try model.save(.init(id: "main", name: "Main", streamKey: "key"))
      let workspace = UUID()
      appletData.twitchStreamKeyIDs[workspace] = "main"

      try model.delete(id: "main")

      expectTrue(model.configurations.isEmpty)
      expectEqual(appletData.twitchStreamKeyIDs[workspace], "main")
      expectEqual(appletData.state(for: nil, externalID: workspace).twitchStreamKeyID, "main")
    }
  }

  @Test(
    "Validation describes the first problem",
    arguments: [
      (TwitchStreamKeyConfiguration(name: "", streamKey: "key"), "Enter a name."),
      (
        TwitchStreamKeyConfiguration(name: "A", serverURL: "", streamKey: "k"),
        "Enter a server URL."
      ),
      (TwitchStreamKeyConfiguration(name: "A", streamKey: " "), "Enter a stream key."),
      (
        TwitchStreamKeyConfiguration(
          name: "A", serverURL: "https://live.twitch.tv/app", streamKey: "k"),
        "The server URL must be an rtmp:// URL, or an rtmps:// URL on port 443, with one path component."
      ),
      (
        TwitchStreamKeyConfiguration(name: "Taken", streamKey: "k"),
        "Another stream key already uses this name."
      ),
      (
        TwitchStreamKeyConfiguration(name: "B", streamKey: "taken-key"),
        "Another configuration already uses this stream key."
      ),
    ])
  func validationMessage(draft: TwitchStreamKeyConfiguration, expected: String) {
    let existing = TwitchStreamKeyConfiguration(
      id: "existing", name: "Taken", streamKey: "taken-key")
    expectEqual(
      TwitchStreamKeySettingsModel.validationMessage(for: draft, among: [existing]), expected)
  }

  @Test("Saving an invalid draft writes nothing")
  func invalidDraftWritesNothing() throws {
    try withAppletData { appletData, keychain, _ in
      let model = TwitchStreamKeySettingsModel(appletData: appletData)
      #expect(throws: StreamKeySettingsError(message: "Enter a stream key.")) {
        try model.save(.init(name: "Main"))
      }
      expectTrue(keychain.items.isEmpty)
    }
  }

  private static let defaultURL = TwitchStreamKeyConfiguration.defaultServerURL

  private func withAppletData(
    _ body: (WorkspaceAppletData, FakeDataProtectionKeychain, UserDefaults) throws -> Void
  ) throws {
    let suiteName = "TwitchStreamKeySettingsModelTests.\(UUID().uuidString)"
    let defaults = try require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let keychain = FakeDataProtectionKeychain()
    try body(
      WorkspaceAppletData(userDefaults: defaults, streamKeyKeychainOperations: keychain.operations),
      keychain, defaults)
  }
}
