// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXRTMPS

public enum YouTubeLiveAPIError: Error, Equatable, LocalizedError {
  case invalidURL
  case nonHTTPResponse
  case rejected(statusCode: Int, body: Data)

  public var errorDescription: String? {
    switch self {
    case .invalidURL:
      "The YouTube Live Streaming API URL is invalid."
    case .nonHTTPResponse:
      "The YouTube Live Streaming API returned a non-HTTP response."
    case .rejected(let statusCode, _):
      "The YouTube Live Streaming API rejected the request with HTTP \(statusCode)."
    }
  }

  public var responseBodyString: String? {
    switch self {
    case .rejected(_, let body):
      String(data: body, encoding: .utf8)
    case .invalidURL, .nonHTTPResponse:
      nil
    }
  }
}

public enum YouTubeDualRTMPSConfigurationError: Error, Equatable, LocalizedError {
  case duplicateLiveStream
  case liveStreamNotFound
  case unsupportedIngestionType
  case missingDestination

  public var errorDescription: String? {
    switch self {
    case .duplicateLiveStream: "Default and Vertical must use different YouTube LiveStreams."
    case .liveStreamNotFound: "A selected YouTube LiveStream no longer exists."
    case .unsupportedIngestionType: "A selected YouTube LiveStream does not support RTMPS."
    case .missingDestination: "A selected YouTube LiveStream has no RTMPS destination."
    }
  }
}

public struct YouTubeLiveAPIClient: Sendable {
  public var accessToken: String
  public var session: any HTTPSession
  public var baseURL: URL

  public init(
    accessToken: String,
    session: any HTTPSession = URLSession.shared,
    baseURL: URL = URL(string: "https://www.googleapis.com/youtube/v3")!
  ) {
    self.accessToken = accessToken
    self.session = session
    self.baseURL = baseURL
  }

  public func listLiveStreamPickerPage(
    mine: Bool = true,
    pageToken: String? = nil,
    completionHandler:
      @escaping @Sendable (Result<YouTubeLiveStreamPickerPage, any Error>) -> Void
  ) {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("liveStreams"), resolvingAgainstBaseURL: false)
    components?.queryItems = [
      URLQueryItem(name: "part", value: "id,snippet,cdn,status"),
      URLQueryItem(name: "mine", value: mine ? "true" : "false"),
      URLQueryItem(name: "maxResults", value: "50"),
    ]
    if let pageToken {
      components?.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken))
    }
    guard let url = components?.url else {
      completionHandler(.failure(YouTubeLiveAPIError.invalidURL))
      return
    }

    var request = authorizedRequest(url: url)
    request.httpMethod = "GET"

    send(request, completionHandler: completionHandler)
  }

  public func liveStream(
    id: String,
    completionHandler: @escaping @Sendable (Result<YouTubeLiveStream?, any Error>) -> Void
  ) {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("liveStreams"), resolvingAgainstBaseURL: false)
    components?.queryItems = [
      URLQueryItem(name: "part", value: "id,snippet,cdn,status,contentDetails"),
      URLQueryItem(name: "id", value: id),
    ]
    guard let url = components?.url else {
      completionHandler(.failure(YouTubeLiveAPIError.invalidURL))
      return
    }

    var request = authorizedRequest(url: url)
    request.httpMethod = "GET"

    send(request) { (result: Result<YouTubeLiveStreamListResponse, any Error>) in
      completionHandler(result.map { $0.items.first })
    }
  }

  private static func rtmpsDestination(
    from stream: YouTubeLiveStream?
  ) throws -> RTMPSDestination {
    guard let stream else { throw YouTubeDualRTMPSConfigurationError.liveStreamNotFound }
    guard stream.cdn?.ingestionType == "rtmp" else {
      throw YouTubeDualRTMPSConfigurationError.unsupportedIngestionType
    }
    guard let destination = stream.cdn?.ingestionInfo?.rtmpsDestination else {
      throw YouTubeDualRTMPSConfigurationError.missingDestination
    }
    return destination
  }

  /// Converts a LiveStream with RTMPS ingestion into a stream key configuration that
  /// remembers the LiveStream it came from. The stream title becomes the name.
  public static func rtmpsStreamKeyConfiguration(
    from stream: YouTubeLiveStream?
  ) throws -> YouTubeRTMPSStreamKeyConfiguration {
    guard let stream, let id = stream.id else {
      throw YouTubeDualRTMPSConfigurationError.liveStreamNotFound
    }
    _ = try rtmpsDestination(from: stream)
    guard let info = stream.cdn?.ingestionInfo, let streamURL = info.rtmpsIngestionAddress,
      let streamKey = info.streamName
    else { throw YouTubeDualRTMPSConfigurationError.missingDestination }
    let title = stream.snippet?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var configuration = YouTubeRTMPSStreamKeyConfiguration(
      sourceLiveStreamID: id, name: title.isEmpty ? id : title, streamURL: streamURL,
      backupServerURL: info.rtmpsBackupIngestionAddress ?? "", streamKey: streamKey)
    if (try? configuration.destination()) == nil {
      // The backup server is optional; drop one that LDTX cannot use rather than the stream.
      configuration.backupServerURL = ""
      guard (try? configuration.destination()) != nil else {
        throw YouTubeDualRTMPSConfigurationError.missingDestination
      }
    }
    return configuration
  }

  public func listChannels(
    mine: Bool = true,
    completionHandler: @escaping @Sendable (Result<[YouTubeChannel], any Error>) -> Void
  ) {
    var components = URLComponents(
      url: baseURL.appendingPathComponent("channels"), resolvingAgainstBaseURL: false)
    components?.queryItems = [
      URLQueryItem(name: "part", value: "id,snippet"),
      URLQueryItem(name: "mine", value: mine ? "true" : "false"),
      URLQueryItem(name: "maxResults", value: "1"),
    ]
    guard let url = components?.url else {
      completionHandler(.failure(YouTubeLiveAPIError.invalidURL))
      return
    }

    var request = authorizedRequest(url: url)
    request.httpMethod = "GET"

    send(request) { (result: Result<YouTubeChannelListResponse, any Error>) in
      completionHandler(result.map(\.items))
    }
  }

  private func authorizedRequest(url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.timeoutInterval = 30
    return request
  }

  private func send<Response: Decodable & Sendable>(
    _ request: URLRequest,
    completionHandler: @escaping @Sendable (Result<Response, any Error>) -> Void
  ) {
    responseData(for: request) { result in
      completionHandler(
        result.flatMap { data in
          Result { try JSONDecoder().decode(Response.self, from: data) }
        })
    }
  }

  private func responseData(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<Data, any Error>) -> Void
  ) {
    session.data(for: request) { result in
      completionHandler(
        result.flatMap { payload in
          let (data, response) = payload
          guard let httpResponse = response as? HTTPURLResponse else {
            return .failure(YouTubeLiveAPIError.nonHTTPResponse)
          }
          guard (200..<300).contains(httpResponse.statusCode) else {
            return .failure(
              YouTubeLiveAPIError.rejected(
                statusCode: httpResponse.statusCode,
                body: data
              ))
          }
          return .success(data)
        })
    }
  }
}

/// The client holds an access token, so it never prints its contents.
extension YouTubeLiveAPIClient: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String { "YouTubeLiveAPIClient(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: []) }
}
