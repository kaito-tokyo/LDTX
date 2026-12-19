// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import Speech
import SwiftUI

struct LiveTranscriptionVisionInspector: View {
  @Bindable var stateService: WorkspaceDocument
  @Binding var vision: Ldtx_Workspace_V4_LiveTranscriptionVision

  @State private var supportedLocales: [String] = []

  private var visionID: Int64? { WorkspaceInternalID.checked(vision.internalID, of: "Vision") }

  var body: some View {
    Form {
      Section("Transcript") {
        if let id = visionID, let failure = stateService.visionFailureMessages[id] {
          Text(failure).foregroundStyle(.red)
        } else if let id = visionID, let result = stateService.visionResults[id] {
          Text(result.isEmpty ? "Listening." : result).textSelection(.enabled)
        } else {
          Text("Waiting for the transcription model.").foregroundStyle(.secondary)
        }
      }
      Section("Live Transcription Vision") {
        TextField("Name", text: $vision.displayName.defaulting(to: ""))
          .groupsWorkspaceEdits()
          .disabled(stateService.isOutputActive)
        LiveTranscriptionAudioInputDropdown(
          audioDevices: stateService.workspaceDefinition.audioDevices,
          selection: $vision.audioInputDeviceInternalIDIfPresent
        )
        .disabled(stateService.isOutputActive)
      }
      Section {
        Picker("Model", selection: modelSelection) {
          Text("Speech Transcriber").tag(
            Ldtx_Workspace_V4_LiveTranscriptionVision.Model.speechTranscriber)
          Text("Dictation Transcriber").tag(
            Ldtx_Workspace_V4_LiveTranscriptionVision.Model.dictationTranscriber)
        }
        .disabled(stateService.isOutputActive)
        Picker("Language", selection: $vision.locale.defaulting(to: "")) {
          ForEach(localeChoices, id: \.self) { identifier in
            Text(Self.localizedName(identifier)).tag(identifier)
          }
        }
        .disabled(stateService.isOutputActive)
        LabeledContent("Maximum Characters") {
          TextField(
            "Characters", value: maximumTextLength, format: .number
          )
          .groupsWorkspaceEdits()
          .multilineTextAlignment(.trailing)
          .frame(width: 90)
        }
        .disabled(stateService.isOutputActive)
      } header: {
        Text("Transcription")
      } footer: {
        Text(
          "The text variable shows the most recent characters. Words appear as soon as they are heard and are corrected when each sentence is finalized. Speech Transcriber corrects text less often; Dictation Transcriber shows each word sooner."
        )
      }
      if let visionID {
        WorkspaceResourceDeleteButton(stateService: stateService, kind: .vision, id: visionID)
      }
    }
    .formStyle(.grouped)
    .task(id: vision.resolvedModel) {
      supportedLocales = await Self.supportedLocales(for: vision.resolvedModel)
    }
  }

  private var modelSelection: Binding<Ldtx_Workspace_V4_LiveTranscriptionVision.Model> {
    Binding(get: { vision.resolvedModel }, set: { vision.model = $0 })
  }

  private var maximumTextLength: Binding<Int> {
    Binding(
      get: { vision.resolvedMaximumTextLength },
      set: { vision.maximumTextLength = UInt32(clamping: max(1, min($0, 1_000))) })
  }

  /// The supported languages, always including the saved one so the Picker can show it.
  private var localeChoices: [String] {
    let saved = vision.locale ?? ""
    guard !saved.isEmpty, !supportedLocales.contains(saved) else { return supportedLocales }
    return [saved] + supportedLocales
  }

  static func supportedLocales(
    for model: Ldtx_Workspace_V4_LiveTranscriptionVision.Model
  ) async -> [String] {
    let locales: [Locale] =
      switch model {
      case .dictationTranscriber: await DictationTranscriber.supportedLocales
      default: await SpeechTranscriber.supportedLocales
      }
    return Set(locales.map { $0.identifier(.bcp47) }).sorted {
      localizedName($0).localizedStandardCompare(localizedName($1)) == .orderedAscending
    }
  }

  static func localizedName(_ identifier: String) -> String {
    guard !identifier.isEmpty else { return String(localized: "None") }
    return Locale.current.localizedString(forIdentifier: identifier) ?? identifier
  }
}

/// Chooses an Audio Input Device defined in the Workspace.
struct LiveTranscriptionAudioInputDropdown: View {
  let audioDevices: [Ldtx_Workspace_V4_AudioInputDevice]
  @Binding var selection: Int64?

  var body: some View {
    Picker("Audio Input", selection: $selection) {
      Text("None").tag(Int64?.none)
      ForEach(Self.choices(audioDevices)) { device in
        Text(device.definition.displayName ?? "(invalid)").tag(Optional(device.id))
      }
    }
    .accessibilityIdentifier("workspace.liveTranscription.audioInput")
  }

  /// The Audio Input Devices offered, each with its checked internal ID.
  static func choices(
    _ audioDevices: [Ldtx_Workspace_V4_AudioInputDevice],
    reportMissingID: (_ index: Int) -> Void = {
      reportMissingInternalID(kind: "Audio Input Device", at: $0)
    }
  ) -> [IdentifiedResource<Ldtx_Workspace_V4_AudioInputDevice>] {
    IdentifiedResource.list(
      audioDevices, internalID: \.internalID, reportMissingID: reportMissingID)
  }
}
