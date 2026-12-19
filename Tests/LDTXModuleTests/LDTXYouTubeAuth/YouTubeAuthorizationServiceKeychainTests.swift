// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
@testable import LDTXYouTubeAuth
import Testing

@Suite(.tags(.easy))
struct YouTubeAuthorizationServiceIntegrationTestSuite {
  @Test("LUB-1018: Keychain only authorization reports missing o auth configuration") @MainActor
  func keychainOnlyAuthorizationReportsMissingOAuthConfiguration() async throws {
    // Hostless tests have no Keychain entitlement, so the data-protection keychain is faked.
    let keychain = FakeDataProtectionKeychain()
    let oauthStore = OAuthClientConfigurationStore(
      service: "tokyo.kaito.ldtx.tests.oauth-client", account: "oauth-client",
      keychainOperations: keychain.operations)
    let authorizationStore = YouTubeAuthorizationStore(
      service: "tokyo.kaito.ldtx.tests.youtube-auth", keychainOperations: keychain.operations)
    let service = YouTubeAuthorizationService(
      authorizationStore: authorizationStore,
      oauthClientStore: oauthStore
    )
    defer { try? oauthStore.delete() }
    try authorizationStore.delete(clientID: "unused")

    await #expect(throws: YouTubeAuthorizationServiceError.missingOAuthConfiguration) {
      try await validAccessToken(service)
    }
  }

  @Test("LUB-1018: An expired access token is refreshed through the injected session") @MainActor
  func expiredAccessTokenIsRefreshed() async throws {
    let keychain = FakeDataProtectionKeychain()
    let authorizationStore = YouTubeAuthorizationStore(
      service: "tokyo.kaito.ldtx.tests.youtube-auth", keychainOperations: keychain.operations)
    let configuration = GoogleOAuthClientConfiguration(
      clientID: "client", clientSecret: nil,
      authURI: URL(string: "https://accounts.example/auth")!,
      tokenURI: URL(string: "https://oauth.example/token")!, redirectURIs: [])
    try authorizationStore.save(
      YouTubeAuthorizationState(
        accessToken: "old", refreshToken: "refresh", expirationDate: .distantPast),
      clientID: "client")
    let session = TokenSession()
    let service = YouTubeAuthorizationService(
      authorizationStore: authorizationStore,
      oauthClientStore: OAuthClientConfigurationStore(
        service: "tokyo.kaito.ldtx.tests.oauth-client", account: "oauth-client",
        keychainOperations: keychain.operations),
      session: session)

    let token = try await withCheckedThrowingContinuation { continuation in
      service.validAccessToken(configuration: configuration) { continuation.resume(with: $0) }
    }

    expectEqual(token, "new")
    expectEqual(try authorizationStore.load(clientID: "client")?.accessToken, "new")
    expectEqual(session.timeouts, [30])
  }

  @Test("LUB-1018: A revoked refresh token is reported as revoked authorization") @MainActor
  func revokedRefreshTokenIsReported() async throws {
    let keychain = FakeDataProtectionKeychain()
    let authorizationStore = YouTubeAuthorizationStore(
      service: "tokyo.kaito.ldtx.tests.youtube-auth", keychainOperations: keychain.operations)
    let configuration = GoogleOAuthClientConfiguration(
      clientID: "client", clientSecret: nil,
      authURI: URL(string: "https://accounts.example/auth")!,
      tokenURI: URL(string: "https://oauth.example/token")!, redirectURIs: [])
    try authorizationStore.save(
      YouTubeAuthorizationState(
        accessToken: "old", refreshToken: "refresh", expirationDate: .distantPast),
      clientID: "client")
    let service = YouTubeAuthorizationService(
      authorizationStore: authorizationStore,
      oauthClientStore: OAuthClientConfigurationStore(
        service: "tokyo.kaito.ldtx.tests.oauth-client", account: "oauth-client",
        keychainOperations: keychain.operations),
      session: TokenSession(statusCode: 400, body: #"{"error":"invalid_grant"}"#))

    await #expect(throws: YouTubeAuthorizationServiceError.authorizationRevoked) {
      try await withCheckedThrowingContinuation { continuation in
        service.validAccessToken(configuration: configuration) { continuation.resume(with: $0) }
      }
    }
  }

  @Test("LUB-1018: Authorization values never print their secrets")
  func authorizationValuesNeverPrintSecrets() {
    let configuration = GoogleOAuthClientConfiguration(
      clientID: "client", clientSecret: "client-secret",
      authURI: URL(string: "https://accounts.example/auth")!,
      tokenURI: URL(string: "https://oauth.example/token")!, redirectURIs: [])
    let values: [Any] = [
      configuration,
      YouTubeAuthorizationService.AuthorizationResult(accessToken: "access-secret"),
      YouTubeAuthorizationService.AuthorizationRestoreResult.authorized(
        accessToken: "access-secret"),
    ]
    for value in values {
      var dumped = ""
      dump(value, to: &dumped)
      for text in [String(describing: value), String(reflecting: value), dumped] {
        expectTrue(!text.contains("secret"), "\(text)")
      }
    }
  }

  @MainActor
  private func validAccessToken(_ service: YouTubeAuthorizationService) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      service.validAccessToken { continuation.resume(with: $0) }
    }
  }
}

private final class TokenSession: HTTPSession, @unchecked Sendable {
  private(set) var timeouts: [TimeInterval] = []
  private let statusCode: Int
  private let body: String

  init(statusCode: Int = 200, body: String = #"{"access_token":"new","expires_in":3600}"#) {
    self.statusCode = statusCode
    self.body = body
  }

  func data(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
  ) {
    timeouts.append(request.timeoutInterval)
    let response = HTTPURLResponse(
      url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
    let body = Data(body.utf8)
    DispatchQueue.global().async { completionHandler(.success((body, response))) }
  }
}
