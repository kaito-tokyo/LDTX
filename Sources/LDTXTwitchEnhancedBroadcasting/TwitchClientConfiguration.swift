// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs

/// A Canvas Twitch should plan tracks for, in the order of the request's `canvases`.
public struct TwitchClientConfigurationCanvas: Equatable, Sendable {
  public var width: Int
  public var height: Int
  public var frameRate: Int

  public init(width: Int, height: Int, frameRate: Int) {
    self.width = width
    self.height = height
    self.frameRate = frameRate
  }
}

/// The body of a Twitch GetClientConfiguration request (schema `2025-01-25`).
///
/// Field names and JSON types follow OBS Studio exactly, including explicit `null`s: Twitch
/// rejects a body whose field types differ (for example a string `system.build`) with HTTP 400.
public struct TwitchClientConfigurationRequest: Sendable {
  public static let schemaVersion = "2025-01-25"
  public static let clientName = "ldtx"

  public var streamKey: String
  public var clientVersion: String
  public var system: TwitchSystemInformation
  /// Canvas 0 is Landscape; Dual Format adds Portrait as canvas 1.
  public var canvases: [TwitchClientConfigurationCanvas]
  public var maximumVideoTracks: Int?
  public var maximumAggregateBitrateKbps: Int?
  public var audioSampleRate: Int
  public var audioChannels: Int
  /// Whether Twitch should plan a separate AAC track for the VOD. Twitch ignores it unless the
  /// stream key starts with `live_`.
  public var vodTrackAudio: Bool

  public init(
    streamKey: String,
    clientVersion: String,
    system: TwitchSystemInformation,
    canvases: [TwitchClientConfigurationCanvas],
    maximumVideoTracks: Int? = nil,
    maximumAggregateBitrateKbps: Int? = nil,
    audioSampleRate: Int = 48_000,
    audioChannels: Int = 2,
    vodTrackAudio: Bool = false
  ) {
    self.streamKey = streamKey
    self.clientVersion = clientVersion
    self.system = system
    self.canvases = canvases
    self.maximumVideoTracks = maximumVideoTracks
    self.maximumAggregateBitrateKbps = maximumAggregateBitrateKbps
    self.audioSampleRate = audioSampleRate
    self.audioChannels = audioChannels
    self.vodTrackAudio = vodTrackAudio
  }

  /// The JSON object sent as the request body.
  public var jsonObject: [String: Any] {
    [
      "service": "IVS",
      "schema_version": Self.schemaVersion,
      "authentication": streamKey,
      "client": [
        "name": Self.clientName, "version": clientVersion, "supported_codecs": ["h264"],
      ] as [String: Any],
      "capabilities": [
        "cpu": [
          "physical_cores": system.physicalCores,
          "logical_cores": system.logicalCores,
          "speed": NSNull(),
          "name": system.cpuName,
        ] as [String: Any],
        "memory": ["total": system.totalMemory, "free": system.freeMemory],
        "gaming_features": NSNull(),
        "system": [
          "version": system.operatingSystemVersion,
          "name": "macOS",
          "build": 0,
          "release": "unknown",
          "revision": "",
          "bits": 64,
          "arm": system.isARM,
          "armEmulation": false,
        ] as [String: Any],
        "gpu": [
          [
            "model": system.cpuName,
            "vendor_id": 0x106B,
            "device_id": 0,
            "dedicated_video_memory": 0,
            "shared_system_memory": 0,
            "driver_version": NSNull(),
          ] as [String: Any]
        ],
      ] as [String: Any],
      "preferences": [
        "maximum_aggregate_bitrate": maximumAggregateBitrateKbps.map { $0 as Any } ?? NSNull(),
        "maximum_video_tracks": maximumVideoTracks.map { $0 as Any } ?? NSNull(),
        "vod_track_audio": vodTrackAudio,
        "composition_gpu_index": 0,
        "audio_samples_per_sec": audioSampleRate,
        "audio_channels": audioChannels,
        "audio_max_buffering_ms": 960,
        "audio_fixed_buffering": false,
        "canvases": canvases.map { canvas in
          [
            "width": canvas.width, "height": canvas.height,
            "canvas_width": canvas.width, "canvas_height": canvas.height,
            "framerate": ["numerator": canvas.frameRate, "denominator": 1],
          ] as [String: Any]
        },
      ] as [String: Any],
    ]
  }

  public func httpBody() throws -> Data {
    try JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys])
  }
}

/// A Twitch GetClientConfiguration response. Unknown fields are ignored.
public struct TwitchClientConfigurationResponse: Decodable, Equatable, Sendable {
  public struct Meta: Decodable, Equatable, Sendable {
    public var configID: String?

    enum CodingKeys: String, CodingKey { case configID = "config_id" }
  }

  public struct Status: Decodable, Equatable, Sendable {
    public var result: String?
    public var htmlEnUS: String?

    enum CodingKeys: String, CodingKey {
      case result
      case htmlEnUS = "html_en_us"
    }
  }

  public struct IngestEndpoint: Decodable, Equatable, Sendable {
    public var `protocol`: String?
    public var urlTemplate: String?
    public var authentication: String?

    enum CodingKeys: String, CodingKey {
      case `protocol`
      case urlTemplate = "url_template"
      case authentication
    }
  }

  public struct FrameRate: Decodable, Equatable, Sendable {
    public var numerator: Int?
    public var denominator: Int?
  }

  public struct EncoderSettings: Decodable, Equatable, Sendable {
    public var bitrate: Int?
    public var keyintSec: Int?
    public var profile: String?
    public var rateControl: String?
    public var bf: Int?

    enum CodingKeys: String, CodingKey {
      case bitrate
      case keyintSec = "keyint_sec"
      case profile
      case rateControl = "rate_control"
      case bf
    }
  }

  public struct EncoderConfiguration: Decodable, Equatable, Sendable {
    public var type: String?
    public var width: Int?
    public var height: Int?
    public var framerate: FrameRate?
    public var settings: EncoderSettings?
    public var canvasIndex: Int?

    enum CodingKeys: String, CodingKey {
      case type, width, height, framerate, settings
      case canvasIndex = "canvas_index"
    }
  }

  public struct AudioSettings: Decodable, Equatable, Sendable {
    public var bitrate: Int?
  }

  public struct AudioConfiguration: Decodable, Equatable, Sendable {
    public var codec: String?
    public var trackID: Int?
    public var channels: Int?
    public var settings: AudioSettings?

    enum CodingKeys: String, CodingKey {
      case codec
      case trackID = "track_id"
      case channels, settings
    }
  }

  public struct AudioConfigurations: Decodable, Equatable, Sendable {
    public var live: [AudioConfiguration]?
    /// Present only when the request set `vod_track_audio`.
    public var vod: [AudioConfiguration]?
  }

  public var meta: Meta?
  public var status: Status?
  public var ingestEndpoints: [IngestEndpoint]?
  public var encoderConfigurations: [EncoderConfiguration]?
  public var audioConfigurations: AudioConfigurations?

  enum CodingKeys: String, CodingKey {
    case meta, status
    case ingestEndpoints = "ingest_endpoints"
    case encoderConfigurations = "encoder_configurations"
    case audioConfigurations = "audio_configurations"
  }
}

public enum TwitchClientConfigurationError: Error, Equatable, LocalizedError {
  case nonHTTPResponse
  /// Twitch answered with a non-200 status. `message` is the start of the body, with the stream
  /// key removed.
  case rejected(statusCode: Int, message: String)
  case unreadableResponse

  public var errorDescription: String? {
    switch self {
    case .nonHTTPResponse:
      "The Enhanced Broadcasting configuration request got a non-HTTP response."
    case .rejected(let statusCode, let message):
      message.isEmpty
        ? "The Enhanced Broadcasting configuration request was rejected with HTTP \(statusCode)."
        : "The Enhanced Broadcasting configuration request was rejected with HTTP \(statusCode): \(message)"
    case .unreadableResponse:
      "The Enhanced Broadcasting configuration could not be read."
    }
  }
}

/// Requests an Enhanced Broadcasting configuration from Twitch.
public struct TwitchClientConfigurationClient: Sendable {
  public static let defaultURL = URL(
    string: "https://ingest.twitch.tv/api/v3/GetClientConfiguration")!
  static let maximumMessageLength = 500

  public var transport: any HTTPSession
  public var url: URL

  public init(
    transport: any HTTPSession = URLSession.shared,
    url: URL = TwitchClientConfigurationClient.defaultURL
  ) {
    self.transport = transport
    self.url = url
  }

  public func fetch(
    _ request: TwitchClientConfigurationRequest,
    completionHandler:
      @escaping @Sendable (Result<TwitchClientConfigurationResponse, any Error>) -> Void
  ) {
    var urlRequest = URLRequest(url: url, timeoutInterval: 30)
    urlRequest.httpMethod = "POST"
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    do {
      urlRequest.httpBody = try request.httpBody()
    } catch {
      completionHandler(.failure(error))
      return
    }
    let streamKey = request.streamKey
    transport.data(for: urlRequest) { result in
      completionHandler(
        Result {
          let (data, response) = try result.get()
          guard let response = response as? HTTPURLResponse else {
            throw TwitchClientConfigurationError.nonHTTPResponse
          }
          guard response.statusCode == 200 else {
            throw TwitchClientConfigurationError.rejected(
              statusCode: response.statusCode,
              message: Self.redactedMessage(data, removing: streamKey))
          }
          do {
            return try JSONDecoder().decode(TwitchClientConfigurationResponse.self, from: data)
          } catch {
            throw TwitchClientConfigurationError.unreadableResponse
          }
        })
    }
  }

  static func redactedMessage(_ data: Data, removing secret: String) -> String {
    var message = String(decoding: data, as: UTF8.self)
    if !secret.isEmpty { message = message.replacingOccurrences(of: secret, with: "<redacted>") }
    // A rejection may echo the credential without the query supplied by the caller.
    if let delimiter = secret.firstIndex(of: "?"), delimiter != secret.startIndex {
      let credential = String(secret[..<delimiter])
      message = message.replacingOccurrences(of: credential, with: "<redacted>")
    }
    message = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard message.count > maximumMessageLength else { return message }
    return String(message.prefix(maximumMessageLength)) + "…"
  }
}

/// The request holds the stream key, so it never prints its contents.
extension TwitchClientConfigurationRequest: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  public var description: String { "TwitchClientConfigurationRequest(<redacted>)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: []) }
}
