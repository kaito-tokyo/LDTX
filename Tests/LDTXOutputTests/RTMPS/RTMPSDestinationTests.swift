// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXRTMPS
import Testing

extension OutputTestSuite {
  @Suite
  struct RTMPSDestinationUnitTestSuite {
    @Test("LUB-1016: Destination accepts RTMPS and plain RTMP")
    func destinationAcceptsRTMPSAndPlainRTMP()
      throws
    {
      _ = try RTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      for (address, usesTLS) in [
        ("rtmps://a.rtmps.youtube.com:443/live2", true), ("rtmp://ingest.internal/live2", false),
        ("rtmp://192.168.1.20:19350/live2", false),
      ] {
        let destination = try RTMPSDestination(
          ingestionURL: require(URL(string: address)), streamName: "secret")
        expectEqual(destination.usesTLS, usesTLS)
      }
      for address in [
        "https://example.com/live", "rtmps://example.com:1935/live", "rtmp:///live",
        "rtmp://example.com:0/live", "rtmp://example.com:70000/live", "rtmp://example.com",
      ] {
        #expect(throws: RTMPSError.invalidDestination) {
          try RTMPSDestination(
            ingestionURL: require(URL(string: address)), streamName: "secret")
        }
      }
      #expect(throws: RTMPSError.invalidDestination) {
        try RTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com")),
          streamName: "secret")
      }
      #expect(throws: RTMPSError.invalidDestination) {
        try RTMPSDestination(
          ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2/extra")),
          streamName: "secret")
      }
    }

    @Test("LUB-1016: Destination descriptions redact stream names")
    func destinationDescriptionsRedactStreamNames() throws {
      let destination = try RTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      expectEqual(String(describing: destination).contains("secret"), false)
      expectEqual(String(reflecting: destination).contains("secret"), false)
    }

    @Test("LUB-1016: Dual destinations require different stream names")
    func dualDestinationsRequireDifferentStreamNames() throws {
      let primary = try RTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
        streamName: "secret")
      let backup = try RTMPSDestination(
        ingestionURL: require(URL(string: "rtmps://b.rtmps.youtube.com/live2")),
        streamName: "secret")
      #expect(throws: RTMPSError.self) {
        try YouTubeDualRTMPSDestinations(landscape: primary, portrait: backup)
      }
    }
  }
}
