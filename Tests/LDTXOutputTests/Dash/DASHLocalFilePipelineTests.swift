// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXAudioKit
import LDTXDash
import LDTXMP4
import Testing

extension OutputTestSuite {
  @Suite
  struct DASHLocalFilePipelineIntegrationTestSuite {
    @Test("LUB-1014: Writes manifest and media segments to directory")
    func writesManifestAndMediaSegmentsToDirectory() async throws {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
          "LDTXDashIntegrationTestSuite-DASH-\(UUID().uuidString)", isDirectory: true)
      defer {
        try? FileManager.default.removeItem(at: directory)
      }

      let pipeline = DASHLocalFilePipeline(
        directory: directory,
        manifestConfiguration: DASHManifestConfiguration(
          availabilityStartTime: Date(timeIntervalSince1970: 1_704_067_200),
          initialization: .embedded(data: Data()),
          representation: .default1080p60
        )
      )

      let initializationEvent = try pipeline.write(
        SegmentedMP4Segment(kind: .initialization, data: Data([0x00, 0x01, 0x02]))
      )
      expectTrue(
        !FileManager.default.fileExists(
          atPath: directory.appendingPathComponent("manifest.mpd").path))
      let mediaEvent = try pipeline.write(
        SegmentedMP4Segment(
          kind: .media(number: 1), data: Data([0x03, 0x04]),
          durationSeconds: 1.25, earliestPresentationTimeSeconds: 0.75)
      )

      let manifestURL = directory.appendingPathComponent("manifest.mpd")
      let initializationURL = directory.appendingPathComponent("init.mp4")
      let mediaURL = directory.appendingPathComponent("media000000001.mp4")
      expectEqual(initializationEvent, .initializationWritten(initializationURL, byteCount: 3))
      expectEqual(mediaEvent, .mediaSegmentWritten(mediaURL, number: 1, byteCount: 2))
      expectTrue(FileManager.default.fileExists(atPath: manifestURL.path))
      try expectEqual(Data(contentsOf: initializationURL), Data([0x00, 0x01, 0x02]))
      try expectEqual(Data(contentsOf: mediaURL), Data([0x03, 0x04]))
      let manifest = try String(contentsOf: manifestURL, encoding: .utf8)
      expectTrue(manifest.contains(#"type="static""#))
      expectTrue(manifest.contains(#"initialization="init.mp4""#))
      expectTrue(manifest.contains(#"mediaPresentationDuration="PT2S""#))
      expectTrue(manifest.contains(#"<S t="750" d="1250"/>"#))
      expectTrue(!manifest.contains(#" duration=""#))
      expectTrue(!manifest.contains("AAEC"))
    }

    @Test("LUB-1014: Rejects media before initialization") func rejectsMediaBeforeInitialization()
      async throws
    {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
          "LDTXDashIntegrationTestSuite-DASH-\(UUID().uuidString)", isDirectory: true)
      defer {
        try? FileManager.default.removeItem(at: directory)
      }
      let pipeline = DASHLocalFilePipeline(
        directory: directory,
        manifestConfiguration: DASHManifestConfiguration(initialization: .embedded(data: Data()))
      )

      do {
        _ = try pipeline.write(
          SegmentedMP4Segment(kind: .media(number: 1), data: Data([0x03, 0x04]))
        )
        Issue.record("Expected media-before-initialization error")
      } catch let error as DASHLocalFilePipelineError {
        expectEqual(error, .mediaSegmentBeforeInitialization(1))
      }
    }

    @Test("LUB-1014: Retries media after manifest write failure")
    func retriesMediaAfterManifestWriteFailure() async throws {
      let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
          "LDTXDashIntegrationTestSuite-DASH-\(UUID().uuidString)", isDirectory: true)
      defer {
        try? FileManager.default.removeItem(at: directory)
      }
      let pipeline = DASHLocalFilePipeline(
        directory: directory,
        manifestConfiguration: DASHManifestConfiguration(initialization: .embedded(data: Data()))
      )
      _ = try pipeline.write(
        SegmentedMP4Segment(kind: .initialization, data: Data([0x00]))
      )

      let manifestURL = directory.appendingPathComponent("manifest.mpd")
      try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: false)
      let media = SegmentedMP4Segment(
        kind: .media(number: 1), data: Data([0x01]),
        durationSeconds: 1, earliestPresentationTimeSeconds: 0.75)
      #expect(throws: (any Error).self) {
        try pipeline.write(media)
      }

      try FileManager.default.removeItem(at: manifestURL)
      let event = try pipeline.write(media)

      expectEqual(
        event,
        .mediaSegmentWritten(
          directory.appendingPathComponent("media000000001.mp4"), number: 1, byteCount: 1))
      expectTrue(FileManager.default.fileExists(atPath: manifestURL.path))
    }
  }
}
