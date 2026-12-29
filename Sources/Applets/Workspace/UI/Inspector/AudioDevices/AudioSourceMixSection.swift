// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

/// The gain of one audio source and the mixes it joins, shown in its Inspector.
///
/// Membership is decided before output starts, so it is locked while output is active. Gain is
/// live mix state and stays editable.
struct AudioSourceMixSection: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let internalID: Int64

  var body: some View {
    let source =
      document.workspaceDefinition.audioDevices.first { $0.internalID == internalID }?.displayName
      ?? document.workspaceDefinition.videoComponents.first { $0.internalID == internalID }?
      .displayName ?? "Audio Source"
    Section("Audio Mix") {
      LabeledContent("Gain") {
        HStack(spacing: 8) {
          WorkspaceEditSlider(value: gainBinding, in: -80...20)
            .labelsHidden()
            .accessibilityLabel("\(source) Gain in dB")
            .accessibilityIdentifier("audioSourceGainSlider")
          Text(gainBinding.wrappedValue, format: .number.precision(.fractionLength(1)))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(width: 44, alignment: .trailing)
          Text("dB").foregroundStyle(.secondary)
        }
      }
      Group {
        Toggle("Landscape Mix", isOn: membershipBinding(.landscape))
          .accessibilityLabel("Include \(source) in Landscape Mix")
          .accessibilityIdentifier("audioSourceLandscapeMixToggle")
        Toggle("Portrait Mix", isOn: membershipBinding(.portrait))
          .accessibilityLabel("Include \(source) in Portrait Mix")
          .accessibilityIdentifier("audioSourcePortraitMixToggle")
        Toggle("Twitch VOD Track", isOn: membershipBinding(.vod))
          .accessibilityLabel("Include \(source) in Twitch VOD Track")
          .accessibilityIdentifier("audioSourceVODMixToggle")
      }
      .disabled(document.isOutputActive || document.isClosed)
      Text(
        "Mute this source in the Audio Mix to silence it in every mix it joins. The Twitch VOD Track is sent only when Twitch Enhanced Broadcasting includes it."
      )
      .font(.caption).foregroundStyle(.secondary)
    }
  }

  private var gainBinding: Binding<Double> {
    Binding(
      get: { document.workspacePreferences.audioChannelGainsDecibels[internalID]?.double ?? 0 },
      set: { decibels in
        // The slider yields finite values, which always encode.
        guard let gain = try? Rational32DecibelEncoding.encode(decibels) else { return }
        document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences.audioChannelGainsDecibels[internalID] = gain
        }
      })
  }

  func membershipBinding(_ mix: WorkspaceAudioMix) -> Binding<Bool> {
    Binding(
      get: { document.workspacePreferences.audioChannel(internalID, joins: mix) },
      set: { joins in
        guard !document.isOutputActive else { return }
        document.editWorkspace(undoManager: undoManager) { workspace in
          workspace.preferences.setAudioChannel(internalID, joins: joins, mix: mix)
        }
      })
  }
}
