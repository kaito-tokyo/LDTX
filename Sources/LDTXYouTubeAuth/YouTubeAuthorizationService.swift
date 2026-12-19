// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXYouTube

@MainActor
public struct YouTubeAuthorizationService {
  #if !LDTX_DISTRIBUTION
    private static var applicationFile: YouTubeAuthFile?
    private static var didConfigureStorage = false
  #endif

  public static func configureApplicationStorage(
    applicationSupportDirectory: URL, bundleIdentifier: String
  ) {
    #if !LDTX_DISTRIBUTION
      guard !didConfigureStorage else { return }
      didConfigureStorage = true
      if let url = existingApplicationFile(
        applicationSupportDirectory: applicationSupportDirectory, bundleIdentifier: bundleIdentifier
      ) {
        applicationFile = YouTubeAuthFile(url: url)
      }
    #endif
  }

  static func existingApplicationFile(
    applicationSupportDirectory: URL, bundleIdentifier: String
  ) -> URL? {
    #if !LDTX_DISTRIBUTION
      let url = applicationSupportDirectory.appendingPathComponent(bundleIdentifier)
        .appendingPathComponent(".YouTubeAuth")
      return FileManager.default.fileExists(atPath: url.path) ? url : nil
    #else
      return nil
    #endif
  }

  public struct LoadedOAuthClient: Sendable {
    public var configuration: GoogleOAuthClientConfiguration
  }

  public struct AuthorizationResult: Sendable {
    public var accessToken: String
  }

  public enum AuthorizationRestoreResult: Sendable {
    case notAuthorized
    case authorized(accessToken: String)
  }

  private let authorizationStore: YouTubeAuthorizationStore
  private let oauthClientStore: OAuthClientConfigurationStore
  private let authorizationPresenter = LoopbackOAuthAuthorizationPresenter()
  private let session: any HTTPSession

  public init(
    authorizationStore: YouTubeAuthorizationStore? = nil,
    oauthClientStore: OAuthClientConfigurationStore? = nil,
    session: any HTTPSession = URLSession.shared
  ) {
    self.session = session
    #if !LDTX_DISTRIBUTION
      if let file = Self.applicationFile {
        self.authorizationStore = authorizationStore ?? YouTubeAuthorizationStore(file: file)
        self.oauthClientStore = oauthClientStore ?? OAuthClientConfigurationStore(file: file)
        return
      }
    #endif
    self.authorizationStore = authorizationStore ?? YouTubeAuthorizationStore()
    self.oauthClientStore = oauthClientStore ?? OAuthClientConfigurationStore()
  }

  public func loadOAuthClient(data: Data) throws -> LoadedOAuthClient {
    let configuration = try GoogleOAuthClientConfiguration(data: data)
    try oauthClientStore.save(data)
    return LoadedOAuthClient(configuration: configuration)
  }

  public func restorePersistedOAuthClient() throws -> LoadedOAuthClient? {
    guard let configuration = try oauthClientStore.load() else {
      return nil
    }
    return LoadedOAuthClient(configuration: configuration)
  }

  /// The result of an OAuth operation, delivered on the main actor.
  public typealias Completion<Value> = @MainActor @Sendable (Result<Value, any Error>) -> Void

  /// Restores OAuth client configuration and authorization from the configured stores.
  public func restoreStoredAuthorization(
    completionHandler: @escaping Completion<AuthorizationRestoreResult>
  ) {
    do {
      guard let configuration = try restorePersistedOAuthClient()?.configuration else {
        throw YouTubeAuthorizationServiceError.missingOAuthConfiguration
      }
      restoreStoredAuthorization(
        configuration: configuration, completionHandler: completionHandler)
    } catch {
      completionHandler(.failure(error))
    }
  }

  /// Gets a fresh access token using the configured credential stores.
  public func validAccessToken(completionHandler: @escaping Completion<String>) {
    do {
      guard let configuration = try restorePersistedOAuthClient()?.configuration else {
        throw YouTubeAuthorizationServiceError.missingOAuthConfiguration
      }
      validAccessToken(configuration: configuration, completionHandler: completionHandler)
    } catch {
      completionHandler(.failure(error))
    }
  }

  public func authorize(
    configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<AuthorizationResult>
  ) {
    authorizationPresenter.authorize(
      requestBuilder: { redirectURI, state, challenge in
        try makeAuthorizationURL(
          configuration: configuration,
          redirectURI: redirectURI,
          state: state,
          codeChallenge: challenge)
      },
      completionHandler: { result in
        let grant: LoopbackOAuthAuthorizationPresenter.AuthorizationGrant
        switch result {
        case .success(let value): grant = value
        case .failure(let error):
          completionHandler(.failure(error))
          return
        }
        exchangeAuthorizationCode(grant, configuration: configuration) { result in
          completionHandler(
            Result {
              let state = try result.get()
              try authorizationStore.save(state, clientID: configuration.clientID)
              return AuthorizationResult(accessToken: state.accessToken)
            })
        }
      }
    )
  }

  public func cancelAuthorization() {
    authorizationPresenter.cancelAuthorization()
  }

  public func restoreStoredAuthorization(
    configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<AuthorizationRestoreResult>
  ) {
    do {
      guard let authState = try authorizationStore.load(clientID: configuration.clientID) else {
        completionHandler(.success(.notAuthorized))
        return
      }
      freshAccessToken(for: authState, configuration: configuration) { result in
        completionHandler(result.map { .authorized(accessToken: $0) })
      }
    } catch {
      completionHandler(.failure(error))
    }
  }

  public func validAccessToken(
    configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<String>
  ) {
    do {
      guard let authState = try authorizationStore.load(clientID: configuration.clientID) else {
        throw YouTubeAuthorizationServiceError.missingAuthorization
      }
      freshAccessToken(
        for: authState, configuration: configuration, completionHandler: completionHandler)
    } catch {
      completionHandler(.failure(error))
    }
  }

  private func makeAuthorizationURL(
    configuration: GoogleOAuthClientConfiguration,
    redirectURI: URL,
    state: String,
    codeChallenge: String
  ) throws -> URL {
    guard configuration.authURI.scheme?.lowercased() == "https",
      var components = URLComponents(url: configuration.authURI, resolvingAgainstBaseURL: false)
    else {
      throw YouTubeAuthorizationServiceError.invalidAuthorizationEndpoint
    }
    var items = components.queryItems ?? []
    items.append(contentsOf: [
      URLQueryItem(name: "client_id", value: configuration.clientID),
      URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
      URLQueryItem(name: "response_type", value: "code"),
      URLQueryItem(name: "scope", value: YouTubeLiveScope.manageLiveStreaming),
      URLQueryItem(name: "state", value: state),
      URLQueryItem(name: "code_challenge", value: codeChallenge),
      URLQueryItem(name: "code_challenge_method", value: "S256"),
      URLQueryItem(name: "access_type", value: "offline"),
      URLQueryItem(name: "prompt", value: "consent"),
    ])
    components.queryItems = items
    guard let url = components.url else {
      throw YouTubeAuthorizationServiceError.invalidAuthorizationEndpoint
    }
    return url
  }

  private func exchangeAuthorizationCode(
    _ grant: LoopbackOAuthAuthorizationPresenter.AuthorizationGrant,
    configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<YouTubeAuthorizationState>
  ) {
    var parameters = [
      "client_id": configuration.clientID,
      "code": grant.code,
      "code_verifier": grant.codeVerifier,
      "grant_type": "authorization_code",
      "redirect_uri": grant.redirectURI.absoluteString,
    ]
    if let secret = configuration.clientSecret { parameters["client_secret"] = secret }
    requestToken(parameters, configuration: configuration) { result in
      completionHandler(
        Result {
          let response = try result.get()
          guard let refreshToken = response.refreshToken else {
            throw YouTubeAuthorizationServiceError.authorizationDidNotReturnRefreshToken
          }
          return YouTubeAuthorizationState(
            accessToken: response.accessToken,
            refreshToken: refreshToken,
            expirationDate: Date().addingTimeInterval(response.expiresIn))
        })
    }
  }

  private func freshAccessToken(
    for authState: YouTubeAuthorizationState,
    configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<String>
  ) {
    if authState.expirationDate > Date().addingTimeInterval(60) {
      completionHandler(.success(authState.accessToken))
      return
    }
    guard let refreshToken = authState.refreshToken else {
      completionHandler(.failure(YouTubeAuthorizationServiceError.missingAuthorization))
      return
    }
    var parameters = [
      "client_id": configuration.clientID,
      "grant_type": "refresh_token",
      "refresh_token": refreshToken,
    ]
    if let secret = configuration.clientSecret { parameters["client_secret"] = secret }
    requestToken(parameters, configuration: configuration) { result in
      completionHandler(
        Result {
          let response = try result.get()
          var refreshedState = authState
          refreshedState.accessToken = response.accessToken
          refreshedState.expirationDate = Date().addingTimeInterval(response.expiresIn)
          if let newRefreshToken = response.refreshToken {
            refreshedState.refreshToken = newRefreshToken
          }
          try authorizationStore.save(refreshedState, clientID: configuration.clientID)
          return refreshedState.accessToken
        })
    }
  }

  private func requestToken(
    _ parameters: [String: String], configuration: GoogleOAuthClientConfiguration,
    completionHandler: @escaping Completion<OAuthTokenResponse>
  ) {
    guard configuration.tokenURI.scheme?.lowercased() == "https" else {
      completionHandler(.failure(YouTubeAuthorizationServiceError.invalidTokenEndpoint))
      return
    }
    var request = URLRequest(url: configuration.tokenURI, timeoutInterval: 30)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = encodeOAuthForm(parameters)
    session.data(for: request) { result in
      let decoded = Result {
        let (data, response) = try result.get()
        guard let response = response as? HTTPURLResponse else {
          throw YouTubeAuthorizationServiceError.tokenRequestFailed
        }
        guard (200..<300).contains(response.statusCode) else {
          // RFC 6749 section 5.2: a rejected request carries an error code in its JSON body.
          let code = (try? JSONDecoder().decode(OAuthErrorResponse.self, from: data))?.error
          if code == "invalid_grant" {
            throw YouTubeAuthorizationServiceError.authorizationRevoked
          }
          throw YouTubeAuthorizationServiceError.tokenRequestRejected(
            statusCode: response.statusCode, error: code)
        }
        do {
          return try JSONDecoder().decode(OAuthTokenResponse.self, from: data)
        } catch {
          throw YouTubeAuthorizationServiceError.invalidTokenResponse
        }
      }
      Task { @MainActor in completionHandler(decoded) }
    }
  }
}

func encodeOAuthForm(_ parameters: [String: String]) -> Data {
  func encode(_ value: String) -> String {
    value.utf8.map { byte in
      switch byte {
      case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2A, 0x2D, 0x2E, 0x5F:
        String(UnicodeScalar(byte))
      case 0x20:
        "+"
      default:
        String(format: "%%%02X", byte)
      }
    }.joined()
  }
  let form = parameters.sorted { $0.key < $1.key }
    .map { "\(encode($0.key))=\(encode($0.value))" }.joined(separator: "&")
  return Data(form.utf8)
}

private struct OAuthErrorResponse: Decodable, Sendable {
  var error: String
}

private struct OAuthTokenResponse: Decodable, Sendable {
  var accessToken: String
  var expiresIn: TimeInterval
  var refreshToken: String?

  enum CodingKeys: String, CodingKey {
    case accessToken = "access_token"
    case expiresIn = "expires_in"
    case refreshToken = "refresh_token"
  }
}

public enum YouTubeAuthorizationServiceError: Error, LocalizedError, Equatable {
  case missingAuthorization
  case missingOAuthConfiguration
  case invalidAuthorizationEndpoint
  case invalidTokenEndpoint
  case invalidTokenResponse
  case tokenRequestFailed
  /// The token endpoint answered with an error status; `error` is its OAuth error code.
  case tokenRequestRejected(statusCode: Int, error: String?)
  /// Google answered `invalid_grant`: the refresh token was revoked or has expired.
  case authorizationRevoked
  case authorizationDidNotReturnRefreshToken

  public var errorDescription: String? {
    switch self {
    case .missingAuthorization:
      "Authorize YouTube before creating a stream."
    case .missingOAuthConfiguration:
      "Import a YouTube OAuth client before authorizing."
    case .invalidAuthorizationEndpoint:
      "The OAuth authorization endpoint must be a valid HTTPS URL."
    case .invalidTokenEndpoint:
      "The OAuth token endpoint must be a valid HTTPS URL."
    case .invalidTokenResponse:
      "The OAuth token endpoint returned an invalid response."
    case .tokenRequestFailed:
      "The OAuth token request failed."
    case .tokenRequestRejected(let statusCode, let error):
      "The OAuth token endpoint rejected the request with HTTP \(statusCode)"
        + (error.map { " (\($0))" } ?? "") + "."
    case .authorizationRevoked:
      "Google no longer accepts the saved YouTube authorization. Authorize YouTube again."
    case .authorizationDidNotReturnRefreshToken:
      "Google did not return a refresh token. Authorize YouTube again."
    }
  }
}

/// The result holds an access token, so it never prints its contents.
extension YouTubeAuthorizationService.AuthorizationResult: CustomStringConvertible,
  CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String { "YouTubeAuthorizationService.AuthorizationResult(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The result may hold an access token, so it prints only whether authorization was restored.
extension YouTubeAuthorizationService.AuthorizationRestoreResult: CustomStringConvertible,
  CustomDebugStringConvertible, CustomReflectable
{
  public var description: String {
    switch self {
    case .notAuthorized: "AuthorizationRestoreResult.notAuthorized"
    case .authorized: "AuthorizationRestoreResult.authorized(<redacted>)"
    }
  }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: []) }
}
