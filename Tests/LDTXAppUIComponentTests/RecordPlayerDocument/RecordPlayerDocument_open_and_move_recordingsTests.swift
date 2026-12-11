// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation
import LDTXCorelibs
@testable import LDTXRecordPlayerApplet
import LDTXRecording
import Testing
import UniformTypeIdentifiers

extension AppUIComponentTestSuite.Shard2 {
  @Suite("URL Document reading", .serialized)
  @MainActor
  struct OpenRecordPlayerDocumentIntegrationTestSuite {
    @Test("LUB-1056: Malformed optional markers allow viewing but block writing")
    func malformedMarkers() async throws {
      let url = try makeRecordingTestPackage()
      defer { try? FileManager.default.removeItem(at: url) }
      let markerURL = try RecordingMarkerStore(recordingDirectoryURL: url).createMarker(
        at: .zero, note: "Original")
      let malformed = Data([0xff, 0xfe])
      try malformed.write(to: markerURL)
      let document = try await openRecordingTestDocument(url)
      expectTrue(document.markers.isEmpty)
      try document.createMarker(note: "Pending", at: CMTime(seconds: 1, preferredTimescale: 1000))
      await #expect(throws: (any Error).self) {
        try await saveRecordingTestDocument(document, to: url)
      }
      try expectEqual(Data(contentsOf: markerURL), malformed)
      expectEqual(document.markers.map(\.note), ["Pending"])
      await #expect(throws: (any Error).self) {
        try await document.apply(snapshot: readRecordingTestSnapshot(url), previous: nil)
      }
      expectEqual(document.markers.map(\.note), ["Pending"])
    }

    @Test("LUB-1056: Playback keeps private error details available to the user")
    func privatePlaybackFailureDetails() async throws {
      let originalURL = try makeRecordingTestPackage()
      let url = originalURL.deletingLastPathComponent()
        .appendingPathComponent("ISSUE220_PRIVATE_RECORDING_患者名-\(UUID().uuidString).ldtxrecord")
      try FileManager.default.moveItem(at: originalURL, to: url)
      defer { try? FileManager.default.removeItem(at: url) }
      let document = try await openRecordingTestDocument(url)
      let detail = "ISSUE220_PRIVATE_ERROR_OCR_患者名 \(url.path)"
      let failure = NSError(
        domain: "ISSUE220_PRIVATE_DOMAIN", code: 220,
        userInfo: [NSLocalizedDescriptionKey: detail])
      document.assetLoader = { _, _ in throw failure }
      let model = document.model
      model.start()
      defer { model.stop() }
      for _ in 0..<100 where model.isLoading {
        try await Task.sleep(for: .milliseconds(10))
      }
      expectTrue(!model.isLoading)
      expectEqual(model.alert?.message, detail)
      expectEqual(model.alert?.closeAfterDismissal, true)
      expectTrue(model.player == nil)
    }

    @Test("LUB-1056: Missing recording metadata is rejected by the reader")
    func invalidPackage() async throws {
      let url = try makeRecordingTestPackage()
      defer { try? FileManager.default.removeItem(at: url) }
      try FileManager.default.removeItem(
        at: url.appendingPathComponent(RecordingPackageInfo.fileName))
      await #expect(throws: (any Error).self) { try await readRecordingTestSnapshot(url) }
    }

    @Test("LUB-1056: Both existing recording type identifiers remain supported")
    func recordingTypes() {
      expectTrue(
        RecordPlayerDocument.readableContentTypes.contains(
          UTType(importedAs: RecordingPackageInfo.typeIdentifier, conformingTo: .package)))
      expectTrue(
        RecordPlayerDocument.readableContentTypes.contains(
          UTType(importedAs: RecordingPackageInfo.legacyTypeIdentifier, conformingTo: .package)))
    }

    @Test("LUB-1056: Reader snapshot updates the URL used by playback after a recording moves")
    func movedRecording() async throws {
      let url = try makeRecordingTestPackage()
      let moved = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("ldtxrecord")
      defer {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: moved)
      }
      let document = try await openRecordingTestDocument(url)
      try FileManager.default.moveItem(at: url, to: moved)
      try await document.apply(snapshot: readRecordingTestSnapshot(moved), previous: nil)
      var loadedURL: URL?
      document.assetLoader = { url, _ in
        loadedURL = url
        return AVMutableComposition()
      }
      document.model.start()
      for _ in 0..<100 where loadedURL == nil { try await Task.sleep(for: .milliseconds(10)) }
      expectEqual(document.fileURL, moved)
      expectEqual(loadedURL, moved)
    }
  }
}
