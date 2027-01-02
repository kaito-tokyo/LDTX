// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel

public protocol WorkspaceRuntimeActions: AnyObject {
  @MainActor func canRunOCR(visionInternalID: Int64) -> Bool
  @MainActor func runOCR(visionInternalID: Int64)
  @MainActor func actionState(_ action: WorkspaceAction) -> WorkspaceActionState
  /// Revalidates admission and handles errors. Returns files only for a successful capture.
  @discardableResult @MainActor func perform(_ action: WorkspaceAction) async
    -> [WorkspaceScreenshot]?
  @MainActor var latestRecordingBundleURL: URL? { get }
  @MainActor func classify(
    vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision, modelURL: URL
  ) async throws -> String
  @MainActor func readVisionModelInformation(at url: URL) async throws
    -> WorkspaceVisionModelInformation
  @discardableResult @MainActor func updateDeviceAssignments(availableCameraIDs: Set<String>) throws
    -> Task<WorkspaceCommandOutcome, Never>
  @MainActor func synchronizeAudioMonitor()
  @MainActor func updateAudioMonitorValues()
  @MainActor func synchronizeCaptureInputs(
    availableCameraIDs: Set<String>,
    completionHandler: @escaping @Sendable (Set<String>) -> Void)
  @MainActor func removeProgram(internalID: Int64, undoManager: UndoManager?) throws
  @discardableResult @MainActor func selectProgram(internalID: Int64) throws -> Task<
    WorkspaceCommandOutcome, Never
  >
  @MainActor func updateProgramRuntimes()
  @MainActor func startOutput(requestedSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4)
    async throws
  @MainActor var canCutRecording: Bool { get }
  @MainActor func cutRecording() async
  @MainActor func pauseOutput() async
  @MainActor func stopOutput() async
  @MainActor func updateMixPreferences()
  @MainActor func captureScreenshots() async throws -> [WorkspaceScreenshot]
  @MainActor func openScreenshotsDirectory()
  /// Saved screens whose failures must remain visible while output defers a reload.
  @MainActor var outputScreenInputs: [(id: Int64, name: String?)] { get }
  @MainActor func screenCaptureStatus(_ id: Int64) -> WorkspaceScreenCaptureStatus?
  @MainActor func selectScreenContent(_ id: Int64) -> Bool
  @MainActor func stopScreenCapture(_ id: Int64)
  /// The state of the page of the Web Widget `internalID` as saved, or nil if the saved
  /// Workspace has no such Web Widget. Reading it in a view tracks changes.
  @MainActor func webWidgetStatus(internalID: Int64) -> WorkspaceWebWidgetStatus?
  /// Loads the page of the saved Web Widget `internalID` again. The Workspace is not changed.
  @MainActor func reloadWebWidget(internalID: Int64)
  /// Whether the saved Workspace has a running Web Widget. Reading it in a view tracks changes.
  @MainActor var hasWebWidgets: Bool { get }
  /// Loads the pages of all saved Web Widgets again, clearing whatever they show, such as chat
  /// messages that were deleted at their source. The Workspace is not changed.
  @MainActor func reloadAllWebWidgets()
  /// Opens the URL of a launcher entry in its application, or in the default application when
  /// it names none or that application is not installed. An entry without a URL opens only its
  /// application. The Workspace is not changed.
  @MainActor func openLauncherEntry(_ entry: WorkspaceLauncherEntry)
}

/// The frame selection policy installed by the running capture.
public enum ScreenCaptureQuality: Equatable, Sendable {
  case optimal, scheduled, buffered, bestEffort
}

public struct ScreenCaptureTiming: Equatable, Sendable {
  public let quality: ScreenCaptureQuality
  /// Hertz, with equal bounds for a fixed mode. Nil if the screen is unknown.
  public let refreshRate: ClosedRange<Double>?

  public init(quality: ScreenCaptureQuality, refreshRate: ClosedRange<Double>?) {
    self.quality = quality
    self.refreshRate = refreshRate
  }
}

public struct WorkspaceScreenCaptureStatus: Equatable, Sendable {
  public enum State: Equatable, Sendable {
    case unselected, selecting, starting, capturing, changingContent, unavailable
    case failed(String)
  }
  public let state: State
  /// Pixel extent of the currently published frame, independent of Workspace settings.
  public let resolution: CGSize?
  /// A previous capture can still be unresolved during selection or startup.
  public let captureError: String?
  public let selectionError: String?

  public let timing: ScreenCaptureTiming?

  public init(
    state: State, resolution: CGSize? = nil, captureError: String? = nil,
    selectionError: String? = nil,
    timing: ScreenCaptureTiming? = nil
  ) {
    self.timing = timing
    self.state = state
    self.resolution = resolution
    if case .failed(let message) = state {
      self.captureError = message
    } else {
      self.captureError = captureError
    }
    self.selectionError = selectionError
  }
}

/// What the runtime is doing with a saved Web Widget's page.
public enum WorkspaceWebWidgetStatus: Equatable, Sendable {
  case loading
  case running
  /// Loading failed, or the page stopped answering, `failures` times in a row; the page is
  /// loaded again after a backoff.
  case retrying(failures: Int)
  /// The page could not be started; Reload tries again.
  case failedToStart(message: String)
}

extension WorkspaceRuntimeActions {
  @MainActor public var outputScreenInputs: [(id: Int64, name: String?)] { [] }
  @MainActor public func screenCaptureStatus(_ id: Int64) -> WorkspaceScreenCaptureStatus? { nil }
  @MainActor public func selectScreenContent(_ id: Int64) -> Bool { false }
  @MainActor public func stopScreenCapture(_ id: Int64) {}
  @MainActor public var canCutRecording: Bool { false }
  @MainActor public func cutRecording() async {}
  @MainActor public func webWidgetStatus(internalID: Int64) -> WorkspaceWebWidgetStatus? { nil }
  @MainActor public func reloadWebWidget(internalID: Int64) {}
  @MainActor public var hasWebWidgets: Bool { false }
  @MainActor public func reloadAllWebWidgets() {}
}
