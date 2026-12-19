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

  @MainActor
  private func validAccessToken(_ service: YouTubeAuthorizationService) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      service.validAccessToken { continuation.resume(with: $0) }
    }
  }
}

private final class TokenSession: HTTPSession, @unchecked Sendable {
  private(set) var timeouts: [TimeInterval] = []

  func data(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
  ) {
    timeouts.append(request.timeoutInterval)
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    let body = Data(#"{"access_token":"new","expires_in":3600}"#.utf8)
    DispatchQueue.global().async { completionHandler(.success((body, response))) }
  }
}
