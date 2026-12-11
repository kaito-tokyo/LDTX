// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import AVFoundation
import Foundation
import LDTXRecordPlayerApplet
import Testing

@Suite(.tags(.medium))
struct RecordingMarkerStoreIntegrationTestSuite {
  @Test("LUB-1056: Writes human readable marker note") func writesHumanReadableMarkerNote() throws {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let store = RecordingMarkerStore(recordingDirectoryURL: recordingURL)

    let markerURL = try store.createMarker(
      at: CMTime(value: 3_723_456, timescale: 1_000),
      note: "Switch to the close-up"
    )

    expectEqual(markerURL.lastPathComponent, "01-02-03.456.txt")
    try expectEqual(String(contentsOf: markerURL, encoding: .utf8), "Switch to the close-up\n")
    try expectEqual(
      RecordingMarkerStore.displayTimecode(
        for: CMTime(value: 3_723_456, timescale: 1_000)
      ), "01:02:03.456")
  }

  @Test("LUB-1056: Rejects duplicate marker at same time") func rejectsDuplicateMarkerAtSameTime()
    throws
  {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let store = RecordingMarkerStore(recordingDirectoryURL: recordingURL)
    let time = CMTime(seconds: 12.5, preferredTimescale: 1_000)

    _ = try store.createMarker(at: time, note: "First")
    #expect(throws: RecordingMarkerError.markerAlreadyExists("00-00-12.500.txt")) {
      try store.createMarker(at: time, note: "Second")
    }
  }

  @Test("LUB-1056: Lists markers in playback order") func listsMarkersInPlaybackOrder() throws {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let store = RecordingMarkerStore(recordingDirectoryURL: recordingURL)

    _ = try store.createMarker(
      at: CMTime(seconds: 12.5, preferredTimescale: 1_000),
      note: "Later"
    )
    _ = try store.createMarker(
      at: CMTime(seconds: 3.25, preferredTimescale: 1_000),
      note: "Earlier"
    )

    let markers = try store.markers()

    expectEqual(markers.map(\.timecode), ["00:00:03.250", "00:00:12.500"])
    expectEqual(markers.map(\.note), ["Earlier", "Later"])
  }

  @Test("LUB-1056: Rejects invalid marker values") func rejectsInvalidMarkerValues() throws {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let store = RecordingMarkerStore(recordingDirectoryURL: recordingURL)

    #expect(throws: RecordingMarkerError.invalidTime) {
      try store.createMarker(at: .invalid, note: "Note")
    }
    #expect(throws: RecordingMarkerError.emptyNote) {
      try store.createMarker(at: .zero, note: "  \n")
    }
  }

  @Test("LUB-1056: Deletes marker file") func deletesMarkerFile() throws {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let store = RecordingMarkerStore(recordingDirectoryURL: recordingURL)
    _ = try store.createMarker(at: .zero, note: "Delete me")
    let marker = try require(store.markers().first)

    try store.deleteMarker(marker)

    expectTrue(
      !FileManager.default.fileExists(
        atPath: recordingURL.appendingPathComponent("Markers").appendingPathComponent(
          marker.fileName
        ).path))
    try expectTrue(store.markers().isEmpty)
  }

  @Test("LUB-1056: Rejects unreadable marker files") func rejectsUnreadableMarkerFiles() throws {
    let recordingURL = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: recordingURL) }
    let markersURL = recordingURL.appendingPathComponent("Markers", isDirectory: true)
    try FileManager.default.createDirectory(at: markersURL, withIntermediateDirectories: false)
    try Data([0xFF]).write(to: markersURL.appendingPathComponent("00-00-01.000.txt"))
    try "Overflow\n".write(
      to: markersURL.appendingPathComponent("9223372036854775807-00-00.000.txt"),
      atomically: true,
      encoding: .utf8
    )
    try "Valid\n".write(
      to: markersURL.appendingPathComponent("00-00-02.000.txt"),
      atomically: true,
      encoding: .utf8
    )

    #expect(throws: (any Error).self) {
      _ = try RecordingMarkerStore(recordingDirectoryURL: recordingURL).markers()
    }
  }

  @Test("LUB-1056: Save preserves external markers media and unknown files")
  func savePreservesExternalMarkersMediaAndUnknownFiles() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = RecordingMarkerStore(recordingDirectoryURL: url)
    _ = try store.createMarker(at: .zero, note: "External")
    let unknown = url.appendingPathComponent("Markers/notes.bin")
    try Data([1, 2, 3]).write(to: unknown)
    for name in ["main.mp4", "Info.plist", "manifest.mpd"] {
      try Data([4, 5, 6]).write(to: url.appendingPathComponent(name))
    }
    let loaded = try store.save([marker(5, "New")])
    expectEqual(loaded.map(\.note), ["External", "New"])
    try expectEqual(store.save([]), loaded)
    try expectEqual(Data(contentsOf: unknown), Data([1, 2, 3]))
    for name in ["main.mp4", "Info.plist", "manifest.mpd"] {
      try expectEqual(Data(contentsOf: url.appendingPathComponent(name)), Data([4, 5, 6]))
    }
  }

  @Test("LUB-1056: Save overwrites without comparing external edits and ignores legacy shield")
  func saveOverwritesWithoutComparingExternalEditsAndIgnoresLegacyShield() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = RecordingMarkerStore(recordingDirectoryURL: url)
    _ = try store.createMarker(at: .zero, note: "External")
    try expectEqual(store.save([marker(0, "Edited")]).map(\.note), ["Edited"])
    try Data().write(to: url.appendingPathComponent(".shield.json"))
    try expectEqual(store.save([marker(0, "Allowed")]).map(\.note), ["Allowed"])
    try store.deleteMarker(marker(0, "Allowed"))
    try expectTrue(store.markers().isEmpty)
    expectTrue(
      FileManager.default.fileExists(atPath: url.appendingPathComponent(".shield.json").path))
  }

  @Test("LUB-1056: Partial save can be retried without losing existing files")
  func partialSaveCanBeRetriedWithoutLosingExistingFiles() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = RecordingMarkerStore(recordingDirectoryURL: url)
    _ = try store.createMarker(at: .zero, note: "Old")
    let blocked = url.appendingPathComponent("Markers/00-00-02.000.txt")
    try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
    #expect(throws: (any Error).self) {
      try store.save([marker(1, "Written"), marker(2, "Retry")])
    }
    try expectEqual(store.markers().map(\.note), ["Old", "Written"])
    try FileManager.default.removeItem(at: blocked)
    try expectEqual(
      store.save([marker(1, "Written"), marker(2, "Retry")]).map(\.note),
      ["Old", "Written", "Retry"])
  }

  @Test("LUB-1056: Canonical timestamp uses first existing name and keeps other names")
  func canonicalTimestampUsesFirstExistingNameAndKeepsOtherNames() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let directory = url.appendingPathComponent("Markers")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let names = ["0-00-01.000.TXT", "000-00-01.000.txt"].sorted()
    for name in names { try Data("Old\n".utf8).write(to: directory.appendingPathComponent(name)) }
    let loaded = try RecordingMarkerStore(recordingDirectoryURL: url).save([marker(1, "New")])
    expectEqual(loaded.map(\.fileName), names)
    expectEqual(loaded.map(\.note), ["New", "Old"])
    try expectEqual(
      RecordingMarkerStore(recordingDirectoryURL: url).save(loaded).map(\.note),
      [
        "New", "Old",
      ])
    expectTrue(
      !FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("00-00-01.000.txt").path))
  }

  @Test("LUB-1056: Empty loaded notes can be saved and traversal is rejected")
  func emptyLoadedNotesCanBeSavedAndTraversalIsRejected() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = RecordingMarkerStore(recordingDirectoryURL: url)
    try store.save([marker(0, ""), marker(1, "  ")])
    let loaded = try store.markers()
    try expectEqual(store.save(loaded + [marker(2, "New")]).map(\.note), ["", "  ", "New"])
    let invalid = RecordingMarker(
      time: .zero, timecode: "", note: "Escape", fileName: "../00-00-00.000.txt")
    #expect(throws: RecordingMarkerError.invalidMarkerFile) { try store.save([invalid]) }
    expectTrue(
      !FileManager.default.fileExists(atPath: url.appendingPathComponent("00-00-00.000.txt").path))
  }

  @Test("LUB-1056: Reread failure allows retry and missing deletion is successful")
  func rereadFailureAllowsRetryAndMissingDeletionIsSuccessful() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let store = RecordingMarkerStore(recordingDirectoryURL: url)
    try store.save([marker(0, "Saved")])
    let invalid = url.appendingPathComponent("Markers/00-00-01.000.txt")
    try Data([0xff]).write(to: invalid)
    #expect(throws: (any Error).self) { try store.save([marker(0, "Committed")]) }
    try expectEqual(
      String(
        contentsOf: url.appendingPathComponent("Markers/00-00-00.000.txt"), encoding: .utf8),
      "Committed\n")
    try FileManager.default.removeItem(at: invalid)
    try expectEqual(store.save([marker(0, "Committed")]).map(\.note), ["Committed"])
    try store.deleteMarker(marker(0, "Committed"))
    try store.deleteMarker(marker(0, "Committed"))
    try expectTrue(store.markers().isEmpty)
  }

  @Test("LUB-1056: Save does not overwrite symbolic links") func saveDoesNotOverwriteSymbolicLinks()
    throws
  {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let directory = url.appendingPathComponent("Markers")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let target = url.appendingPathComponent("media.txt")
    try Data("Untouched".utf8).write(to: target)
    let link = directory.appendingPathComponent("00-00-00.000.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    #expect(throws: RecordingMarkerError.invalidMarkerFile) {
      try RecordingMarkerStore(recordingDirectoryURL: url).save([marker(0, "Edited")])
    }
    try expectEqual(Data(contentsOf: target), Data("Untouched".utf8))
    try expectEqual(link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, true)
  }

  @Test("LUB-1056: Save rounds playback time to marker precision")
  func saveRoundsPlaybackTimeToMarkerPrecision() throws {
    let url = try makeRecordingDirectory()
    defer { try? FileManager.default.removeItem(at: url) }
    let time = CMTime(value: 1, timescale: 600)
    let marker = RecordingMarker(
      time: time, timecode: try RecordingMarkerStore.displayTimecode(for: time),
      note: "Frame", fileName: try RecordingMarkerStore.fileName(for: time))
    try expectEqual(
      RecordingMarkerStore(recordingDirectoryURL: url).save([marker]).first?.fileName,
      "00-00-00.002.txt")
  }

  private func marker(_ seconds: Double, _ note: String) throws -> RecordingMarker {
    let time = CMTime(seconds: seconds, preferredTimescale: 1000)
    return RecordingMarker(
      time: time, timecode: try RecordingMarkerStore.displayTimecode(for: time),
      note: note, fileName: try RecordingMarkerStore.fileName(for: time))
  }

  private func makeRecordingDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("ldtxrecord")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
  }
}
