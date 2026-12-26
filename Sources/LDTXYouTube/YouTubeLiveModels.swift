// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXRTMPS

public enum YouTubeLiveScope {
  public static let manageLiveStreaming = "https://www.googleapis.com/auth/youtube"
}

public struct YouTubeChannel: Codable, Equatable, Sendable, Identifiable {
  public var kind: String?
  public var etag: String?
  public var id: String?
  public var snippet: Snippet?

  public init(
    kind: String? = nil,
    etag: String? = nil,
    id: String? = nil,
    snippet: Snippet? = nil
  ) {
    self.kind = kind
    self.etag = etag
    self.id = id
    self.snippet = snippet
  }

  public struct Snippet: Codable, Equatable, Sendable {
    public var title: String?
    public var description: String?
    public var customUrl: String?

    public init(
      title: String? = nil,
      description: String? = nil,
      customUrl: String? = nil
    ) {
      self.title = title
      self.description = description
      self.customUrl = customUrl
    }
  }
}

public struct YouTubeLiveStream: Codable, Equatable, Sendable, Identifiable,
  CustomStringConvertible, CustomDebugStringConvertible
{
  public var kind: String?
  public var etag: String?
  public var id: String?
  public var snippet: Snippet?
  public var cdn: CDN?
  public var status: Status?
  public var contentDetails: ContentDetails?

  public init(
    kind: String? = nil,
    etag: String? = nil,
    id: String? = nil,
    snippet: Snippet? = nil,
    cdn: CDN? = nil,
    status: Status? = nil,
    contentDetails: ContentDetails? = nil
  ) {
    self.kind = kind
    self.etag = etag
    self.id = id
    self.snippet = snippet
    self.cdn = cdn
    self.status = status
    self.contentDetails = contentDetails
  }

  public var description: String { "YouTubeLiveStream(<redacted>)" }
  public var debugDescription: String { description }

  public struct Snippet: Codable, Equatable, Sendable {
    public var publishedAt: String?
    public var channelId: String?
    public var title: String
    public var description: String?

    public init(
      publishedAt: String? = nil, channelId: String? = nil, title: String,
      description: String? = nil
    ) {
      self.publishedAt = publishedAt
      self.channelId = channelId
      self.title = title
      self.description = description
    }
  }

  public struct CDN: Codable, Equatable, Sendable {
    public var ingestionType: String
    public var ingestionInfo: IngestionInfo?
    public var resolution: String
    public var frameRate: String

    public init(
      ingestionType: String, ingestionInfo: IngestionInfo? = nil, resolution: String,
      frameRate: String
    ) {
      self.ingestionType = ingestionType
      self.ingestionInfo = ingestionInfo
      self.resolution = resolution
      self.frameRate = frameRate
    }
  }

  public struct IngestionInfo: Codable, Equatable, Sendable, CustomStringConvertible,
    CustomDebugStringConvertible
  {
    public var streamName: String?
    public var ingestionAddress: String?
    public var backupIngestionAddress: String?
    public var rtmpsIngestionAddress: String?
    public var rtmpsBackupIngestionAddress: String?

    public init(
      streamName: String? = nil, ingestionAddress: String? = nil,
      backupIngestionAddress: String? = nil,
      rtmpsIngestionAddress: String? = nil,
      rtmpsBackupIngestionAddress: String? = nil
    ) {
      self.streamName = streamName
      self.ingestionAddress = ingestionAddress
      self.backupIngestionAddress = backupIngestionAddress
      self.rtmpsIngestionAddress = rtmpsIngestionAddress
      self.rtmpsBackupIngestionAddress = rtmpsBackupIngestionAddress
    }

    public var description: String { "YouTubeLiveStream.IngestionInfo(<redacted>)" }
    public var debugDescription: String { description }

    public var rtmpsURL: URL? {
      guard let rtmpsIngestionAddress else { return nil }
      return URL(string: rtmpsIngestionAddress)
    }

    public var rtmpsDestination: RTMPSDestination? {
      guard let rtmpsURL, let streamName else { return nil }
      let destination = try? RTMPSDestination(ingestionURL: rtmpsURL, streamName: streamName)
      return destination?.usesTLS == true ? destination : nil
    }
  }

  public struct Status: Codable, Equatable, Sendable {
    public var streamStatus: String?
    public var healthStatus: HealthStatus?

    public init(streamStatus: String? = nil, healthStatus: HealthStatus? = nil) {
      self.streamStatus = streamStatus
      self.healthStatus = healthStatus
    }
  }

  public struct HealthStatus: Codable, Equatable, Sendable {
    public var status: String?
    public var lastUpdateTimeSeconds: String?
    public var configurationIssues: [ConfigurationIssue]?

    public init(
      status: String? = nil,
      lastUpdateTimeSeconds: String? = nil,
      configurationIssues: [ConfigurationIssue]? = nil
    ) {
      self.status = status
      self.lastUpdateTimeSeconds = lastUpdateTimeSeconds
      self.configurationIssues = configurationIssues
    }

    public struct ConfigurationIssue: Codable, Equatable, Sendable {
      public var type: String?
      public var severity: String?
      public var reason: String?
      public var description: String?

      public init(
        type: String? = nil,
        severity: String? = nil,
        reason: String? = nil,
        description: String? = nil
      ) {
        self.type = type
        self.severity = severity
        self.reason = reason
        self.description = description
      }
    }
  }

  public struct ContentDetails: Codable, Equatable, Sendable {
    public var closedCaptionsIngestionUrl: String?
    public var isReusable: Bool?

    public init(closedCaptionsIngestionUrl: String? = nil, isReusable: Bool? = nil) {
      self.closedCaptionsIngestionUrl = closedCaptionsIngestionUrl
      self.isReusable = isReusable
    }
  }
}

public struct YouTubeLiveStreamListResponse: Decodable, Equatable, Sendable {
  public var items: [YouTubeLiveStream]
}

/// Secret-free metadata for selecting an RTMPS LiveStream. The custom CDN
/// decoder records only whether a complete RTMPS destination exists and never
/// retains the stream name or ingestion URLs returned by the API.
public struct YouTubeLiveStreamPickerItem: Decodable, Equatable, Sendable, Identifiable {
  public var id: String?
  public var snippet: YouTubeLiveStream.Snippet?
  public var status: YouTubeLiveStream.Status?
  public var supportsRTMPS: Bool

  private enum CodingKeys: String, CodingKey {
    case id, snippet, status, cdn
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(String.self, forKey: .id)
    snippet = try container.decodeIfPresent(YouTubeLiveStream.Snippet.self, forKey: .snippet)
    status = try container.decodeIfPresent(YouTubeLiveStream.Status.self, forKey: .status)
    supportsRTMPS =
      try container.decodeIfPresent(PickerCDN.self, forKey: .cdn)?.supportsRTMPS
      ?? false
  }

  private struct PickerCDN: Decodable {
    var supportsRTMPS: Bool

    private enum CodingKeys: String, CodingKey {
      case ingestionType, ingestionInfo
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let ingestionType = try container.decodeIfPresent(String.self, forKey: .ingestionType)
      let info = try container.decodeIfPresent(PickerIngestionInfo.self, forKey: .ingestionInfo)
      supportsRTMPS = ingestionType == "rtmp" && info?.hasCompleteDestination == true
    }
  }

  private struct PickerIngestionInfo: Decodable {
    var hasCompleteDestination: Bool

    private enum CodingKeys: String, CodingKey {
      case streamName, rtmpsIngestionAddress
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      let streamName = try container.decodeIfPresent(String.self, forKey: .streamName)
      let address = try container.decodeIfPresent(String.self, forKey: .rtmpsIngestionAddress)
      if let streamName, let address, let url = URL(string: address) {
        hasCompleteDestination =
          (try? RTMPSDestination(ingestionURL: url, streamName: streamName))?.usesTLS == true
      } else {
        hasCompleteDestination = false
      }
    }
  }
}

public struct YouTubeLiveStreamPickerPage: Decodable, Equatable, Sendable {
  public var items: [YouTubeLiveStreamPickerItem]
  public var nextPageToken: String?
}

public struct YouTubeChannelListResponse: Decodable, Equatable, Sendable {
  public var items: [YouTubeChannel]
}

/// Reflection shows no stored values, matching the redacted description.
extension YouTubeLiveStream: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Reflection shows no stored values, matching the redacted description.
extension YouTubeLiveStream.IngestionInfo: CustomReflectable {
  public var customMirror: Mirror { Mirror(self, children: []) }
}
