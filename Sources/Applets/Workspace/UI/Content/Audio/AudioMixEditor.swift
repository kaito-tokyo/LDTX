// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import SwiftUI

struct AudioMixEditor: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let peakMeter: any ProgramAudioPeakMeterPresenting
  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }

  /// An audio source in the mix: an Audio Input Device or a Web Widget that captures audio.
  struct Source: Identifiable, Equatable {
    var id: Int64
    var name: String
  }

  /// The Audio Input Devices, then the Web Widgets whose page audio is captured.
  static func sources(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4) -> [Source] {
    let devices = definition.audioDevices.compactMap { device -> Source? in
      guard let id = WorkspaceInternalID.checked(device.internalID, of: "Audio Input Device"),
        let name = device.displayName
      else { return nil }
      return Source(id: id, name: name)
    }
    let widgets = definition.videoComponents.compactMap { wrapper -> Source? in
      guard let id = WorkspaceInternalID.checked(wrapper.internalID, of: "Video Component"),
        case .webWidget(let widget) = wrapper.videoComponent,
        widget.capturesAudio == true
      else { return nil }
      return Source(id: id, name: widget.displayName ?? "")
    }
    return devices + widgets
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Audio Mix").fontWeight(.semibold)
      ForEach(Self.sources(document.workspaceDefinition)) { source in
        let id = source.id
        let name = source.name
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(name).lineLimit(1)
            Spacer()
            let muted = muteBinding(id)
            Toggle(isOn: muted) {
              connectionIcon("speaker.wave.2", isConnected: !muted.wrappedValue)
            }
            .help("Mute")
            .accessibilityLabel("Mute " + name)
            let monitored = monitorBinding(id)
            Toggle(isOn: monitored) {
              connectionIcon("headphones", isConnected: monitored.wrappedValue)
            }
            .disabled(document.localStateURL == nil || document.isOutputActive)
            .help("Monitor")
            .accessibilityLabel("Monitor " + name)
          }
          .toggleStyle(.button)
          AudioPeakMeter(
            title: name + " Input Peak", identifier: "audioPeakMeter.input.\(id)",
            peakProvider: { peakMeter.peak(for: WorkspaceRuntimeKey.key(for: id)) }
          )
          .frame(height: 6)
        }
        // Group each input's controls without merging the meter into its label.
        .accessibilityElement(children: .contain)
      }
      Divider()
    }
  }

  /// Mutes the source in every mix it joins. Mute is live mix state, so it stays editable
  /// during output.
  func muteBinding(_ id: Int64) -> Binding<Bool> {
    Binding(
      get: { document.workspacePreferences.audioChannelMuted[id] == true },
      set: { muted in
        guard Self.sources(document.workspaceDefinition).contains(where: { $0.id == id })
        else { return }
        document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences.audioChannelMuted[id] = muted ? true : nil
        }
      })
  }

  private func monitorBinding(_ id: Int64) -> Binding<Bool> {
    Binding(
      get: {
        document.localStateURL.map {
          appletData.state(for: $0).monitorAudioInputDeviceInternalIDs.contains(id)
        } ?? false
      },
      set: { enabled in
        guard let url = document.localStateURL else { return }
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
}
