// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import SwiftUI

struct AudioMixEditor: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let peakMeter: any ProgramAudioPeakMeterPresenting
  let reportError: (Error) -> Void
  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  /// An audio source in the mix: an Audio Input Device or a Web Widget that captures audio.
  struct Source: Identifiable, Equatable {
    var id: Int64
    var name: String
  }

  /// The Audio Input Devices, then the Web Widgets whose page audio is captured.
  static func sources(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4) -> [Source] {
    let devices = definition.audioDevices.compactMap { device -> Source? in
      guard let id = device.internalID, let name = device.displayName else { return nil }
      return Source(id: id, name: name)
    }
    let widgets = definition.videoComponents.compactMap { wrapper -> Source? in
      guard let id = wrapper.internalID, case .webWidget(let widget) = wrapper.videoComponent,
        widget.capturesAudio == true
      else { return nil }
      return Source(id: id, name: widget.displayName ?? "")
    }
    return devices + widgets
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Audio Mix").fontWeight(.semibold)
      ForEach(Self.sources(stateService.workspaceDefinition)) { source in
        let id = source.id
        let name = source.name
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(name).lineLimit(1)
            Spacer()
            channelToggle(source, target: .landscape, title: "Landscape", symbol: "rectangle")
            channelToggle(
              source, target: .portrait, title: "Portrait", symbol: "rectangle.portrait")
            let monitored = monitorBinding(id)
            Toggle(isOn: monitored) {
              connectionIcon("headphones", isConnected: monitored.wrappedValue)
            }
            .disabled(stateService.localStateURL == nil || stateService.isOutputActive)
            .help("Monitor")
            .accessibilityLabel("Monitor " + name)
          }
          .toggleStyle(.button)
          AudioChannelControl(
            value: Binding(
              get: {
                stateService.workspacePreferences.audioChannelGainsDecibels[id]?
                  .double ?? 0
              },
              set: { _ = setAudioChannelGain($0, forAudioInputDeviceInternalID: id) }),
            peakProvider: { peakMeter.peak(for: "v4-\(id)") },
            title: name + " Gain"
          )
        }
      }
      Divider()
    }
  }

  private func channelToggle(
    _ source: Source, target: WorkspaceCanvasTarget, title: String, symbol: String
  ) -> some View {
    let id = source.id
    let programID = appletData.selectedProgram(
      in: stateService.workspaceDefinition, for: stateService.localStateURL)?.internalID
    let isOn = Binding(
      get: {
        guard let programID else { return true }
        return stateService.workspacePreferences[keyPath: target.preferences][programID]?
          .audioChannelMuted[id] != true
      },
      set: { enabled in
        guard let programID,
          stateService.workspaceDefinition.programs.contains(where: { $0.internalID == programID }
          )
        else { return }
        stateService.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences[keyPath: target.preferences][programID, default: .init()]
            .audioChannelMuted[id] = !enabled
        }
      })
    return Toggle(isOn: isOn) {
      connectionIcon(symbol, isConnected: isOn.wrappedValue)
    }
    .disabled(programID == nil)
    .help(title)
    .accessibilityLabel(title + " " + source.name)
  }

  private func monitorBinding(_ id: Int64) -> Binding<Bool> {
    Binding(
      get: {
        stateService.localStateURL.map {
          appletData.state(for: $0).monitorAudioInputDeviceInternalIDs.contains(id)
        } ?? false
      },
      set: { enabled in
        guard let url = stateService.localStateURL else { return }
        appletData.updateState(for: url) {
          if enabled {
            $0.monitorAudioInputDeviceInternalIDs.insert(id)
          } else {
            $0.monitorAudioInputDeviceInternalIDs.remove(id)
          }
        }
        runtimeActions()?.synchronizeAudioMonitor()
      })
  }

  /// A route icon that is struck through while the route is disconnected.
  private func connectionIcon(_ symbol: String, isConnected: Bool) -> some View {
    Image(systemName: symbol)
      .frame(width: 20, height: 16)
      .overlay {
        Capsule()
          .frame(width: 22, height: 1.5)
          .rotationEffect(.degrees(45))
          .opacity(isConnected ? 0 : 1)
          .allowsHitTesting(false)
      }
      .accessibilityHidden(true)
  }

  @discardableResult
  func setAudioChannelGain(_ decibels: Double, forAudioInputDeviceInternalID id: Int64) -> Bool {
    guard Self.sources(stateService.workspaceDefinition).contains(where: { $0.id == id }) else {
      reportError(WorkspaceSelectionError(message: "The audio device is no longer available."))
      return false
    }
    do {
      try stateService.editWorkspace(undoManager: undoManager) { workspace in
        workspace.preferences.audioChannelGainsDecibels[id] =
          try Rational32DecibelEncoding.encode(decibels)
      }
      return true
    } catch {
      reportError(error)
      return false
    }
  }
}
