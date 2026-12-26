// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXYouTube
import Testing

@Suite(.tags(.easy))
struct YouTubeLiveAPIClientUnitTestSuite {
  @Test("LUB-1017: List channels requests authenticated channel")
  func listChannelsRequestsAuthenticatedChannel() async throws {
    let session = MockHTTPSession { request in
      assertEqual(request.httpMethod, "GET")
      assertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
      assertEqual(request.url?.path, "/youtube/v3/channels")

      let queryItems =
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let query = Dictionary(
        uniqueKeysWithValues: queryItems.compactMap { item in
          item.value.map { (item.name, $0) }
        })
      assertEqual(query["part"], "id,snippet")
      assertEqual(query["mine"], "true")
      assertEqual(query["maxResults"], "1")

      let responseBody = """
        {
          "items": [
            {
              "id": "UCchannel-id",
              "snippet": {
                "title": "LDTX Channel"
              }
            }
          ]
        }
        """
      return (
        Data(responseBody.utf8),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let client = YouTubeLiveAPIClient(
      accessToken: "access-token",
      session: session,
      baseURL: URL(string: "https://www.googleapis.com/youtube/v3")!
    )

    let channels = try await client.awaitListChannels()

    assertEqual(channels.first?.id, "UCchannel-id")
    assertEqual(channels.first?.snippet?.title, "LDTX Channel")
  }

  @Test("LUB-1017: Live stream requests specific stream ID")
  func liveStreamRequestsSpecificStreamID() async throws {
    let session = MockHTTPSession { request in
      assertEqual(request.httpMethod, "GET")
      assertEqual(request.url?.path, "/youtube/v3/liveStreams")

      let queryItems =
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let query = Dictionary(
        uniqueKeysWithValues: queryItems.compactMap { item in
          item.value.map { (item.name, $0) }
        })
      assertEqual(query["part"], "id,snippet,cdn,status,contentDetails")
      assertEqual(query["id"], "stream-id")
      assertNil(query["mine"])

      let responseBody = """
        {
          "items": [
            {
              "id": "stream-id",
              "cdn": {
                "ingestionType": "dash",
                "ingestionInfo": {
                  "ingestionAddress": "https://upload.youtube.com/dash_upload?cid=abc&file=",
                  "streamName": "secret-key",
                  "rtmpsIngestionAddress": "rtmps://a.rtmps.youtube.com/live2",
                  "rtmpsBackupIngestionAddress": "rtmps://b.rtmps.youtube.com/live2"
                },
                "resolution": "1080p",
                "frameRate": "60fps"
              },
              "status": {
                "streamStatus": "active",
                "healthStatus": {
                  "status": "bad",
                  "configurationIssues": [
                    {
                      "type": "badContainer",
                      "severity": "error",
                      "reason": "Bad video settings",
                      "description": "Change the container format."
                    }
                  ]
                }
              },
              "contentDetails": {
                "isReusable": true
              }
            }
          ]
        }
        """
      return (
        Data(responseBody.utf8),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let client = YouTubeLiveAPIClient(
      accessToken: "access-token",
      session: session,
      baseURL: URL(string: "https://www.googleapis.com/youtube/v3")!
    )

    let stream = try await client.awaitLiveStream(id: "stream-id")

    assertEqual(stream?.id, "stream-id")
    assertEqual(stream?.status?.streamStatus, "active")
    assertEqual(stream?.status?.healthStatus?.status, "bad")
    assertEqual(
      stream?.status?.healthStatus?.configurationIssues?.first?.type, "badContainer")
    assertEqual(
      stream?.cdn?.ingestionInfo?.rtmpsURL?.absoluteString,
      "rtmps://a.rtmps.youtube.com/live2")
    assertEqual(stream?.cdn?.ingestionInfo?.streamName, "secret-key")
    assertNotNil(stream?.cdn?.ingestionInfo?.rtmpsDestination)
  }

  @Test("A LiveStream has no destination unless its RTMPS address uses TLS")
  func liveStreamDestinationRequiresTLS() {
    let plain = YouTubeLiveStream.IngestionInfo(
      streamName: "secret-key", rtmpsIngestionAddress: "rtmp://a.rtmp.youtube.com/live2")
    assertTrue(plain.rtmpsDestination == nil)
  }

  @Test("LUB-1017: Live stream picker pages use maximum page size and discard secrets")
  func liveStreamPickerPagesUseMaximumPageSizeAndDiscardSecrets() async throws {
    let session = MockHTTPSession { request in
      let queryItems =
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let query = Dictionary(
        uniqueKeysWithValues: queryItems.compactMap { item in
          item.value.map { (item.name, $0) }
        })
      assertEqual(query["part"], "id,snippet,cdn,status")
      assertEqual(query["mine"], "true")
      assertEqual(query["maxResults"], "50")
      assertEqual(query["pageToken"], "next-token")

      let responseBody = """
        {
          "items": [
            {
              "id": "rtmps-stream",
              "snippet": { "title": "Portrait" },
              "cdn": {
                "ingestionType": "rtmp",
                "ingestionInfo": {
                  "streamName": "secret-key",
                  "rtmpsIngestionAddress": "rtmps://a.rtmp.youtube.com/live2"
                },
                "resolution": "1080p",
                "frameRate": "60fps"
              },
              "status": { "streamStatus": "ready" }
            },
            {
              "id": "dash-stream",
              "snippet": { "title": "DASH" },
              "cdn": {
                "ingestionType": "dash",
                "ingestionInfo": {
                  "streamName": "other-secret",
                  "rtmpsIngestionAddress": "rtmps://b.rtmp.youtube.com/live2"
                },
                "resolution": "1080p",
                "frameRate": "60fps"
              }
            }
          ]
        }
        """
      return (
        Data(responseBody.utf8),
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      )
    }
    let client = YouTubeLiveAPIClient(
      accessToken: "access-token",
      session: session,
      baseURL: URL(string: "https://www.googleapis.com/youtube/v3")!)

    let page = try await client.awaitLiveStreamPickerPage(pageToken: "next-token")

    assertTrue(page.items[0].supportsRTMPS)
    assertFalse(page.items[1].supportsRTMPS)
    assertEqual(page.items[0].snippet?.title, "Portrait")
    assertFalse(String(reflecting: page).contains("secret-key"))
  }

}

private func assertEqual<Value: Equatable>(_ actual: Value, _ expected: Value) {
  if actual != expected {
    Issue.record("Expected \(expected), got \(actual)")
  }
}

private func assertNil<Value>(_ value: Value?) {
  if value != nil {
    Issue.record("Expected nil, got \(String(describing: value))")
  }
}

private func assertNotNil<Value>(_ value: Value?) {
  if value == nil {
    Issue.record("Expected a non-nil value")
  }
}

private func assertTrue(_ value: Bool) {
  if !value {
    Issue.record("Expected true")
  }
}

private func assertFalse(_ value: Bool) {
  if value {
    Issue.record("Expected false")
  }
}

private func unwrap<Value>(_ value: Value?) throws -> Value {
  try require(value)
}

private final class MockHTTPSession: HTTPSession, @unchecked Sendable {
  private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

  init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
    self.handler = handler
  }

  func data(
    for request: URLRequest,
    completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
  ) {
    Task {
      do {
        completionHandler(.success(try await handler(request)))
      } catch {
        completionHandler(.failure(error))
      }
    }
  }
}

extension YouTubeLiveAPIClient {
  fileprivate func awaitLiveStreamPickerPage(pageToken: String?) async throws
    -> YouTubeLiveStreamPickerPage
  {
    try await withCheckedThrowingContinuation { continuation in
      listLiveStreamPickerPage(pageToken: pageToken) { continuation.resume(with: $0) }
    }
  }

  fileprivate func awaitListChannels() async throws -> [YouTubeChannel] {
    try await withCheckedThrowingContinuation { continuation in
      listChannels { continuation.resume(with: $0) }
    }
  }

  fileprivate func awaitLiveStream(id: String) async throws -> YouTubeLiveStream? {
    try await withCheckedThrowingContinuation { continuation in
      liveStream(id: id) { continuation.resume(with: $0) }
    }
  }

}
