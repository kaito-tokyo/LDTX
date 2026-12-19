// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXEnhancedRTMP
@testable import LDTXYouTubeRTMPS
import Synchronization
import Testing

extension OutputTestSuite {
  @Suite
  struct YouTubeRTMPSPublisherIntegrationTestSuite {
    @Test("LUB-1016: Describes detected media format without destination")
    func describesDetectedMediaFormatWithoutDestination() {
      let event = YouTubeRTMPSPublisherEvent.formatDetected(
        "AVC 1920x1080 fps=60.0 naluLength=4 spsBytes=4 ppsBytes=2; "
          + "AAC sampleRate=48000.0 channels=2 asc=1190")

      expectEqual(
        event.logDescription,
        "format detected: AVC 1920x1080 fps=60.0 naluLength=4 spsBytes=4 ppsBytes=2; "
          + "AAC sampleRate=48000.0 channels=2 asc=1190")
    }

    @Test("LUB-1016: Reports the package's states, events and errors as LDTX values")
    func reportsThePackagesStatesEventsAndErrorsAsLDTXValues() async throws {
      let events = EventLog()
      let publisher = YouTubeRTMPSPublisher(
        transport: RefusingRTMPTransport(), options: .init(reconnectDelays: []),
        eventHandler: { event in events.append(event) })
      await #expect(throws: YouTubeRTMPSError.connectionFailed) {
        try await publisher.connect(
          to: YouTubeRTMPSDestination(
            ingestionURL: require(URL(string: "rtmps://a.rtmps.youtube.com/live2")),
            streamName: "secret"),
          videoFormat: YouTubeRTMPSVideoFormat(
            sequenceParameterSet: Data([0x67, 0x64, 0, 0x2A]), pictureParameterSet: Data([0x68])),
          audioFormat: YouTubeRTMPSAudioFormat(audioSpecificConfig: Data([0x11, 0x90])))
      }
      expectEqual(await publisher.state, .stopped)
      expectEqual(events.values.last, .stopped)
      expectTrue(events.values.contains(.connecting))
      await #expect(throws: YouTubeRTMPSError.invalidTimestamp) {
        try await publisher.appendVideo(
          YouTubeRTMPSVideoSample(
            avccData: Data([1]), presentationTime: .init(milliseconds: -1),
            decodeTime: .init(milliseconds: -1), isKeyFrame: true))
      }
    }

    struct ErrorCase: Sendable, CustomTestStringConvertible {
      var package: RTMPPublisherError
      var ldtx: YouTubeRTMPSError
      var testDescription: String { "\(package)" }

      static let all = [
        ErrorCase(package: .invalidDestination, ldtx: .invalidDestination),
        ErrorCase(package: .invalidVideoFormat, ldtx: .invalidVideoFormat),
        ErrorCase(package: .invalidTimestamp, ldtx: .invalidTimestamp),
        ErrorCase(package: .protocolFailure("publish"), ldtx: .protocolFailure("publish")),
        ErrorCase(package: .connectionFailed, ldtx: .connectionFailed),
        ErrorCase(package: .queueLimitExceeded, ldtx: .queueLimitExceeded),
        ErrorCase(package: .notPublishing, ldtx: .notPublishing),
      ]
    }

    @Test("LUB-1016: Package errors keep their LDTX errors", arguments: ErrorCase.all)
    func packageErrorsKeepTheirLDTXErrors(_ testCase: ErrorCase) {
      expectEqual(YouTubeRTMPSError(testCase.package), testCase.ldtx)
    }

    @Test("LUB-1016: Back off exponentially with jitter")
    func backOffExponentiallyWithJitter() {
      let longest = YouTubeRTMPSPublisherOptions.exponentialBackoffDelays(
        attempts: 8, jitter: { $0.upperBound })
      let shortest = YouTubeRTMPSPublisherOptions.exponentialBackoffDelays(
        attempts: 2, jitter: { $0.lowerBound })
      #expect(longest == [1, 2, 4, 8, 16, 32, 60, 60].map { Duration.seconds($0) })
      #expect(shortest == [.milliseconds(800), .milliseconds(1_600)])
    }

    @Test("LUB-1016: Every platform follows the standard reconnect rule")
    func everyPlatformFollowsTheStandardReconnectRule() {
      let standard = YouTubeRTMPSPublisherOptions.standard
      #expect(standard.reconnectDelays.count == 25)
      #expect(standard.reconnectDelays.allSatisfy { $0 <= .seconds(60) })
      #expect(standard.unpublishesOnFinish)
      #expect(standard.earlyDisconnectWindow == .seconds(10))
    }
  }
}

private final class EventLog: Sendable {
  private let storage = Mutex<[YouTubeRTMPSPublisherEvent]>([])
  var values: [YouTubeRTMPSPublisherEvent] { storage.withLock { $0 } }
  func append(_ event: YouTubeRTMPSPublisherEvent) { storage.withLock { $0.append(event) } }
}

private struct RefusingRTMPTransport: RTMPTransport {
  struct Refused: Error {}
  func connect(host _: String, port _: UInt16) async throws { throw Refused() }
  func send(_: Data) async throws { throw Refused() }
  func receive(minimum _: Int, maximum _: Int) async throws -> Data { throw Refused() }
  func close() async {}
}
