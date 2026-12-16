// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXTwitchEnhancedBroadcasting
import Testing

extension OutputTestSuite {
  @Suite
  struct TwitchEnhancedBroadcastingUnitTestSuite {
    static let landscape = TwitchClientConfigurationCanvas(width: 1920, height: 1080, frameRate: 60)
    static let portrait = TwitchClientConfigurationCanvas(width: 1080, height: 1920, frameRate: 60)
    static let system = TwitchSystemInformation(
      cpuName: "Apple M2 Pro", physicalCores: 12, logicalCores: 12, totalMemory: 32 << 30,
      freeMemory: 8 << 30, operatingSystemVersion: "Version 27.2", isARM: true)

    struct RequestCase: Sendable, CustomTestStringConvertible {
      var canvases: [TwitchClientConfigurationCanvas]
      var maximumVideoTracks: Int?
      var maximumAggregateBitrateKbps: Int?
      var testDescription: String {
        "\(canvases.count) Canvases, tracks \(maximumVideoTracks.map(String.init) ?? "Auto")"
      }

      static let all = [
        RequestCase(canvases: [landscape]),
        RequestCase(
          canvases: [landscape, portrait], maximumVideoTracks: 4,
          maximumAggregateBitrateKbps: 10_000),
      ]
    }

    @Test(
      "LUB-1076: Ask Twitch for tracks with OBS's field types", arguments: RequestCase.all)
    func askTwitchWithOBSFieldTypes(_ testCase: RequestCase) throws {
      let request = TwitchClientConfigurationRequest(
        streamKey: "live_123_abc", clientVersion: "1.0", system: Self.system,
        canvases: testCase.canvases, maximumVideoTracks: testCase.maximumVideoTracks,
        maximumAggregateBitrateKbps: testCase.maximumAggregateBitrateKbps)
      let body = try #require(
        try JSONSerialization.jsonObject(with: request.httpBody()) as? [String: Any])

      #expect(body["authentication"] as? String == "live_123_abc")
      #expect(body["schema_version"] as? String == "2025-01-25")
      let capabilities = try #require(body["capabilities"] as? [String: Any])
      let system = try #require(capabilities["system"] as? [String: Any])
      #expect(system["build"] as? Int == 0)
      #expect(capabilities["gaming_features"] is NSNull)
      let preferences = try #require(body["preferences"] as? [String: Any])
      let canvases = try #require(preferences["canvases"] as? [[String: Any]])
      #expect(canvases.map { $0["width"] as? Int } == testCase.canvases.map(\.width))
      #expect(canvases.map { $0["height"] as? Int } == testCase.canvases.map(\.height))
      if let tracks = testCase.maximumVideoTracks {
        #expect(preferences["maximum_video_tracks"] as? Int == tracks)
      } else {
        #expect(preferences["maximum_video_tracks"] is NSNull)
      }
      if let kbps = testCase.maximumAggregateBitrateKbps {
        #expect(preferences["maximum_aggregate_bitrate"] as? Int == kbps)
      } else {
        #expect(preferences["maximum_aggregate_bitrate"] is NSNull)
      }
    }

    @Test("LUB-1076: Accept a Dual Format configuration LDTX can encode")
    func acceptDualFormatConfiguration() throws {
      let plan = try TwitchEnhancedBroadcastingPlan(
        response: Self.response(), canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2)

      #expect(
        plan.videoTracks.map {
          [$0.trackID, $0.canvasIndex, $0.width, $0.height, $0.frameRate, $0.bitRate]
        } == [
          [0, 0, 1920, 1080, 60, 7_500_000], [1, 0, 1280, 720, 60, 3_500_000],
          [2, 0, 640, 360, 30, 500_000], [3, 1, 1080, 1920, 60, 5_000_000],
          [4, 1, 360, 640, 30, 500_000],
        ])
      #expect(plan.videoTracks.map(\.profile) == [.high, .high, .main, .high, .main])
      #expect(plan.ingestURL.absoluteString == "rtmps://ingest.example.net:443/app")
      #expect(plan.streamName == "live_123_abc?clientConfigId=config-1")
      #expect(plan.audioBitRate == 160_000)
      #expect(plan.status == .success)
      #expect(!plan.description.contains("live_123_abc"))
    }

    struct RefusalCase: Sendable, CustomTestStringConvertible {
      var difference: String
      var edit: @Sendable (inout [String: Any]) -> Void
      var error: TwitchEnhancedBroadcastingPlanError
      var testDescription: String { difference }

      static let all = [
        RefusalCase(
          difference: "another encoder type", edit: { $0["type"] = "obs_x264" },
          error: .unsupportedTrack(trackID: 0)),
        RefusalCase(
          difference: "B-frames", edit: { $0.settings["bf"] = 2 },
          error: .unsupportedTrack(trackID: 0)),
        RefusalCase(
          difference: "variable bit rate", edit: { $0.settings["rate_control"] = "VBR" },
          error: .unsupportedTrack(trackID: 0)),
        RefusalCase(
          difference: "2560x1440",
          edit: {
            $0["width"] = 2560
            $0["height"] = 1440
          },
          error: .unsupportedTrackSize(trackID: 0)),
        RefusalCase(
          difference: "45 fps", edit: { $0["framerate"] = ["numerator": 45, "denominator": 1] },
          error: .unsupportedTrackSize(trackID: 0)),
        RefusalCase(
          difference: "an odd width", edit: { $0["width"] = 1279 },
          error: .unsupportedTrackSize(trackID: 0)),
        RefusalCase(
          difference: "a 4 second key interval", edit: { $0.settings["keyint_sec"] = 4 },
          error: .unsupportedKeyFrameInterval(trackID: 0)),
        RefusalCase(
          difference: "Canvas 1", edit: { $0["canvas_index"] = 1 },
          error: .unknownCanvas(trackID: 0)),
      ]
    }

    @Test(
      "LUB-1076: Refuse tracks LDTX cannot encode from its Canvas", arguments: RefusalCase.all)
    func refuseTracksLDTXCannotEncode(_ testCase: RefusalCase) throws {
      var track = Self.track(width: 1280, height: 720, frameRate: 60, kbps: 3500, canvas: 0)
      testCase.edit(&track)
      let response = try Self.response(encoders: [track])

      #expect(throws: testCase.error) {
        try TwitchEnhancedBroadcastingPlan(
          response: response, canvases: [Self.landscape], keyFrameIntervalSeconds: 2)
      }
    }

    struct StatusCase: Sendable, CustomTestStringConvertible {
      var result: String?
      var status: TwitchEnhancedBroadcastingStatus?
      var error: TwitchEnhancedBroadcastingPlanError?
      var testDescription: String { result ?? "missing" }

      static let message = "Heads Up: Your GPU & driver are not optimal."
      static let all = [
        StatusCase(result: "success", status: .success),
        StatusCase(result: nil, status: .success),
        StatusCase(result: "warning", status: .warning(message)),
        StatusCase(result: "error", error: .refused(message)),
      ]
    }

    @Test("LUB-1076: Carry Twitch's rating of the Mac", arguments: StatusCase.all)
    func carryTwitchRating(_ testCase: StatusCase) throws {
      let status: [String: Any]? = testCase.result.map {
        [
          "result": $0,
          "html_en_us": "<p>Heads Up: Your GPU &amp; driver are <b>not optimal</b>.</p>",
        ]
      }
      let response = try Self.response(status: status)
      let make = {
        try TwitchEnhancedBroadcastingPlan(
          response: response, canvases: [Self.landscape, Self.portrait],
          keyFrameIntervalSeconds: 2)
      }
      if let error = testCase.error {
        #expect(throws: error) { try make() }
      } else {
        #expect(try make().status == testCase.status)
      }
    }

    @Test("LUB-1076: Report a rejected request without the stream key")
    func reportRejectedRequestWithoutStreamKey() async throws {
      let body = Data(#"{"error":"bad key live_123_abc"}"#.utf8)
      let client = TwitchClientConfigurationClient(
        transport: FixedTransport(statusCode: 400, body: body))
      let request = TwitchClientConfigurationRequest(
        streamKey: "live_123_abc", clientVersion: "1.0", system: Self.system,
        canvases: [Self.landscape])

      await #expect(
        throws: TwitchClientConfigurationError.rejected(
          statusCode: 400, message: #"{"error":"bad key <redacted>"}"#)
      ) {
        try await client.fetch(request)
      }
    }

    private struct FixedTransport: TwitchHTTPTransport {
      var statusCode: Int
      var body: Data

      func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let response = HTTPURLResponse(
          url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        return (body, response)
      }
    }

    static func track(
      width: Int, height: Int, frameRate: Int, kbps: Int, canvas: Int,
      profile: String = "high"
    ) -> [String: Any] {
      [
        "type": "com.apple.videotoolbox.videoencoder.ave.avc", "width": width,
        "height": height, "canvas_index": canvas,
        "framerate": ["numerator": frameRate, "denominator": 1],
        "settings": [
          "bitrate": kbps, "keyint_sec": 2, "profile": profile, "rate_control": "CBR",
          "bf": 0,
        ] as [String: Any],
      ]
    }

    static func response(
      encoders: [[String: Any]]? = nil,
      status: [String: Any]? = ["result": "success", "html_en_us": ""]
    ) throws -> TwitchClientConfigurationResponse {
      var object: [String: Any] = [
        "meta": ["config_id": "config-1"],
        "ingest_endpoints": [
          [
            "protocol": "RTMPS",
            "url_template": "rtmps://ingest.example.net:443/app/{stream_key}",
            "authentication": "live_123_abc",
          ]
        ],
        "encoder_configurations": encoders ?? [
          track(width: 1920, height: 1080, frameRate: 60, kbps: 7500, canvas: 0),
          track(width: 1280, height: 720, frameRate: 60, kbps: 3500, canvas: 0),
          track(width: 640, height: 360, frameRate: 30, kbps: 500, canvas: 0, profile: "main"),
          track(width: 1080, height: 1920, frameRate: 60, kbps: 5000, canvas: 1),
          track(width: 360, height: 640, frameRate: 30, kbps: 500, canvas: 1, profile: "main"),
        ],
        "audio_configurations": [
          "live": [
            ["codec": "ffmpeg_aac", "track_id": 0, "channels": 2, "settings": ["bitrate": 160]]
          ]
        ],
      ]
      if let status { object["status"] = status }
      let data = try JSONSerialization.data(withJSONObject: object)
      return try JSONDecoder().decode(TwitchClientConfigurationResponse.self, from: data)
    }
  }
}

extension Dictionary where Key == String, Value == Any {
  fileprivate var settings: [String: Any] {
    get { self["settings"] as? [String: Any] ?? [:] }
    set { self["settings"] = newValue }
  }
}
