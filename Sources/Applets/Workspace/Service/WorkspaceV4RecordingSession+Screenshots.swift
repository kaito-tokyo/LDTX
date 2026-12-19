// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFAudio
import AVFoundation
import CoreImage
import Foundation
import LDTXBackgroundSegmentation
import LDTXCapture
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXRTMPS
import LDTXRecording
import LDTXTaskQueue
import LDTXTwitchEnhancedBroadcasting
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletStore
import OSLog
import Observation
import Synchronization

extension WorkspaceV4RecordingSession {
  public func captureScreenshots() async throws -> [WorkspaceScreenshot] {
    var sources: [ScreenCaptureSource] = []
    if let frame = windowRuntime.landscapeRuntime?.latestFrame() {
      sources.append(
        ScreenCaptureSource(
          name: "Landscape", pixelBuffer: frame.pixelBuffer, programCanvas: .landscape))
    }
    if let frame = windowRuntime.portraitRuntime?.latestFrame() {
      sources.append(
        ScreenCaptureSource(
          name: "Portrait", pixelBuffer: frame.pixelBuffer, programCanvas: .portrait))
    }
    for wrapper in windowRuntime.definition.videoComponents {
      guard case .vfxSource(let input)? = wrapper.videoComponent,
        let inputID = WorkspaceInternalID.checked(input.internalID, of: "VFX Source"),
        let name = input.displayName,
        case .avCaptureDevice(let cameraID)? = physicalDeviceIDsProvider()[inputID],
        let frame = windowRuntime.captureSessionCoordinator.latestFrame(forCameraID: cameraID)
      else { continue }
      sources.append(ScreenCaptureSource(name: name, pixelBuffer: frame.pixelBuffer))
    }
    return try await captureScreenshots(
      sources: sources, capturedAt: Date(),
      globalDirectory: applicationOutputPreferences.screenshotsDirectory)
  }

  func captureScreenshots(
    sources: [ScreenCaptureSource], capturedAt: Date, globalDirectory: URL
  ) async throws -> [WorkspaceScreenshot] {
    // Bound retained frame copies to one active capture and one waiting capture.
    guard pendingScreenshotCount < 2 else { throw ScreenCaptureError.captureBusy }
    pendingScreenshotCount += 1
    defer { pendingScreenshotCount -= 1 }
    let snapshots = try sources.map { source in
      try screenCaptureService.snapshot(
        pixelBuffer: source.pixelBuffer, name: source.name, programCanvas: source.programCanvas)
    }
    var directories = [globalDirectory]
    var packageScreenshotDirectory: URL?
    // Snapshot and admission share MainActor with pause/stop. Finalization drains
    // accepted copies; later requests see the transition state and save globally.
    if state == .recording, let recordService,
      recordService.hasAcceptedFirstVideo,
      recordService.recordingTimelineMilliseconds() != nil
    {
      let packageDirectory = recordService.packageDirectory.appendingPathComponent(
        "Screenshots", isDirectory: true
      ).standardizedFileURL
      directories.append(packageDirectory)
      packageScreenshotDirectory = packageDirectory
      pendingPackageScreenshotCounts[packageDirectory, default: 0] += 1
    }
    defer {
      if let packageScreenshotDirectory {
        let remaining = (pendingPackageScreenshotCounts[packageScreenshotDirectory] ?? 1) - 1
        if remaining == 0 {
          pendingPackageScreenshotCounts[packageScreenshotDirectory] = nil
          let waiters =
            packageScreenshotDrainWaiters.removeValue(
              forKey: packageScreenshotDirectory) ?? []
          for waiter in waiters { waiter.resume() }
        } else {
          pendingPackageScreenshotCounts[packageScreenshotDirectory] = remaining
        }
      }
    }
    return try await screenCaptureService.enqueueCapture(
      sources: snapshots, capturedAt: capturedAt, outputDirectories: directories
    ).screenshots.filter {
      $0.url.deletingLastPathComponent().standardizedFileURL == globalDirectory.standardizedFileURL
    }
  }

  // The output transition has closed package admission. Only this session's
  // package copies enter this scope; their normal shared-writer FIFO wait remains.
  func drainPackageScreenshots(for service: any SessionRecordServicing) async {
    let packageDirectory = service.packageDirectory.appendingPathComponent(
      "Screenshots", isDirectory: true
    ).standardizedFileURL
    guard pendingPackageScreenshotCounts[packageDirectory, default: 0] > 0 else { return }
    await withCheckedContinuation {
      packageScreenshotDrainWaiters[packageDirectory, default: []].append($0)
    }
  }

  public var screenshotsDirectory: URL? {
    applicationOutputPreferences.screenshotsDirectory
  }
}
