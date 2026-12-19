// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Combine
import Foundation
import LDTXCorelibs
import LDTXYouTube
import LDTXYouTubeAuth
import OSLog

private let accountLogger = Logger(subsystem: "tokyo.kaito.ldtx", category: "YouTubeAuthorization")

/// Logs an account operation failure without its localized text or associated values.
private func logAccountFailure(_ operation: String, _ error: any Error) {
  accountLogger.error(
    "\(operation, privacy: .public) failed error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
  )
}

@MainActor
protocol SettingsAccountProviding: ObservableObject {
  var oauthStatus: String { get }
  var authorizationStatus: String { get }
  var isImportingOAuthClient: Bool { get set }
  var canAuthorize: Bool { get }

  func restoreAuthorization()
  func authorizeYouTube()
  @discardableResult func loadOAuthClient(from url: URL) -> Bool
}

@MainActor
protocol SettingsAuthorizationProviding {
  func restorePersistedOAuthClient() throws -> GoogleOAuthClientConfiguration?
  func restoreStoredAuthorization(
    configuration: GoogleOAuthClientConfiguration
  ) async throws -> YouTubeAuthorizationService.AuthorizationRestoreResult
  func authenticatedChannelID(accessToken: String) async throws -> String?
  func loadOAuthClient(data: Data) throws -> GoogleOAuthClientConfiguration
  func authorize(configuration: GoogleOAuthClientConfiguration) async throws -> String
  func cancelAuthorization()
}

@MainActor
private struct StoredSettingsAuthorizationProvider: SettingsAuthorizationProviding {
  let service: YouTubeAuthorizationService

  func restorePersistedOAuthClient() throws -> GoogleOAuthClientConfiguration? {
    try service.restorePersistedOAuthClient()?.configuration
  }

  func restoreStoredAuthorization(
    configuration: GoogleOAuthClientConfiguration
  ) async throws -> YouTubeAuthorizationService.AuthorizationRestoreResult {
    try await withCheckedThrowingContinuation { continuation in
      service.restoreStoredAuthorization(configuration: configuration) {
        continuation.resume(with: $0)
      }
    }
  }

  func authenticatedChannelID(accessToken: String) async throws -> String? {
    let client = YouTubeLiveAPIClient(accessToken: accessToken)
    return try await withCheckedThrowingContinuation { continuation in
      client.listChannels { result in
        continuation.resume(
          with: result.map { channels in
            channels.compactMap(\.id).first { !$0.isEmpty }
          })
      }
    }
  }

  func loadOAuthClient(data: Data) throws -> GoogleOAuthClientConfiguration {
    try service.loadOAuthClient(data: data).configuration
  }

  func authorize(configuration: GoogleOAuthClientConfiguration) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      service.authorize(configuration: configuration) {
        continuation.resume(with: $0.map(\.accessToken))
      }
    }
  }

  func cancelAuthorization() { service.cancelAuthorization() }
}

private struct TestModeSettingsAuthorizationProvider: SettingsAuthorizationProviding {
  func restorePersistedOAuthClient() -> GoogleOAuthClientConfiguration? { nil }

  func restoreStoredAuthorization(
    configuration: GoogleOAuthClientConfiguration
  ) async -> YouTubeAuthorizationService.AuthorizationRestoreResult {
    .notAuthorized
  }

  func authenticatedChannelID(accessToken: String) async -> String? { nil }

  func loadOAuthClient(data: Data) throws -> GoogleOAuthClientConfiguration {
    throw SettingsAuthorizationServiceError.unavailableInTestMode
  }

  func authorize(configuration: GoogleOAuthClientConfiguration) async throws -> String {
    throw SettingsAuthorizationServiceError.unavailableInTestMode
  }

  func cancelAuthorization() {}
}

enum SettingsAuthorizationServiceError: Error, Equatable {
  case unavailableInTestMode
}

@MainActor
enum SettingsAuthorizationServiceFactory {
  static let uiTestingDefaultsKey = "tokyo.kaito.ldtx.LDTX.isUITesting"

  static func make(
    isUnitTesting: Bool = ProcessInfo.processInfo.environment[
      "XCTestConfigurationFilePath"] != nil,
    isUITesting: Bool = {
      #if DEBUG
        UserDefaults.standard.bool(forKey: uiTestingDefaultsKey)
      #else
        false
      #endif
    }()
  ) -> any SettingsAuthorizationProviding {
    guard !isUnitTesting, !isUITesting else {
      return TestModeSettingsAuthorizationProvider()
    }
    return StoredSettingsAuthorizationProvider(
      service: YouTubeAuthorizationService())
  }
}

@MainActor
final class SettingsAccountModel: @MainActor SettingsAccountProviding {
  let objectWillChange = ObservableObjectPublisher()

  private let authorizationService: any SettingsAuthorizationProviding
  private var configuration: GoogleOAuthClientConfiguration?
  private(set) var oauthStatus = "No OAuth client" { willSet { objectWillChange.send() } }
  private(set) var authorizationStatus = "Not authorized" {
    willSet { objectWillChange.send() }
  }
  var isImportingOAuthClient = false { willSet { objectWillChange.send() } }
  private(set) var isAuthorizing = false { willSet { objectWillChange.send() } }
  private var authorizationRestoreGeneration = 0
  /// The authorization that owns `isAuthorizing`. Only it may clear the flag, so an attempt
  /// abandoned by Cancel cannot clear it during a later attempt.
  private var currentAuthorizationAttempt: UUID?
  private var authorizationTask: Task<Void, Never>?
  private var restoreTask: Task<Void, Never>?

  init(authorizationService: any SettingsAuthorizationProviding) {
    self.authorizationService = authorizationService
  }

  var canAuthorize: Bool { configuration != nil && !isAuthorizing }

  func restoreAuthorization() {
    authorizationRestoreGeneration &+= 1
    let generation = authorizationRestoreGeneration
    restoreTask?.cancel()
    restoreTask = Task {
      do {
        let restored = try authorizationService.restorePersistedOAuthClient()
        guard authorizationRestoreGeneration == generation else { return }
        configuration = restored
      } catch {
        logAccountFailure("OAuth client restore", error)
        guard authorizationRestoreGeneration == generation else { return }
        oauthStatus = "OAuth client restore failed: \(error.localizedDescription)"
        authorizationStatus = "Authorization restore failed: \(error.localizedDescription)"
        return
      }
      guard let configuration else {
        oauthStatus = "No OAuth client"
        authorizationStatus = "Not authorized"
        return
      }
      oauthStatus = "OAuth client loaded: \(Self.redacted(configuration.clientID))"
      do {
        switch try await authorizationService.restoreStoredAuthorization(
          configuration: configuration)
        {
        case .notAuthorized:
          guard authorizationRestoreGeneration == generation,
            self.configuration == configuration
          else { return }
          authorizationStatus = "Not authorized"
        case .authorized(let accessToken):
          let status = await channelAuthorizationStatus(
            accessToken: accessToken, authorizedStatus: "Authorized")
          guard authorizationRestoreGeneration == generation,
            self.configuration == configuration
          else { return }
          authorizationStatus = status
        }
      } catch {
        logAccountFailure("authorization restore", error)
        guard authorizationRestoreGeneration == generation,
          self.configuration == configuration
        else { return }
        authorizationStatus = "Authorization restore failed: \(error.localizedDescription)"
      }
    }
  }

  func authorizeYouTube() {
    guard let configuration, !isAuthorizing else { return }
    authorizationRestoreGeneration &+= 1
    let generation = authorizationRestoreGeneration
    let attempt = UUID()
    currentAuthorizationAttempt = attempt
    isAuthorizing = true
    authorizationTask = Task {
      defer {
        if currentAuthorizationAttempt == attempt {
          currentAuthorizationAttempt = nil
          isAuthorizing = false
        }
      }
      do {
        let accessToken = try await authorizationService.authorize(configuration: configuration)
        let status = await channelAuthorizationStatus(
          accessToken: accessToken, authorizedStatus: "Authorized")
        guard authorizationRestoreGeneration == generation,
          self.configuration == configuration
        else { return }
        authorizationStatus = status
      } catch {
        logAccountFailure("authorization", error)
        guard authorizationRestoreGeneration == generation,
          self.configuration == configuration
        else { return }
        authorizationStatus = "Authorization failed: \(error.localizedDescription)"
      }
    }
  }

  func loadOAuthClient(from url: URL) -> Bool {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    do {
      let loaded = try authorizationService.loadOAuthClient(data: Data(contentsOf: url))
      authorizationRestoreGeneration &+= 1
      configuration = loaded
      oauthStatus = "OAuth client loaded: \(Self.redacted(loaded.clientID))"
      authorizationStatus = "Not authorized"
      return true
    } catch {
      logAccountFailure("OAuth client import scoped=\(scoped)", error)
      oauthStatus = "OAuth client failed: \(error.localizedDescription)"
      return false
    }
  }

  func cancelAuthorization() {
    authorizationRestoreGeneration &+= 1
    authorizationService.cancelAuthorization()
    authorizationTask?.cancel()
    authorizationTask = nil
    restoreTask?.cancel()
    restoreTask = nil
    currentAuthorizationAttempt = nil
    isAuthorizing = false
  }

  private func channelAuthorizationStatus(
    accessToken: String,
    authorizedStatus: String
  ) async -> String {
    do {
      guard
        let channelID = try await authorizationService.authenticatedChannelID(
          accessToken: accessToken)
      else {
        return "\(authorizedStatus), no channel"
      }
      return "\(authorizedStatus), channel \(Self.redactedChannelID(channelID))"
    } catch {
      logAccountFailure("channel lookup", error)
      return "\(authorizedStatus), channel unavailable: \(error.localizedDescription)"
    }
  }

  private static func redacted(_ clientID: String) -> String {
    guard clientID.count > 12 else { return "loaded" }
    return "\(clientID.prefix(8))...\(clientID.suffix(4))"
  }

  private static func redactedChannelID(_ channelID: String) -> String {
    guard channelID.count > 8 else { return channelID }
    return "\(channelID.prefix(8))..."
  }
}
