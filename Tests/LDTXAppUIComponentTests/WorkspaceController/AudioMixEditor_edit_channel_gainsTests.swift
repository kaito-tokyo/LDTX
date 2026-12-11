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
  @Suite("SwiftUI channel gains", .serialized) @MainActor
  struct AudioMixEditorIntegrationTestSuite {
    init() { _ = UIComponentTestEnvironment.documentController }
    @Test("LUB-1048: Gain edits do not require program or canvas selection")
    func gainEditsDoNotRequireProgramOrCanvasSelection() throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      state.editWorkspace(undoManager: nil) { workspace in
        workspace.definition.audioDevices = [
          WorkspaceResourceFactory.makeAudioInput(id: 10, name: "Input")
        ]
      }
      state.selectedAudioMix = .portrait
      let editor = AudioMixEditor(
        stateService: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter(), reportError: { _ in })
      expectTrue(editor.setAudioChannelGain(-12, forAudioInputDeviceInternalID: 10))
      let saved = state.workspacePreferences
      expectEqual(saved.audioChannelGainsDecibels[10], .with { $0.set(num: -120, den: 10) })
      expectTrue(!editor.setAudioChannelGain(.nan, forAudioInputDeviceInternalID: 10))
      expectTrue(!editor.setAudioChannelGain(-6, forAudioInputDeviceInternalID: 999))
      expectEqual(state.workspacePreferences, saved)
      expectEqual(state.selectedAudioMix, .portrait)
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
        stateService: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter(), reportError: { _ in })
      expectTrue(editor.setAudioChannelGain(-6, forAudioInputDeviceInternalID: 21))
      expectEqual(
        state.workspacePreferences.audioChannelGainsDecibels[21],
        .with { $0.set(num: -60, den: 10) })
      expectTrue(!editor.setAudioChannelGain(-6, forAudioInputDeviceInternalID: 22))
    }

    @Test("LUB-1048: Hosted mixer updates when devices change")
    func hostedMixerUpdatesWhenDevicesChange() async throws {
      let state = WorkspaceDocument(definition: .init(), preferences: .init())
      let editor = AudioMixEditor(
        stateService: state, appletData: WorkspaceAppletData(),
        peakMeter: StubAudioPeakMeter(), reportError: { _ in })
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
