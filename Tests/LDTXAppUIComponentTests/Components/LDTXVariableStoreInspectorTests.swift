// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXDeviceRegistry
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletUI
import Observation
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard1 {
  @Suite("Variable Store Inspector", .serialized)
  @MainActor
  struct LDTXVariableStoreInspectorIntegrationTestSuite {
    @Observable final class Runtime {
      var store = [LDTXVariableKey: String](uniqueKeysWithValues: [
        (LDTXVariableKey(visionID: 11, item: .text), ""),
        (LDTXVariableKey(visionID: 22, item: .confidence), "0"),
      ])
    }

    init() { _ = UIComponentTestEnvironment.documentController }

    @Test("LUB-1071: Displays live values and recreated inventory")
    func displaysLiveValuesAndRecreatedInventory() async throws {
      let runtime = Runtime()
      let state = WorkspaceDocument(
        definition: .init(), preferences: .init(),
        inspectorSelector: .init(kind: .variableStore))
      let hosting = NSHostingView(
        rootView: WorkspaceInspectorContainer(
          deviceRegistry: DeviceRegistryService(), stateService: state,
          appletData: WorkspaceAppletData(), variableStore: { runtime.store }))
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
        styleMask: .titled, backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.contentView = hosting
      window.orderFront(nil)

      func strings(_ element: Any) -> [String] {
        guard let node = element as? any NSAccessibilityProtocol else { return [] }
        return [node.accessibilityValue() as? String, node.accessibilityLabel()].compactMap { $0 }
          + (node.accessibilityChildren() ?? []).flatMap(strings)
      }
      func displayed() async -> String {
        await settleWorkspaceToolbar(window)
        return strings(hosting).joined(separator: "\n")
      }
      let initial = await displayed()
      expectTrue(initial.contains("visions/11/text"))
      expectTrue(initial.contains("\"\""))
      expectTrue(initial.split(separator: "\n").contains("0"))
      try runtime.store.update([
        .init(visionID: 11, item: .text): "recognized text",
        .init(visionID: 22, item: .confidence): "0.75",
      ])
      let updated = await displayed()
      expectTrue(updated.contains("recognized text"), "Displayed: \(updated)")
      expectTrue(updated.split(separator: "\n").contains("0.75"))
      runtime.store = runtime.store.mapValues { _ in "" }
      runtime.store[.init(visionID: 22, item: .confidence)] = "0"
      let reset = await displayed()
      expectTrue(!reset.contains("recognized text"))
      expectTrue(reset.contains("\"\""))
      expectTrue(reset.split(separator: "\n").contains("0"))
      runtime.store = [:]
      let empty = await displayed()
      expectTrue(empty.contains("No variables"))
      expectTrue(!empty.contains("visions/11/text"))
    }
  }
}
