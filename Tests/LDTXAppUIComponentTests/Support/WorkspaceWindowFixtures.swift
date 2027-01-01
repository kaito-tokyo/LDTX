// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXDeviceRegistry
import LDTXProgramRuntime
import LDTXTaskQueue
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import MetalKit
import Observation
import SwiftUI
import Testing

// SwiftUI may draw a control without a corresponding NSView. Inspect the actual
// elements and use only object-valued accessibility getters.
@MainActor
func workspaceAXObject(_ object: NSObject, _ name: String) -> Any? {
  let selector = NSSelectorFromString(name)
  guard object.responds(to: selector) else { return nil }
  return object.perform(selector)?.takeUnretainedValue()
}

@MainActor
func workspaceAXElements(in root: NSObject, role: NSAccessibility.Role) -> [NSObject] {
  var visited = Set<ObjectIdentifier>()
  var elements: [NSObject] = []
  func visit(_ object: NSObject) {
    guard visited.insert(ObjectIdentifier(object)).inserted else { return }
    if (workspaceAXObject(object, "accessibilityRole") as? String) == role.rawValue {
      elements.append(object)
    }
    let children = (workspaceAXObject(object, "accessibilityChildren") as? [NSObject]) ?? []
    children.forEach(visit)
  }
  visit(root)
  return elements
}

@MainActor
func drainWorkspaceTestTasks() async {
  // The action creates a main-actor task; yield until it has run.
  for _ in 0..<10 { await Task.yield() }
}

@MainActor
func settleWorkspaceToolbar(_ window: NSWindow) async {
  // SwiftUI creates accessibility nodes lazily, even in hostless component tests.
  NSApp.accessibilitySetValue(
    true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
  window.contentView?.layoutSubtreeIfNeeded()
  try? await Task.sleep(for: .milliseconds(100))
}

@MainActor
func performWorkspaceToolbarAction(_ item: NSToolbarItem) throws {
  let menuItem = try require(item.menuFormRepresentation)
  guard menuItem.isEnabled else { return }
  let action = try require(menuItem.action)
  expectTrue(NSApp.sendAction(action, to: menuItem.target, from: menuItem))
}

@MainActor
func makeWorkspaceTestWindow(
  document: WorkspaceDocument? = nil,
  dispatcher: (any WorkspaceRuntimeActions)? = nil,
  reportError: @escaping (Error) -> Void = { _ in },
  appletData: WorkspaceAppletData? = nil,
  url: URL? = nil,
  documentContext: (any WorkspaceDocumentContext)? = nil,
  externalID: String = UUID().uuidString.lowercased()
) -> WorkspaceTestWindow {
  let state = document ?? WorkspaceDocument()
  state.editWorkspace(undoManager: nil) { workspace in
    workspace.definitionExternalID = externalID
  }
  let data = appletData ?? WorkspaceAppletData()
  let renderer = ProgramPairPreviewRenderer(
    landscapeRuntime: ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()),
    portraitRuntime: ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()),
    landscapeSize: CGSize(width: 16, height: 9), portraitSize: CGSize(width: 9, height: 16),
    prefersColor: true)
  let preview = ProgramCanvasPairedPreview(
    metalView: MTKView(frame: .zero, device: renderer.device), delegate: renderer,
    onSelectLandscape: { [weak state] in state?.selectedAudioMix = .landscape },
    onSelectPortrait: { [weak state] in state?.selectedAudioMix = .portrait })
  let context =
    documentContext
    ?? WorkspaceTestDocumentContext(
      fileURL: url ?? URL(fileURLWithPath: "/tmp/Toolbar-\(UUID()).ldtxworkspace"))
  if let dispatcher = dispatcher as? ToolbarDispatcher {
    dispatcher.document = state
    dispatcher.documentContext = context
  }
  return WorkspaceTestWindow(
    document: state, appletData: data, deviceRegistry: DeviceRegistryService(),
    peakMeter: .init(), pairedPreview: preview, runtimeActions: { dispatcher },
    documentContext: context)
}

@MainActor
private final class WorkspaceTestDocumentContext: WorkspaceDocumentContext {
  let fileURL: URL?
  init(fileURL: URL?) { self.fileURL = fileURL }
}

@MainActor
@Observable
final class ToolbarDispatcher: WorkspaceRuntimeActions {
  func readVisionModelInformation(at url: URL) async throws -> WorkspaceVisionModelInformation {
    throw CancellationError()
  }
  func canRunOCR(visionInternalID: Int64) -> Bool { false }
  func runOCR(visionInternalID: Int64) {}

  weak var document: WorkspaceDocument?
  var documentContext: (any WorkspaceDocumentContext)?
  func actionState(_ action: WorkspaceAction) -> WorkspaceActionState {
    guard let document else { return .init(isEnabled: false) }
    return WorkspaceOutputControls(
      document: document, hasSavedURL: documentContext?.fileURL != nil
    ).state(for: action, hasRecording: latestRecordingBundleURL != nil)
  }
  func perform(_ action: WorkspaceAction) async -> [WorkspaceScreenshot]? {
    guard actionState(action).isEnabled else { return nil }
    switch action {
    case .stopOutput: await stopOutput()
    case .startPauseOutput:
      if let document {
        await toggleOutput(document: document, documentContext: documentContext)
      }
    case .captureScreenshots: return try? await captureScreenshots()
    case .showRecordingInFinder: actions.append("showRecordingInFinder")
    }
    return nil
  }
  var latestRecordingBundleURL: URL?
  var classificationHandler: (() async throws -> String)?
  func classify(
    vision: Ldtx_Workspace_V4_LdtxSceneDetectorVision, modelURL: URL
  ) async throws -> String {
    if let classificationHandler { return try await classificationHandler() }
    return "Test classification"
  }

  var failScreenshot = false
  var screenshotFiles: [WorkspaceScreenshot] = []
  var actions: [String] = []
  var startError: (any Error)?
  func startOutput(requestedSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4) async throws {
    actions.append("start")
    if let startError { throw startError }
  }
  func pauseOutput() async { actions.append("pause") }
  func openLauncherEntry(_ entry: WorkspaceLauncherEntry) { actions.append("open:\(entry.name)") }
  func stopOutput() async { actions.append("stop") }
  func updateDeviceAssignments(availableCameraIDs: Set<String>) throws -> Task<
    WorkspaceCommandOutcome, Never
  > { Task { .succeeded } }
  func synchronizeAudioMonitor() {}
  func updateAudioMonitorValues() {}
  func synchronizeCaptureInputs(
    availableCameraIDs: Set<String>, completionHandler: @escaping @Sendable (Set<String>) -> Void
  ) { completionHandler([]) }
  func removeProgram(internalID: Int64, undoManager: UndoManager?) throws {}
  func selectProgram(internalID: Int64) throws -> Task<WorkspaceCommandOutcome, Never> {
    Task { .succeeded }
  }
  func updateProgramRuntimes() {}
  func updateMixPreferences() {}
  func captureScreenshots() async throws -> [WorkspaceScreenshot] {
    actions.append("screenshot")
    if failScreenshot { throw CocoaError(.fileWriteUnknown) }
    return screenshotFiles
  }
  func openScreenshotsDirectory() { actions.append("screenshotsFolder") }
  var screenStatuses: [Int64: WorkspaceScreenCaptureStatus] = [:]
  @ObservationIgnored private(set) var lastScreenStatusRead: WorkspaceScreenCaptureStatus?
  func screenCaptureStatus(_ id: Int64) -> WorkspaceScreenCaptureStatus? {
    let status = screenStatuses[id]
    lastScreenStatusRead = status
    return status
  }
  var webWidgetStatuses: [Int64: WorkspaceWebWidgetStatus] = [:]
  func webWidgetStatus(internalID: Int64) -> WorkspaceWebWidgetStatus? {
    webWidgetStatuses[internalID]
  }
  func reloadWebWidget(internalID: Int64) { actions.append("reloadWebWidget:\(internalID)") }
  var hasWebWidgets: Bool { !webWidgetStatuses.isEmpty }
  func reloadAllWebWidgets() { actions.append("reloadAllWebWidgets") }
}

@MainActor
extension WorkspaceContentPane {
  var testPairedPreview: ProgramCanvasPairedPreview { pairedPreview }
}
