// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXDeviceRegistry
import LDTXProgramRuntime
@testable import LDTXWorkspaceAppletController
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

@MainActor
final class WorkspaceTestWindow: NSWindow {
  let stateService: WorkspaceDocument
  let contentPane: WorkspaceContentPane
  let workspaceDocument: (any WorkspaceDocumentContext)?
  private let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  private var inferenceTask: Task<Void, Never>?

  init(
    stateService: WorkspaceDocument, appletData: WorkspaceAppletData,
    deviceRegistry: DeviceRegistryService, peakMeter: ProgramAudioPeakMeter,
    pairedPreview: ProgramCanvasPairedPreview,
    runtimeActions: @escaping () -> (any WorkspaceRuntimeActions)?,
    document: (any WorkspaceDocumentContext)? = nil
  ) {
    self.stateService = stateService
    self.runtimeActions = runtimeActions
    workspaceDocument = document
    contentPane = WorkspaceContentPane(
      stateService: stateService, appletData: appletData, peakMeter: peakMeter,
      reportError: { stateService.operationErrors.append($0 as NSError) },
      pairedPreview: pairedPreview, runtimeActions: runtimeActions)
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: 1062, height: 700),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    diagnosticCreator = Test.current?.name ?? "?"
    NSLog("LDTXDIAG create window=%p creator=%@", self, diagnosticCreator)
    pairedPreview.attachWindow = { [weak stateService] _ in
      guard let stateService else { return nil }
      return WorkspaceDocumentActions(stateService: stateService)
    }
    let root = WorkspaceLayout(
      stateService: stateService,
      sidebar: WorkspaceSidebar(
        stateService: stateService, deviceRegistry: deviceRegistry,
        appletData: appletData, document: document, runtimeActions: runtimeActions),
      content: contentPane,
      inspector: WorkspaceInspectorContainer(
        deviceRegistry: deviceRegistry, stateService: stateService, appletData: appletData,
        document: document, runtimeWorkspace: { [weak document] in document?.runtimeWorkspace },
        runtimeActions: runtimeActions, runInference: { [weak self] in self?.runInference() })
    )
    .toolbar {
      WorkspaceToolbar(stateService: stateService, runtimeActions: runtimeActions)
    }
    .workspaceErrorAlert(stateService: stateService)
    let host = NSHostingController(rootView: root)
    host.sizingOptions = []
    host.sceneBridgingOptions = [.toolbars]
    contentViewController = host
    setContentSize(NSSize(width: 1062, height: 700))
  }

  // TEMPORARY CI diagnostics for the split view constraint loop on macOS 27.0.
  private var diagnosticCreator = "?"
  private var diagnosticClosed = false
  private var diagnosticPassesAfterClose = 0

  override func updateConstraintsIfNeeded() {
    if diagnosticClosed || !isVisible {
      diagnosticPassesAfterClose += 1
      if diagnosticPassesAfterClose <= 3 || diagnosticPassesAfterClose % 100 == 0 {
        NSLog(
          "LDTXDIAG constraints-after-close window=%p creator=%@ closed=%d visible=%d passes=%d current=%@ frame=%@",
          self, diagnosticCreator, diagnosticClosed, isVisible, diagnosticPassesAfterClose,
          Test.current?.name ?? "?", NSStringFromRect(frame))
        if let contentView {
          NSLog("LDTXDIAG columns window=%p %@", self, Self.diagnosticColumns(contentView, 0))
        }
      }
    }
    super.updateConstraintsIfNeeded()
  }

  private static func diagnosticColumns(_ view: NSView, _ depth: Int) -> String {
    let mins = view.constraints.filter {
      $0.firstItem === view && $0.secondItem == nil
        && ($0.firstAttribute == .width || $0.firstAttribute == .height)
    }.map {
      "\($0.firstAttribute == .width ? "w" : "h")\($0.relation.rawValue)\(Int($0.constant))"
    }
    let name = String(String(describing: type(of: view)).prefix(48))
    let line =
      mins.isEmpty
      ? "" : "[\(depth) \(name) \(Int(view.frame.width))x\(Int(view.frame.height)) \(mins)]"
    guard depth < 12 else { return line }
    return line + view.subviews.map { diagnosticColumns($0, depth + 1) }.joined()
  }

  override func layoutIfNeeded() {
    if diagnosticClosed {
      NSLog("LDTXDIAG layout-after-close window=%p creator=%@", self, diagnosticCreator)
    }
    super.layoutIfNeeded()
  }

  func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
    item.menuFormRepresentation?.isEnabled ?? false
  }
  func runInference() {
    guard !stateService.isClosed, inferenceTask == nil, let actions = runtimeActions() else {
      return
    }
    inferenceTask = Task { [self] in
      defer { inferenceTask = nil }
      await actions.inferSelectedVision(
        stateService: stateService, document: workspaceDocument,
        runtimeWorkspace: { [weak self] in self?.workspaceDocument?.runtimeWorkspace })
    }
  }
  func toggleOutput() {
    Task {
      await runtimeActions()?.toggleOutput(stateService: stateService, document: workspaceDocument)
    }
  }
  func stopOutput() {
    guard !stateService.isClosed, stateService.recordingState.canStop else { return }
    Task { await runtimeActions()?.stopOutput() }
  }
  override func close() {
    NSLog("LDTXDIAG close window=%p creator=%@ visible=%d", self, diagnosticCreator, isVisible)
    diagnosticClosed = true
    stateService.isClosed = true
    stateService.operationErrors.removeAll()
    super.close()
  }
}

// swift-format-ignore: AvoidRetroactiveConformances
extension NSDocument: @retroactive WorkspaceDocumentContext {}
