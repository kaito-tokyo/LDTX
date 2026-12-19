// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXDeviceRegistry
import LDTXProgramRuntime
@testable import LDTXWorkspaceAppletController
@testable import LDTXWorkspaceAppletUI
import SwiftUI

@MainActor
final class WorkspaceTestWindow: NSWindow {
  let document: WorkspaceDocument
  let contentPane: WorkspaceContentPane
  let workspaceDocument: (any WorkspaceDocumentContext)?
  private let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  private var inferenceTask: Task<Void, Never>?

  init(
    document: WorkspaceDocument, appletData: WorkspaceAppletData,
    deviceRegistry: DeviceRegistryService, peakMeter: ProgramAudioPeakMeter,
    pairedPreview: ProgramCanvasPairedPreview,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?,
    documentContext: (any WorkspaceDocumentContext)? = nil
  ) {
    self.document = document
    self.runtimeActions = runtimeActions
    workspaceDocument = documentContext
    contentPane = WorkspaceContentPane(
      document: document, appletData: appletData, peakMeter: peakMeter,
      reportError: { document.operationErrors.append($0 as NSError) },
      pairedPreview: pairedPreview, runtimeActions: runtimeActions)
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 1062, height: 700),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    pairedPreview.attachWindow = { [weak document] _ in
      guard let document else { return nil }
      return WorkspaceDocumentActions(document: document)
    }
    let root = WorkspaceLayout(
      document: document,
      sidebar: WorkspaceSidebar(
        document: document, deviceRegistry: deviceRegistry,
        appletData: appletData, documentContext: documentContext, runtimeActions: runtimeActions),
      content: contentPane.workspaceProgramSwitcherBar(
        document: document, appletData: appletData, runtimeActions: runtimeActions),
      inspector: WorkspaceInspectorContainer(
        deviceRegistry: deviceRegistry, document: document, appletData: appletData,
        documentContext: documentContext,
        runtimeWorkspace: { [weak documentContext] in documentContext?.workspaceSnapshot },
        runtimeActions: runtimeActions, runInference: { [weak self] in self?.runInference() })
    )
    .toolbar {
      WorkspaceToolbar(document: document, runtimeActions: runtimeActions)
    }
    .workspaceErrorAlert(document: document)
    .workspaceLauncherEditor(document: document)
    let host = NSHostingController(rootView: root)
    host.sizingOptions = []
    host.sceneBridgingOptions = [.toolbars]
    contentViewController = host
    setContentSize(NSSize(width: 1062, height: 700))
  }

  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    item.menuFormRepresentation?.isEnabled ?? false
  }
  func runInference() {
    guard !document.isClosed, inferenceTask == nil, let actions = runtimeActions() else {
      return
    }
    inferenceTask = Task { [self] in
      defer { inferenceTask = nil }
      await actions.inferSelectedVision(
        document: document, documentContext: workspaceDocument,
        runtimeWorkspace: { [weak self] in self?.workspaceDocument?.workspaceSnapshot })
    }
  }
  func toggleOutput() {
    Task {
      await runtimeActions()?.toggleOutput(document: document, documentContext: workspaceDocument)
    }
  }
  func stopOutput() {
    guard !document.isClosed, document.recordingState.canStop else { return }
    Task { await runtimeActions()?.stopOutput() }
  }
  override func close() {
    document.isClosed = true
    document.operationErrors.removeAll()
    super.close()
  }
}

// swift-format-ignore: AvoidRetroactiveConformances
extension NSDocument: @retroactive WorkspaceDocumentContext {}
