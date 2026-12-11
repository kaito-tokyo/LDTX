// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXDeviceRegistry
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Audio Input Device Inspector switching", .serialized) @MainActor
  struct AudioInputDeviceInspectorSwitchIntegrationTestSuite {
    @Test("Switching Audio Input Devices keeps the Inspector and shows the new device")
    func switchingShowsSelectedDevice() async throws {
      let audio10 = WorkspaceInspectorSelector(kind: .audioInputDevice, internalID: 10)
      let audio20 = WorkspaceInspectorSelector(kind: .audioInputDevice, internalID: 20)
      expectEqual(
        WorkspaceInspectorContainer.identity(of: audio10),
        WorkspaceInspectorContainer.identity(of: audio20))
      let clock10 = WorkspaceInspectorSelector(kind: .clockVideoComponent, internalID: 10)
      let clock20 = WorkspaceInspectorSelector(kind: .clockVideoComponent, internalID: 20)
      expectTrue(
        WorkspaceInspectorContainer.identity(of: clock10)
          != WorkspaceInspectorContainer.identity(of: clock20))

      let state = WorkspaceDocument()
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [10, 20].map { id in
          .with {
            $0.internalID = Int64(id)
            $0.displayName = "Microphone \(id)"
          }
        }
      }
      state.inspectorSelector = audio10
      let hosting = NSHostingView(
        rootView: WorkspaceInspectorContainer(
          deviceRegistry: DeviceRegistryService(), stateService: state,
          appletData: WorkspaceAppletData(), document: InferenceDocumentContext()))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 300, height: 600),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = hosting
      window.orderFront(nil)

      func textFieldValues(_ view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? [])
          + view.subviews.flatMap(textFieldValues)
      }
      func displayed() async -> [String] {
        await settleWorkspaceToolbar(window)
        return textFieldValues(hosting)
      }
      let initial = await displayed()
      expectTrue(initial.contains("Microphone 10"))
      expectTrue(!initial.contains("Microphone 20"))
      state.inspectorSelector = audio20
      let switched = await displayed()
      expectTrue(switched.contains("Microphone 20"))
      expectTrue(!switched.contains("Microphone 10"))
    }
  }
}
