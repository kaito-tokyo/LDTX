// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite struct RecordingDASHManifestIntegrationTestSuite {
  @Test("LUB-1003: Period offset and missing representation")
  func periodOffsetAndMissingRepresentation() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try """
    <MPD><Period start="PT1.5S"><AdaptationSet><Representation>
    <SegmentList timescale="1000" presentationTimeOffset="2000">
    <Initialization sourceURL="video%20track.mp4"/>
    <SegmentTimeline><S t="2250" d="1000"/></SegmentTimeline>
    </SegmentList></Representation></AdaptationSet></Period></MPD>
    """.write(to: url, atomically: true, encoding: .utf8)
    let timeline = try RecordingDASHManifestTimeline(contentsOf: url)
    expectEqual(timeline.presentationStart(for: "video track.mp4"), 1_750_000_000)
    expectTrue(timeline.presentationStart(for: "missing.mp4") == nil)
    expectTrue(timeline.audioPresentationStart(for: "video track.mp4") == nil)
  }

  @Test(
    "LUB-1003: Preserves large timestamp differences",
    arguments: [
      (Int64(9_007_199_254_740_993), Int64(9_007_199_254_740_992), Int64(1), Int64(1_000_000_000)),
      (Int64.max, Int64.min, Int64.max, Int64(2_000_000_000)),
      (Int64.min, Int64.max, Int64.max, Int64(-2_000_000_000)),
    ])
  func preservesLargeTimestampDifferences(
    firstTime: Int64, offset: Int64, timescale: Int64, expectedNanoseconds: Int64
  ) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try """
    <MPD><Period><AdaptationSet><Representation>
    <SegmentList timescale="\(timescale)" presentationTimeOffset="\(offset)">
    <Initialization sourceURL="video.mp4"/>
    <SegmentTimeline><S t="\(firstTime)" d="1"/></SegmentTimeline>
    </SegmentList></Representation></AdaptationSet></Period></MPD>
    """.write(to: url, atomically: true, encoding: .utf8)
    let timeline = try RecordingDASHManifestTimeline(contentsOf: url)
    expectEqual(timeline.presentationStart(for: "video.mp4"), expectedNanoseconds)
  }

  @Test("LUB-1003: Rejects malformed xml") func rejectsMalformedXML() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try "<MPD><Period>".write(to: url, atomically: true, encoding: .utf8)
    #expect(throws: RecordingDASHManifestError.self) {
      try RecordingDASHManifestTimeline(contentsOf: url)
    }
  }
}
