// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
import LDTXProgramRuntime
@testable import LDTXWorkspaceAppletController
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

extension AppUIComponentTestSuite.Shard2 {
  @Suite("SwiftUI audio mix mute and membership", .serialized) @MainActor
  struct AudioMixEditorIntegrationTestSuite {
    init() { _ = UIComponentTestEnvironment.documentController }

    @Test("LUB-1068: An unassigned Audio Input Device reports an unavailable level")
    func unassignedInputPeak() async throws {
      let document = WorkspaceDocument()
      document.editWorkspace(undoManager: nil) {
        $0.definition.audioDevices = [WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Mic")]
      }
      let window = makeWorkspaceTestWindow(document: document)
      defer { window.close() }
      window.orderFront(nil)
      await settleWorkspaceToolbar(window)
      let root = try require(window.contentView)
      let indicators = workspaceAXElements(in: root, role: .levelIndicator)
        .compactMap { $0 as? AudioPeakMeterView }
      let input = try require(
        indicators.first { $0.accessibilityIdentifier() == "audioPeakMeter.input.10" })
      expectEqual(input.accessibilityLabel(), "Mic Input Peak")
      expectEqual(input.accessibilityValueDescription(), "Level unavailable")
      expectTrue(input.accessibilityValue() == nil)
      expectTrue(input.accessibilityPerformPress())
      expectTrue(window.firstResponder === input)
    }

    @Test("Mute is one Workspace-wide toggle per source and needs no Program selection")
    func muteIsWorkspaceWide() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
      }
      state.selectedAudioMix = .portrait
      let editor = AudioMixEditor(
        document: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter())
      editor.muteBinding(10).wrappedValue = true
      expectEqual(state.workspacePreferences.audioChannelMuted, [10: true])
      for mix in WorkspaceAudioMix.allCases {
        expectTrue(state.workspacePreferences.isAudioChannelSilent(10, in: mix))
      }
      editor.muteBinding(10).wrappedValue = false
      expectEqual(state.workspacePreferences.audioChannelMuted, [:])
      let saved = state.workspacePreferences
      editor.muteBinding(999).wrappedValue = true
      expectEqual(state.workspacePreferences, saved)
      expectEqual(state.selectedAudioMix, .portrait)
    }

    @Test("The Inspector edits a source's gain and the mixes it joins")
    func inspectorEditsGainAndMembership() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
      }
      let section = AudioSourceMixSection(document: state, internalID: 10)
      section.membershipBinding(.vod).wrappedValue = false
      expectTrue(state.workspacePreferences.audioChannel(10, joins: .landscape))
      expectTrue(state.workspacePreferences.audioChannel(10, joins: .portrait))
      expectTrue(!state.workspacePreferences.audioChannel(10, joins: .vod))
      expectTrue(state.workspacePreferences.isAudioChannelSilent(10, in: .vod))
      expectTrue(!state.workspacePreferences.isAudioChannelSilent(10, in: .landscape))
      section.membershipBinding(.vod).wrappedValue = true
      expectEqual(state.workspacePreferences.audioMixMembership, [:])
    }

    @Test("Web Widgets that capture audio are mixed like Audio Input Devices")
    func audioCapturingWebWidgetsAreMixed() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
        var capturing = WorkspaceResourceFactory.makeWebWidget(
          id: 21, name: "Alerts", url: "https://example.com/a")
        if case .webWidget(var widget) = capturing.videoComponent {
          widget.capturesAudio = true
          capturing.videoComponent = .webWidget(widget)
        }
        workspace.definition.videoComponents = [
          capturing,
          WorkspaceResourceFactory.makeWebWidget(
            id: 22, name: "Silent", url: "https://example.com/b"),
        ]
      }
      expectEqual(
        AudioMixEditor.sources(state.workspaceDefinition).map(\.name), ["Input", "Alerts"])
      let editor = AudioMixEditor(
        document: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter())
      editor.muteBinding(21).wrappedValue = true
      expectEqual(state.workspacePreferences.audioChannelMuted[21], true)
      editor.muteBinding(22).wrappedValue = true
      expectEqual(state.workspacePreferences.audioChannelMuted[22], nil)
    }

    @Test("LUB-1048: Hosted mixer updates when devices change")
    func hostedMixerUpdatesWhenDevicesChange() async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let editor = AudioMixEditor(
        document: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter())
      let window = hostWorkspaceView(editor)
      defer { window.close() }
      let host = try require(window.contentViewController as? NSHostingController<AudioMixEditor>)
      let proposal = NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude)
      let emptyHeight = host.sizeThatFits(in: proposal).height
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
      }
      await settleWorkspaceToolbar(window)
      expectTrue(host.sizeThatFits(in: proposal).height > emptyHeight)
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = []
      }
      await settleWorkspaceToolbar(window)
      expectTrue(abs(host.sizeThatFits(in: proposal).height - emptyHeight) < 1)
    }
  }
}
