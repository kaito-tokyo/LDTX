// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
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
      #expect(preferences["vod_track_audio"] as? Bool == false)
    }

    @Test("LUB-1076: Ask for a VOD audio track only when requested")
    func askForAVODAudioTrack() throws {
      let request = TwitchClientConfigurationRequest(
        streamKey: "live_123_abc", clientVersion: "1.0", system: Self.system,
        canvases: [Self.landscape], vodTrackAudio: true)
      let body = try #require(
        try JSONSerialization.jsonObject(with: request.httpBody()) as? [String: Any])
      let preferences = try #require(body["preferences"] as? [String: Any])

      #expect(preferences["vod_track_audio"] as? Bool == true)
    }

    @Test("LUB-1076: Plan the VOD audio track Twitch issued, and none when it issued none")
    func planTheVODAudioTrack() throws {
      let vod: [[String: Any]] = [
        ["codec": "ffmpeg_aac", "track_id": 1, "channels": 2, "settings": ["bitrate": 128]]
      ]
      let plan = try TwitchEnhancedBroadcastingPlan(
        response: Self.response(vod: vod), canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2)
      #expect(plan.vodAudioTrack == .init(trackID: 1, bitRate: 128_000))
      #expect(plan.description.contains("VOD audio #1 128 kbps"))

      let withoutVOD = try TwitchEnhancedBroadcastingPlan(
        response: Self.response(vod: []), canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2)
      #expect(withoutVOD.vodAudioTrack == nil)
    }

    struct VODRefusalCase: Sendable, CustomTestStringConvertible {
      var codec: String
      var trackID: Int?
      var channels: Int
      var testDescription: String {
        "\(codec) track \(trackID.map(String.init) ?? "none") \(channels) channels"
      }

      var json: [String: Any] {
        var object: [String: Any] = ["codec": codec, "channels": channels]
        if let trackID { object["track_id"] = trackID }
        return object
      }

      static let all = [
        VODRefusalCase(codec: "opus", trackID: 1, channels: 2),
        VODRefusalCase(codec: "ffmpeg_aac", trackID: 0, channels: 2),
        VODRefusalCase(codec: "ffmpeg_aac", trackID: nil, channels: 2),
        VODRefusalCase(codec: "ffmpeg_aac", trackID: 1, channels: 6),
      ]
    }

    @Test(
      "LUB-1076: Refuse a VOD audio track LDTX cannot send", arguments: VODRefusalCase.all)
    func refuseUnsupportedVODAudio(_ testCase: VODRefusalCase) throws {
      let response = try Self.response(vod: [testCase.json])
      #expect(throws: TwitchEnhancedBroadcastingPlanError.unsupportedAudio) {
        try TwitchEnhancedBroadcastingPlan(
          response: response, canvases: [Self.landscape, Self.portrait],
          keyFrameIntervalSeconds: 2)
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

    @Test("Preserve user stream key query fields when building the Twitch publish name")
    func preservePublishQuery() throws {
      let plan = try TwitchEnhancedBroadcastingPlan(
        response: Self.response(), canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2, streamKeyQuery: "bandwidthtest=true&example=a%20b")
      #expect(
        plan.streamName == "live_123_abc?bandwidthtest=true&example=a%20b&clientConfigId=config-1")
    }

    @Test("Keep repeated fields, escaping and ordering in the registered query")
    func preserveRawPublishQuery() throws {
      let query = "x=a+b&x=%2f%3F&bandwidthtest=true"
      let plan = try TwitchEnhancedBroadcastingPlan(
        response: Self.response(), canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2, streamKeyQuery: query)
      #expect(
        plan.streamName.utf8.elementsEqual("live_123_abc?\(query)&clientConfigId=config-1".utf8))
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

    @Test("LUB-1076.8: Keep the first HTTPS link of Twitch's message")
    func keepStatusLink() throws {
      let html =
        "<p>Heads Up: not optimal. <a href=\"http://example.com/\">Plain</a> "
        + "<a class=\"x\" href='https://help.twitch.tv/s/article/eb?a=1&amp;b=2'>"
        + "Click <b>here</b></a> to review.</p>"
      let response = try Self.response(status: ["result": "warning", "html_en_us": html])
      let plan = try TwitchEnhancedBroadcastingPlan(
        response: response, canvases: [Self.landscape, Self.portrait],
        keyFrameIntervalSeconds: 2)
      #expect(
        plan.statusLink
          == TwitchEnhancedBroadcastingStatusLink(
            text: "Click here", url: URL(string: "https://help.twitch.tv/s/article/eb?a=1&b=2")!))
      #expect(TwitchEnhancedBroadcastingPlan.statusLink("<p>No link.</p>") == nil)
      #expect(TwitchEnhancedBroadcastingPlan.statusLink("<a href=\"https://x.test/\"> </a>") == nil)
    }

    @Test(
      "LUB-1076: Report a rejected request without the stream key",
      arguments: ["live_123_abc", "live_123_abc?bandwidthtest=true"])
    func reportRejectedRequestWithoutStreamKey(_ key: String) async throws {
      let body = Data(#"{"error":"bad key live_123_abc"}"#.utf8)
      let client = TwitchClientConfigurationClient(
        transport: FixedTransport(statusCode: 400, body: body))
      let request = TwitchClientConfigurationRequest(
        streamKey: key, clientVersion: "1.0", system: Self.system,
        canvases: [Self.landscape])

      await #expect(
        throws: TwitchClientConfigurationError.rejected(
          statusCode: 400, message: #"{"error":"bad key <redacted>"}"#)
      ) {
        try await withCheckedThrowingContinuation { continuation in
          client.fetch(request) { continuation.resume(with: $0) }
        }
      }
    }

    @Test("LUB-1076: Describe a key frame with Broadcast Performance Metrics")
    func describeKeyFrameWithBroadcastPerformanceMetrics() throws {
      let complete = Date(timeIntervalSince1970: 1_797_000_000.25)
      let interleave = Date(timeIntervalSince1970: 1_797_000_000.5)
      let data = TwitchBroadcastPerformanceMetrics.seiNALUnits(
        timestamps: [(.frameEncodeRequestComplete, complete)],
        packetInterleaveRequest: interleave,
        session: .init(rendered: 120, output: 300), rendition: .init(input: 60, output: 60))
      let units = try Self.nalUnits(data)

      #expect(units.map { $0.first } == [0x06, 0x06, 0x06])
      #expect(units.allSatisfy { $0[1] == 5 && $0.last == 0x80 })
      let timestamps = Self.unescaped(units[0])
      #expect(
        timestamps.range(of: TwitchBroadcastPerformanceMetrics.timestampsUUID) != nil)
      #expect(timestamps.range(of: Data("2026-12-11T14:40:00.250Z\0".utf8)) != nil)
      #expect(timestamps.range(of: Data(":00.500Z\0".utf8)) != nil)
      // Counters are tagged from 1 and big-endian; 120 rendered frames appear as 01 00 00 00 78.
      let session = Self.unescaped(units[1])
      #expect(session.range(of: TwitchBroadcastPerformanceMetrics.sessionMetricsUUID) != nil)
      #expect(session.range(of: Data([1, 0, 0, 0, 120, 2, 0, 0, 0, 0])) != nil)
      let rendition = Self.unescaped(units[2])
      #expect(rendition.range(of: TwitchBroadcastPerformanceMetrics.renditionMetricsUUID) != nil)
      #expect(rendition.range(of: Data([1, 0, 0, 0, 60, 2, 0, 0, 0, 0, 3, 0, 0, 0, 60])) != nil)
      // Zero bytes followed by a byte up to 3 are escaped in the NAL unit itself.
      #expect(units[2].range(of: Data([0, 0, 0])) == nil)
    }

    @Test("Place BPM after the encoder SEI and before the first IDR slice only for Twitch")
    func preserveEncoderSEI() throws {
      let prefix = Data([0, 0, 0, 2, 6, 0x80])
      let slice = Data([0, 0, 0, 2, 0x65, 0x80])
      let original = prefix + slice + slice
      let metrics = TwitchBroadcastPerformanceMetrics.seiNALUnits(
        timestamps: [], packetInterleaveRequest: .now, session: .init(), rendition: .init())
      let result = TwitchBroadcastPerformanceMetrics.inserting(
        metrics, into: original, nalUnitHeaderLength: 4)
      #expect(result == prefix + metrics + slice + slice)
      #expect(original == prefix + slice + slice)
      #expect(
        TwitchBroadcastPerformanceMetrics.inserting(
          metrics, into: slice, nalUnitHeaderLength: 4) == metrics + slice)
      for invalid in [
        prefix, Data(), Data([0, 0, 0, 0]), Data([0, 0, 0, 3, 5]), slice + Data([0]),
      ] {
        #expect(
          TwitchBroadcastPerformanceMetrics.inserting(
            metrics, into: invalid, nalUnitHeaderLength: 4) == nil)
      }
      #expect(
        TwitchBroadcastPerformanceMetrics.inserting(
          metrics, into: original, nalUnitHeaderLength: 2) == nil)
    }

    @Test("LUB-1076: Report counters since the previous key frame of the same track")
    func reportCountersSincePreviousKeyFrame() throws {
      var tracker = TwitchBroadcastPerformanceMetricsTracker()
      let now = Date(timeIntervalSince1970: 1_797_000_000)
      func rendition(trackID: Int, input: UInt32) throws -> Data {
        let data = tracker.seiNALUnits(
          trackID: trackID, timestamps: [], packetInterleaveRequest: now,
          session: .init(rendered: input), rendition: .init(input: input, output: input))
        return Self.unescaped(try Self.nalUnits(data)[2])
      }
      let first = try rendition(trackID: 0, input: 100)
      let second = try rendition(trackID: 0, input: 220)
      let otherTrack = try rendition(trackID: 1, input: 50)

      #expect(first.range(of: Data([1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 3, 0, 0, 0, 0])) != nil)
      #expect(second.range(of: Data([1, 0, 0, 0, 120, 2, 0, 0, 0, 0, 3, 0, 0, 0, 120])) != nil)
      #expect(otherTrack.range(of: Data([1, 0, 0, 0, 0, 2, 0, 0, 0, 0, 3, 0, 0, 0, 0])) != nil)
    }

    /// Splits 4-byte length-prefixed NAL units.
    static func nalUnits(_ data: Data) throws -> [Data] {
      var units: [Data] = []
      var offset = data.startIndex
      while offset < data.endIndex {
        let length = data[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
        offset += 4
        try #require(offset + length <= data.endIndex)
        units.append(Data(data[offset..<offset + length]))
        offset += length
      }
      return units
    }

    /// Removes emulation prevention bytes.
    static func unescaped(_ nal: Data) -> Data {
      var output = Data()
      var zeros = 0
      for byte in nal {
        if zeros >= 2, byte == 3 {
          zeros = 0
          continue
        }
        output.append(byte)
        zeros = byte == 0 ? zeros + 1 : 0
      }
      return output
    }

    private struct FixedTransport: HTTPSession {
      var statusCode: Int
      var body: Data

      func data(
        for request: URLRequest,
        completionHandler: @escaping @Sendable (Result<(Data, URLResponse), any Error>) -> Void
      ) {
        let response = HTTPURLResponse(
          url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        completionHandler(.success((body, response)))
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
      status: [String: Any]? = ["result": "success", "html_en_us": ""],
      vod: [[String: Any]]? = nil
    ) throws -> TwitchClientConfigurationResponse {
      let data = try responseData(encoders: encoders, status: status, vod: vod)
      return try JSONDecoder().decode(TwitchClientConfigurationResponse.self, from: data)
    }

    static func clientWithLandscapeTrack() throws -> TwitchClientConfigurationClient {
      let data = try responseData(
        encoders: [track(width: 640, height: 360, frameRate: 30, kbps: 500, canvas: 0)],
        status: ["result": "success", "html_en_us": ""], vod: nil)
      return TwitchClientConfigurationClient(transport: FixedTransport(statusCode: 200, body: data))
    }

    private static func responseData(
      encoders: [[String: Any]]?, status: [String: Any]?, vod: [[String: Any]]?
    ) throws -> Data {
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
      if let vod {
        var audio = object["audio_configurations"] as? [String: Any] ?? [:]
        audio["vod"] = vod
        object["audio_configurations"] = audio
      }
      return try JSONSerialization.data(withJSONObject: object)
    }
  }
}

extension Dictionary where Key == String, Value == Any {
  fileprivate var settings: [String: Any] {
    get { self["settings"] as? [String: Any] ?? [:] }
    set { self["settings"] = newValue }
  }
}
