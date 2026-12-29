// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LDTXWorkspaceAppletService
import Testing

extension OutputTestSuite {
  @Suite struct VisionResultArchiverIntegrationTestSuite {
    private let date = Date(timeIntervalSince1970: 123)

    private func archive(_ archiver: VisionResultArchiver, at root: URL) throws {
      try archiver.archive(
        internalID: 41, output: "private OCR text",
        timelineMilliseconds: 99, packageDirectory: root)
    }

    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      return root
    }

    @Test(
      "LUB-1070: Operation failure rolls back and preserves cause",
      arguments: VisionResultArchiver.Operation.allCases)
    func operationFailureRollsBackAndPreservesCause(operation: VisionResultArchiver.Operation)
      throws
    {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let cause = NSError(domain: NSPOSIXErrorDomain, code: 28)
      let archiver = VisionResultArchiver(
        currentDate: { date },
        beforeOperation: {
          if $0 == operation { throw cause }
        })
      do {
        try archive(archiver, at: root)
        Issue.record("Expected injected failure")
      } catch {
        let error = error as NSError
        expectTrue((error.userInfo[NSUnderlyingErrorKey] as? NSError) === cause)
        expectEqual(error.userInfo["VisionArchiveOperation"] as? String, operation.rawValue)
        expectEqual(error.userInfo["VisionArchiveResult"] as? String, "vision-41-123000")
        expectEqual(error.userInfo[NSURLErrorKey] as? URL, root)
        expectEqual((error.userInfo["VisionArchiveCleanupErrors"] as? [NSError])?.isEmpty, true)
        expectTrue(!error.localizedDescription.contains(root.path))
        expectTrue(!error.localizedDescription.contains("private OCR text"))
      }
      let directory = root.appendingPathComponent("Visions")
      if FileManager.default.fileExists(atPath: directory.path) {
        try expectTrue(FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
      }
    }

    @Test("LUB-1070: Collision preserves existing output")
    func collisionPreservesExistingOutput() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let directory = root.appendingPathComponent("Visions")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      let existing = directory.appendingPathComponent("vision-41-123000.json")
      let sentinel = Data("existing output".utf8)
      try sentinel.write(to: existing)
      #expect(throws: (any Error).self) {
        try archive(VisionResultArchiver(currentDate: { date }), at: root)
      }
      try expectEqual(Data(contentsOf: existing), sentinel)
      try expectEqual(
        FileManager.default.contentsOfDirectory(atPath: directory.path),
        [
          existing.lastPathComponent
        ])
    }

    @Test("LUB-1070: Partial metadata write is removed")
    func partialMetadataWriteIsRemoved() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let cause = NSError(domain: NSPOSIXErrorDomain, code: 28)
      let archiver = VisionResultArchiver(
        currentDate: { date },
        writeMetadata: { _, url in
          try Data("partial JSON".utf8).write(to: url)
          throw cause
        })
      do {
        try archiver.archive(
          internalID: 41, output: "private OCR text",
          timelineMilliseconds: 99, packageDirectory: root)
        Issue.record("Expected partial metadata write failure")
      } catch {
        expectTrue(((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError) === cause)
      }
      try expectTrue(
        FileManager.default.contentsOfDirectory(
          atPath: root.appendingPathComponent("Visions").path
        ).isEmpty)
    }

    @Test("LUB-1070: Cleanup failure does not replace write failure")
    func cleanupFailureDoesNotReplaceWriteFailure() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let manager = ArchiveCleanupFailingFileManager()
      let cause = NSError(domain: NSPOSIXErrorDomain, code: 28)
      let archiver = VisionResultArchiver(
        fileManager: manager, currentDate: { date },
        beforeOperation: {
          if $0 == .metadataPublication { throw cause }
        })
      do {
        try archive(archiver, at: root)
        Issue.record("Expected injected failure")
      } catch {
        let error = error as NSError
        expectTrue((error.userInfo[NSUnderlyingErrorKey] as? NSError) === cause)
        let secondary = try require(error.userInfo["VisionArchiveCleanupErrors"] as? [NSError])
        expectEqual(secondary.count, 1)
        expectTrue(secondary.allSatisfy { $0 === manager.failure })
      }
    }

    @Test("LUB-1070: Success writes only JSON")
    func successWritesOnlyJSON() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      try archive(VisionResultArchiver(currentDate: { date }), at: root)
      let directory = root.appendingPathComponent("Visions")
      try expectEqual(
        FileManager.default.contentsOfDirectory(atPath: directory.path), ["vision-41-123000.json"])
      let metadata =
        try JSONSerialization.jsonObject(
          with: Data(contentsOf: directory.appendingPathComponent("vision-41-123000.json")))
        as? [String: String]
      expectEqual(
        metadata,
        [
          "visionID": "41", "output": "private OCR text", "recordingTimelineMilliseconds": "99",
        ])
    }

    @Test("LUB-1070: Existing JPEG is left untouched")
    func preservesLegacyImage() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let directory = root.appendingPathComponent("Visions")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      let image = directory.appendingPathComponent("vision-41-123000.jpg")
      let original = Data("existing image".utf8)
      try original.write(to: image)
      try archive(VisionResultArchiver(currentDate: { date }), at: root)
      try expectEqual(Data(contentsOf: image), original)
    }
  }
}

private final class ArchiveCleanupFailingFileManager: FileManager, @unchecked Sendable {
  let failure = NSError(domain: NSPOSIXErrorDomain, code: 13)
  override func removeItem(at URL: URL) throws { throw failure }
}
