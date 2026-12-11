// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXYouTubeAuth
import Testing

@Suite(.tags(.medium))
struct YouTubeAuthFileIntegrationTestSuite {
  private let clientJSON = Data(
    #"{"installed":{"client_id":"local-test","auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token"}}"#
      .utf8)

  @Test("LUB-1018: Selects only an existing file under the application bundle ID") @MainActor
  func selectsOnlyAnExistingFileUnderTheApplicationBundleID() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let bundleID = "tokyo.kaito.ldtx.tests"
    let applicationDirectory = directory.appendingPathComponent(bundleID)
    try FileManager.default.createDirectory(
      at: applicationDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    expectTrue(
      YouTubeAuthorizationService.existingApplicationFile(
        applicationSupportDirectory: directory, bundleIdentifier: bundleID) == nil)
    let url = applicationDirectory.appendingPathComponent(".YouTubeAuth")
    try Data().write(to: url)
    expectEqual(
      YouTubeAuthorizationService.existingApplicationFile(
        applicationSupportDirectory: directory, bundleIdentifier: bundleID), url)
    expectTrue(
      YouTubeAuthorizationService.existingApplicationFile(
        applicationSupportDirectory: directory, bundleIdentifier: "other.bundle") == nil)
  }

  @Test("LUB-1018: Stores share file and restore after recreation")
  func storesShareFileAndRestoreAfterRecreation() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(".YouTubeAuth")
    try Data().write(to: url)
    let file = YouTubeAuthFile(url: url)
    let oauth = OAuthClientConfigurationStore(file: file)
    let authorization = YouTubeAuthorizationStore(file: file)
    try expectTrue(oauth.load() == nil)
    try oauth.save(clientJSON)
    let state = YouTubeAuthorizationState(
      accessToken: "access-token",
      refreshToken: "refresh-token",
      expirationDate: Date(timeIntervalSince1970: 1_800_000_000))
    try authorization.save(state, clientID: "local-test")
    let reopenedFile = YouTubeAuthFile(url: url)
    try expectEqual(
      OAuthClientConfigurationStore(file: reopenedFile).load()?.clientID, "local-test")
    try expectEqual(
      YouTubeAuthorizationStore(file: reopenedFile).load(clientID: "local-test"), state)
    try authorization.delete(clientID: "local-test")
    try expectEqual(oauth.load()?.clientID, "local-test")
    try expectTrue(authorization.load(clientID: "local-test") == nil)
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    expectEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    try oauth.delete()
    try expectTrue(oauth.load() == nil)
  }

  @Test("LUB-1018: Existing AppAuth archives require reauthorization")
  func existingAppAuthArchiveRequiresReauthorization() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(".YouTubeAuth")
    try Data().write(to: url)
    let file = YouTubeAuthFile(url: url)
    try file.update { $0.authorizations["local-test"] = Data("bplist00old-appauth-state".utf8) }
    try expectTrue(YouTubeAuthorizationStore(file: file).load(clientID: "local-test") == nil)
  }

  @Test("LUB-1018: Corrupt file does not fall back or get overwritten")
  func corruptFileDoesNotFallBackOrGetOverwritten() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let corrupt = Data("invalid JSON".utf8)
    try corrupt.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = OAuthClientConfigurationStore(file: YouTubeAuthFile(url: url))
    #expect(throws: (any Error).self) { try store.load() }
    #expect(throws: (any Error).self) { try store.save(clientJSON) }
    try expectEqual(Data(contentsOf: url), corrupt)
  }
}
