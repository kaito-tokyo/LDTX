// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct TwitchStreamKeyConfigurationUnitTestSuite {
    @Test("Round trips and resolves the default Twitch ingest server")
    func roundTripsWithDefaultServer() throws {
      let configuration = TwitchStreamKeyConfiguration(name: "Main", streamKey: "live_1_abc")
      let restored = try JSONDecoder().decode(
        TwitchStreamKeyConfiguration.self, from: JSONEncoder().encode(configuration))
      expectEqual(restored, configuration)
      let destination = try restored.destination()
      expectEqual(destination.ingestionURL.host, "ingest.global-contribute.live-video.net")
      expectEqual(destination.ingestionURL.path, "/app")
      expectEqual(destination.streamName, "live_1_abc")
      expectEqual(String(describing: restored), "TwitchStreamKeyConfiguration(<redacted>)")
      expectEqual(String(reflecting: restored), "TwitchStreamKeyConfiguration(<redacted>)")
    }

    @Test("Accepts a manually entered regional RTMPS server")
    func acceptsRegionalServer() throws {
      let configuration = TwitchStreamKeyConfiguration(
        name: "Main", serverURL: "rtmps://tyo05.contribute.live-video.net/app",
        streamKey: "live_1_abc")
      try expectEqual(
        configuration.destination().ingestionURL.host, "tyo05.contribute.live-video.net")
    }

    @Test(
      "Rejects servers outside the RTMPS subset",
      arguments: [
        "rtmp://live.twitch.tv/app", "https://ingest.global-contribute.live-video.net/app",
        "rtmps://ingest.global-contribute.live-video.net:1935/app",
        "rtmps://ingest.global-contribute.live-video.net/",
        "rtmps://user:password@ingest.global-contribute.live-video.net/app",
        "rtmps://ingest.global-contribute.live-video.net/app?key=secret",
      ])
    func rejectsInvalidServer(serverURL: String) {
      let configuration = TwitchStreamKeyConfiguration(
        name: "Main", serverURL: serverURL, streamKey: "live_1_abc")
      #expect(throws: YouTubeRTMPSError.invalidDestination) { try configuration.destination() }
    }

    @Test("Rejects empty name or key") func rejectsEmptyNameOrKey() {
      for (name, key) in [("", "key"), ("Main", "  ")] {
        let configuration = TwitchStreamKeyConfiguration(name: name, streamKey: key)
        #expect(throws: YouTubeRTMPSError.invalidDestination) { try configuration.destination() }
      }
    }
  }
}
