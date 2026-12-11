// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXDash
import Testing

extension OutputTestSuite {
  @Suite
  struct DASHManifestUnitTestSuite {
    @Test("LUB-1014: Generates dynamic MPD with embedded initialization")
    func generatesDynamicMPDWithEmbeddedInitialization() throws {
      let date = Date(timeIntervalSince1970: 1_704_067_200)
      let configuration = DASHManifestConfiguration(
        availabilityStartTime: date,
        minimumUpdatePeriodSeconds: 5,
        segmentTimeline: [
          DASHSegmentTimelineEntry(number: 1, startTimeSeconds: 0.2, durationSeconds: 0.2),
          DASHSegmentTimelineEntry(number: 2, startTimeSeconds: 0.4, durationSeconds: 1),
          DASHSegmentTimelineEntry(number: 3, startTimeSeconds: 1.4, durationSeconds: 2.04),
          DASHSegmentTimelineEntry(number: 4, startTimeSeconds: 3.44, durationSeconds: 4.2),
        ],
        initialization: .embedded(data: Data([0x00, 0x01, 0x02]))
      )

      let xml = try DASHManifestGenerator.xml(configuration: configuration)

      expectTrue(xml.contains(#"type="dynamic""#))
      expectTrue(xml.contains(#"minimumUpdatePeriod="PT5S""#))
      expectTrue(!xml.contains(#" duration=""#))
      expectTrue(xml.contains(#"<S t="200" d="200"/>"#))
      expectTrue(xml.contains(#"<S t="1400" d="2040"/>"#))
      expectTrue(xml.contains(#"media="media$Number%09d$.mp4""#))
      expectTrue(xml.contains(#"initialization="data:video/mp4;base64,AAEC""#))
      expectTrue(xml.contains(#"ContentComponent id="1" contentType="video""#))
      expectTrue(xml.contains(#"ContentComponent id="2" contentType="audio""#))
      expectTrue(xml.contains(#"codecs="avc1.64002a,mp4a.40.2""#))
      expectTrue(xml.contains(#"audioSamplingRate="48000""#))
    }

    @Test("LUB-1014: Rejects you tube invalid update period")
    func rejectsYouTubeInvalidUpdatePeriod() {
      let configuration = DASHManifestConfiguration(
        minimumUpdatePeriodSeconds: 61,
        initialization: .embedded(data: Data())
      )

      #expect(throws: DASHManifestError.invalidMinimumUpdatePeriod(61)) {
        try DASHManifestGenerator.xml(configuration: configuration)
      }
    }

    @Test("LUB-1014: Generates static MPD with file initialization")
    func generatesStaticMPDWithFileInitialization() throws {
      let configuration = DASHManifestConfiguration(
        kind: .static,
        mediaPresentationDurationSeconds: 6,
        segmentTimeline: [
          DASHSegmentTimelineEntry(number: 1, startTimeSeconds: 0, durationSeconds: 2),
          DASHSegmentTimelineEntry(number: 2, startTimeSeconds: 2, durationSeconds: 4),
        ],
        initialization: .url("init.mp4")
      )

      let xml = try DASHManifestGenerator.xml(configuration: configuration)

      expectTrue(xml.contains(#"type="static""#))
      expectTrue(xml.contains(#"mediaPresentationDuration="PT6S""#))
      expectTrue(xml.contains(#"initialization="init.mp4""#))
      expectTrue(!xml.contains("availabilityStartTime"))
      expectTrue(!xml.contains("minimumUpdatePeriod"))
    }

    @Test("LUB-1014: Rejects missing reversed and noncontiguous timeline")
    func rejectsMissingReversedAndNoncontiguousTimeline() {
      let missing = DASHManifestConfiguration(
        initialization: .embedded(data: Data()))
      #expect(throws: DASHManifestError.invalidDuration) {
        try DASHManifestGenerator.xml(configuration: missing)
      }

      let reversed = DASHManifestConfiguration(
        segmentTimeline: [
          DASHSegmentTimelineEntry(number: 1, startTimeSeconds: 2, durationSeconds: 1),
          DASHSegmentTimelineEntry(number: 2, startTimeSeconds: 1, durationSeconds: 1),
        ],
        initialization: .embedded(data: Data()))
      #expect(throws: DASHManifestError.invalidDuration) {
        try DASHManifestGenerator.xml(configuration: reversed)
      }

      let skipped = DASHManifestConfiguration(
        segmentTimeline: [
          DASHSegmentTimelineEntry(number: 1, startTimeSeconds: 0, durationSeconds: 1),
          DASHSegmentTimelineEntry(number: 3, startTimeSeconds: 1, durationSeconds: 1),
        ],
        initialization: .embedded(data: Data()))
      #expect(throws: DASHManifestError.invalidDuration) {
        try DASHManifestGenerator.xml(configuration: skipped)
      }
    }
  }
}
