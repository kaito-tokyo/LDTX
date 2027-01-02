// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletUI
import SwiftUI

public struct WorkspaceDocumentContent: View {
  @State private var connection: WorkspaceDocumentConnection?
  let document: WorkspaceDocument
  @Environment(\.workspaceAppletDelegate) private var appletDelegate

  public init(document: WorkspaceDocument) {
    self.document = document
  }

  public var body: some View {
    ZStack {
      if let connection { workspace(connection.runtimeCoordinator) }
    }
    .frame(minWidth: WorkspaceDocument.minimumContentWidth, minHeight: 400)
    .focusedSceneValue(\.workspaceUndoDisabled, document.isOutputActive)
    .focusedSceneValue(\.workspaceCoordinator, connection?.runtimeCoordinator)
    .task {
      guard !document.isClosed else { return }
      guard let appletDelegate else {
        preconditionFailure(
          "WorkspaceAppletDelegate must be injected at the application entry point")
      }
      if connection == nil {
        let coordinator = appletDelegate.workspaceCoordinator(for: document)
        connection =
          coordinator.documentConnection
          ?? WorkspaceDocumentConnection(
            document: document, runtimeCoordinator: coordinator)
      }
    }
  }

  func runtimeActions(for runtime: any WorkspaceRuntimeActions) -> () -> (
    any WorkspaceRuntimeActions
  )? {
    { [weak runtime, weak document] in
      guard let document, !document.isClosed else { return nil }
      return runtime
    }
  }

  private func workspace(_ runtime: WorkspaceAppletCoordinator) -> some View {
    let actions = runtimeActions(for: runtime)
    let persistedWorkspace = { [weak runtime] in runtime?.windowRuntime.workspace }
    return WorkspaceLayout(
      document: document,
      sidebar: WorkspaceSidebar(
        document: document, deviceRegistry: runtime.deviceRegistry,
        appletData: runtime.appletData, documentContext: document, runtimeActions: actions),
      content: WorkspaceContentPane(
        document: document, appletData: runtime.appletData, peakMeter: runtime.peakMeter,
        reportError: { [weak runtime] in runtime?.reportError($0) },
        pairedPreview: runtime.pairedPreview, layerMeasurer: runtime.layerMeasurer,
        runtimeActions: actions
      )
      .workspaceProgramSwitcherBar(
        document: document, appletData: runtime.appletData, runtimeActions: actions),
      inspector: WorkspaceInspectorContainer(
        deviceRegistry: runtime.deviceRegistry, document: document,
        appletData: runtime.appletData, documentContext: document,
        variableStore: { [weak runtime] in runtime?.windowRuntime.variableStore },
        runtimeWorkspace: persistedWorkspace, runtimeActions: actions,
        runInference: { [weak runtime] in runtime?.runInference() })
    )
    .environment(\.workspaceReportError, { [weak runtime] in runtime?.reportError($0) })
    // Slider drags and typing in fields become one Undo step each.
    .environment(\.workspaceEditGroup, document)
    .workspaceToolbar(document: document, runtimeActions: actions)
    .workspaceErrorAlert(document: document)
    .workspaceLauncherEditor(document: document)
    .workspaceOutputStartSheet(document: document) { [weak runtime] dialog, proceed in
      Task { await runtime?.resolveOutputDialog(dialog, proceed: proceed) }
    }
  }
}
