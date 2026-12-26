// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct YouTubeRTMPSStreamKeyConfigurationUnitTestSuite {
    @Test("LUB-1016: Round trips all endpoints with the shared key")
    func roundTripsAllEndpointsWithTheSharedKey() throws {
      let configuration = YouTubeRTMPSStreamKeyConfiguration(
        name: "Example", streamURL: "rtmps://primary.example/live2",
        backupServerURL: "rtmps://backup.example/live2", streamKey: "test-key")
      let restored = try JSONDecoder().decode(
        YouTubeRTMPSStreamKeyConfiguration.self, from: JSONEncoder().encode(configuration))
      expectEqual(restored, configuration)
      try expectEqual(restored.destination().ingestionURL.host, "primary.example")
      try expectEqual(restored.backupDestination()?.ingestionURL.host, "backup.example")
      try expectEqual(restored.destination().streamName, restored.backupDestination()?.streamName)
      expectEqual(String(describing: restored), "YouTubeRTMPSStreamKeyConfiguration(<redacted>)")
      expectEqual(String(reflecting: restored), "YouTubeRTMPSStreamKeyConfiguration(<redacted>)")
    }

    @Test("Accepts plain RTMP servers") func acceptsPlainRTMPServers() throws {
      let configuration = YouTubeRTMPSStreamKeyConfiguration(
        name: "Example", streamURL: "rtmp://ingest.internal:19350/live2",
        backupServerURL: "rtmp://backup.internal/live2", streamKey: "test-key")
      try expectEqual(configuration.destination().usesTLS, false)
      try expectEqual(configuration.backupDestination()?.usesTLS, false)
    }

    @Test("LUB-1016: Accepts primary without backup") func acceptsPrimaryWithoutBackup() throws {
      let configuration = YouTubeRTMPSStreamKeyConfiguration(
        name: "Example", streamURL: "rtmps://primary.example/live2", streamKey: "test-key")
      try expectTrue(configuration.backupDestination() == nil)
    }

    @Test(
      "LUB-1016: Rejects invalid backup even when primary is valid",
      arguments: [
        "rtmp://backup.example/live2/extra", "https://backup.example/live2",
        "rtmps://backup.example:1935/live2", "rtmps://backup.example/",
        "rtmps://user:password@backup.example/live2", "rtmps://backup.example/live2?key=secret",
      ])
    func rejectsInvalidBackupEvenWhenPrimaryIsValid(backup: String) {
      let configuration = YouTubeRTMPSStreamKeyConfiguration(
        name: "Example", streamURL: "rtmps://primary.example/live2",
        backupServerURL: backup, streamKey: "test-key")
      #expect(throws: RTMPSError.invalidDestination) { try configuration.destination() }
    }

    @Test("LUB-1016: Rejects empty name or key") func rejectsEmptyNameOrKey() {
      for (name, key) in [("", "key"), ("Example", "  ")] {
        let configuration = YouTubeRTMPSStreamKeyConfiguration(
          name: name, streamURL: "rtmps://primary.example/live2", streamKey: key)
        #expect(throws: RTMPSError.invalidDestination) { try configuration.destination() }
      }
    }

    @Test("LUB-1016: Rejects same key for both outputs") func rejectsSameKeyForBothOutputs() throws
    {
      let configuration = YouTubeRTMPSStreamKeyConfiguration(
        name: "Example", streamURL: "rtmps://primary.example/live2", streamKey: "test-key")
      #expect(throws: RTMPSError.invalidDestination) {
        try YouTubeDualRTMPSDestinations(
          landscape: configuration.destination(), portrait: configuration.destination())
      }
    }
  }
}
