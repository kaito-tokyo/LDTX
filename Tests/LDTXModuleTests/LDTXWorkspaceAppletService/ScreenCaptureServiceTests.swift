// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
@testable import LDTXWorkspaceAppletService
import Synchronization
import Testing

@Suite(.tags(.medium))
struct ScreenCaptureServiceIntegrationTestSuite {
  @Test("LUB-1046: Saves identical images globally and inside recording")
  func savesIdenticalImagesGloballyAndInsideRecording() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let global = root.appendingPathComponent("Pictures")
    let recording = root.appendingPathComponent("Recording.ldtxrecord/Screenshots")
    var buffer: CVPixelBuffer?
    expectEqual(
      CVPixelBufferCreate(
        kCFAllocatorDefault, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
    let pixelBuffer = try require(buffer)
    let service = ScreenCaptureService()
    let result = try service.captureSet(
      sources: [.init(name: "Landscape", pixelBuffer: pixelBuffer, programCanvas: .landscape)],
      capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [global, recording])
    expectEqual(result.outputURLs.count, 2)
    expectTrue(result.screenshots.allSatisfy { $0.programCanvas == .landscape })
    let first = try require(result.outputURLs.first)
    let second = try require(result.outputURLs.last)
    try expectEqual(Data(contentsOf: first), Data(contentsOf: second))
    let standalone = try service.captureSet(
      sources: [.init(name: "Landscape", pixelBuffer: pixelBuffer)],
      capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [global])
    expectEqual(standalone.outputURLs.count, 1)
    expectTrue(standalone.screenshots.first?.programCanvas == nil)
    expectTrue(!result.outputURLs.contains(try #require(standalone.outputURLs.first)))
    #expect(throws: (any Error).self) {
      try service.captureSet(sources: [], capturedAt: Date(), outputDirectories: [global])
    }
  }
}

@MainActor
@Suite(.tags(.medium)) struct ScreenCaptureBackgroundIntegrationTestSuite {
  @Test("LUB-1046: Snapshot survives source mutation and writes in order", .timeLimit(.minutes(1)))
  func snapshotSurvivesSourceMutationAndWritesInOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = DispatchQueue(label: "test.screenshot-background")
    let fileManager = CaptureThreadFileManager()
    let service = ScreenCaptureService(fileManager: fileManager, captureQueue: queue)
    var buffer: CVPixelBuffer?
    expectEqual(
      CVPixelBufferCreate(
        kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
        [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer), kCVReturnSuccess)
    let original = try require(buffer)
    CVPixelBufferLockBaseAddress(original, [])
    memset(
      CVPixelBufferGetBaseAddress(original), 0,
      CVPixelBufferGetBytesPerRow(original) * CVPixelBufferGetHeight(original))
    CVPixelBufferUnlockBaseAddress(original, [])
    let snapshot = try service.snapshot(
      pixelBuffer: original, name: "Landscape", programCanvas: .landscape)
    CVPixelBufferLockBaseAddress(original, [])
    memset(
      CVPixelBufferGetBaseAddress(original), 255,
      CVPixelBufferGetBytesPerRow(original) * CVPixelBufferGetHeight(original))
    CVPixelBufferUnlockBaseAddress(original, [])
    CVPixelBufferLockBaseAddress(snapshot.pixelBuffer, .readOnly)
    expectEqual(CVPixelBufferGetBaseAddress(snapshot.pixelBuffer)?.load(as: UInt8.self), 0)
    CVPixelBufferUnlockBaseAddress(snapshot.pixelBuffer, .readOnly)
    // Hold the capture queue until the assertions below run. A timed wait let the queue
    // resume on slow runners before the main actor checked it; the deferred signal
    // releases it on every exit path, and the time limit bounds a hang.
    let release = DispatchSemaphore(value: 0)
    queue.async { release.wait() }
    defer { release.signal() }
    var started = false
    var completed = false
    let first = Task {
      started = true
      let result = try await service.enqueueCapture(
        sources: [snapshot],
        capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [root])
      completed = true
      return result
    }
    while !started { await Task.yield() }
    expectTrue(!completed)
    expectTrue(!FileManager.default.fileExists(atPath: root.path))
    release.signal()
    let one = try await first.value
    expectEqual(fileManager.executedOffMain.withLock { $0 }, true)
    let two = try await service.enqueueCapture(
      sources: [snapshot],
      capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [root])
    expectEqual(one.screenshots.first?.programCanvas, .landscape)
    expectEqual(two.outputURLs.first?.lastPathComponent.contains("-2.jpg"), true)
    try expectEqual(
      Data(contentsOf: #require(one.outputURLs.first)),
      Data(contentsOf: #require(two.outputURLs.first)))
  }

  @Test("LUB-1046: Workspaces sharing destination keep distinct captures")
  func workspacesSharingDestinationKeepDistinctCaptures() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let firstService = ScreenCaptureService()
    let secondService = ScreenCaptureService()
    var buffer: CVPixelBuffer?
    expectEqual(
      CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer),
      kCVReturnSuccess)
    let source = try firstService.snapshot(pixelBuffer: require(buffer), name: "Landscape")
    async let first = firstService.enqueueCapture(
      sources: [source],
      capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [root])
    async let second = secondService.enqueueCapture(
      sources: [source],
      capturedAt: Date(timeIntervalSince1970: 0), outputDirectories: [root])
    let results = try await [first, second]
    expectEqual(Set(results.flatMap(\.outputURLs)).count, 2)
    try expectEqual(FileManager.default.contentsOfDirectory(atPath: root.path).count, 2)
  }

  @Test("LUB-1046: Destination failure rolls back global and package", arguments: [false, true])
  func destinationFailureRollsBackGlobalAndPackage(packageFails: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let global = root.appendingPathComponent("global")
    let package = root.appendingPathComponent("package")
    let failed = packageFails ? package : global
    let service = ScreenCaptureService(
      fileManager: ReplacedDestinationFileManager(destination: failed))
    var buffer: CVPixelBuffer?
    expectEqual(
      CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer),
      kCVReturnSuccess)
    let source = try service.snapshot(pixelBuffer: require(buffer), name: "Landscape")
    do {
      _ = try await service.enqueueCapture(
        sources: [source], capturedAt: Date(),
        outputDirectories: [global, package])
      Issue.record("Either destination failure must fail the whole capture")
    } catch {
      let unaffected = packageFails ? global : package
      try expectTrue(FileManager.default.contentsOfDirectory(atPath: unaffected.path).isEmpty)
      try expectTrue(Data(contentsOf: failed).isEmpty)
    }
  }

  @Test("LUB-1046: Background write failure rolls back entire set")
  func backgroundWriteFailureRollsBackEntireSet() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let service = ScreenCaptureService()
    var buffer: CVPixelBuffer?
    expectEqual(
      CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer),
      kCVReturnSuccess)
    let source = try service.snapshot(pixelBuffer: require(buffer), name: "Landscape")
    // NAME_MAX is exceeded only at write time, after the first image was written.
    do {
      _ = try await service.enqueueCapture(
        sources: [
          source,
          .init(name: String(repeating: "x", count: 300), pixelBuffer: source.pixelBuffer),
        ],
        capturedAt: Date(), outputDirectories: [root])
      Issue.record("Expected an invalid filename failure")
    } catch {
      try expectTrue(FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
  }
}

private final class CaptureThreadFileManager: FileManager, @unchecked Sendable {
  let executedOffMain = Mutex<Bool?>(nil)

  override func createDirectory(
    at url: URL, withIntermediateDirectories createIntermediates: Bool,
    attributes: [FileAttributeKey: Any]? = nil
  ) throws {
    executedOffMain.withLock { $0 = !Thread.isMainThread }
    try super.createDirectory(
      at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
  }
}

/// Simulates a destination being replaced between directory preparation and writing.
private final class ReplacedDestinationFileManager: FileManager, @unchecked Sendable {
  let destination: URL
  init(destination: URL) {
    self.destination = destination
    super.init()
  }

  override func createDirectory(
    at url: URL, withIntermediateDirectories createIntermediates: Bool,
    attributes: [FileAttributeKey: Any]? = nil
  ) throws {
    if url == destination {
      try super.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: url)
    } else {
      try super.createDirectory(
        at: url, withIntermediateDirectories: createIntermediates, attributes: attributes)
    }
  }
}
