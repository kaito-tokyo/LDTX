// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXYouTubeRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct YouTubeRTMPSDestinationUnitTestSuite {
    @Test("LUB-1016: Destination requires secure shape") func destinationRequiresSecureShape()
      throws
    {
      _ = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmp://example.com/live")),
          streamName: "secret")
      }
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com")),
          streamName: "secret")
      }
      #expect(throws: YouTubeRTMPSError.invalidDestination) {
        try YouTubeRTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2/extra")),
          streamName: "secret")
      }
    }

    @Test("LUB-1016: Destination descriptions redact stream names")
    func destinationDescriptionsRedactStreamNames() throws {
      let destination = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      expectEqual(String(describing: destination).contains("secret"), false)
      expectEqual(String(reflecting: destination).contains("secret"), false)
    }

    @Test("LUB-1016: Dual destinations require different stream names")
    func dualDestinationsRequireDifferentStreamNames() throws {
      let primary = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      let backup = try YouTubeRTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://b.rtmps.youtube.com/live2")),
        streamName: "secret")
      #expect(throws: YouTubeRTMPSError.self) {
        try YouTubeDualRTMPSDestinations(landscape: primary, portrait: backup)
      }
    }
  }
}
