// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

struct WorkspaceAddResourceSheet: View {
  let sheet: WorkspaceAddSheet
  @Binding var draft: WorkspaceAddDraft
  let devices: [WorkspaceAddDeviceOption]
  let videoComponents: [Ldtx_Workspace_V4_VideoComponentWrapper]
  var audioDevices: [Ldtx_Workspace_V4_AudioInputDevice] = []
  let validationMessage: String?
  let submit: () -> Void
  let cancel: () -> Void
  var refresh: () -> Void = {}
  var deviceDiscoveryMessage: String? = nil
  @FocusState private var nameFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(sheet.title).font(.title2).bold()
      if sheet == .device || (sheet == .videoComponent && draft.componentKind == .vfxSource) {
        Button("Refresh Devices", action: refresh)
        if let deviceDiscoveryMessage {
          Text(deviceDiscoveryMessage).font(.caption).foregroundStyle(.red)
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 2) {
            ForEach(availableDevices) { device in
              Button {
                draft.physicalDeviceID = device.id
              } label: {
                Label {
                  Text(device.name)
                } icon: {
                  Image(systemName: device.isAudio ? "waveform" : "video")
                    .frame(width: 20)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .foregroundStyle(draft.physicalDeviceID == device.id ? Color.white : .primary)
              .background(
                draft.physicalDeviceID == device.id ? Color.accentColor : .clear,
                in: RoundedRectangle(cornerRadius: 5)
              )
              .accessibilityAddTraits(draft.physicalDeviceID == device.id ? [.isSelected] : [])
            }
            if availableDevices.isEmpty { Text("No devices available").foregroundStyle(.secondary) }
          }
        }
        .frame(height: min(240, CGFloat(max(1, availableDevices.count)) * 40))
        .accessibilityIdentifier("addInputPhysicalDeviceList")
      }
      Form {
        if sheet == .videoComponent {
          Picker("Kind", selection: $draft.componentKind) {
            ForEach(WorkspaceAddComponentKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
          }
          .accessibilityIdentifier("addVideoComponentKindPicker")
          if draft.componentKind == .webWidget {
            TextField("URL", text: $draft.url, prompt: Text("https://"))
              .autocorrectionDisabled()
              .accessibilityIdentifier("addWebWidgetURLField")
          }
        }
        if sheet == .vision {
          Picker("Kind", selection: $draft.visionKind) {
            ForEach(WorkspaceAddVisionKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
          }
          .accessibilityIdentifier("addVisionKindPicker")
          .onChange(of: draft.visionKind) { oldKind, newKind in
            if draft.name == oldKind.rawValue { draft.name = newKind.rawValue }
          }
          if draft.visionKind.usesAudioInput {
            LiveTranscriptionAudioInputDropdown(
              audioDevices: audioDevices,
              selection: $draft.audioDeviceID)
          } else {
            VisionInputVideoComponentDropdown(
              videoComponents: videoComponents, selection: $draft.videoComponentID,
              requiresPositiveSize: draft.visionKind == .createMlImageClassifier)
          }
        }
        TextField("Name", text: $draft.name, prompt: Text(selectedDeviceName))
          .focused($nameFocused)
          .accessibilityIdentifier("addResourceNameField")
          .onSubmit { if validationMessage == nil { submit() } }
      }
      .formStyle(.grouped)
      if sheet == .videoComponent && draft.componentKind == .webWidget {
        Text("The page runs once the Workspace is saved, with a 1920 × 1080 viewport.")
          .font(.caption).foregroundStyle(.secondary)
      }
      if sheet == .vision {
        Text(draft.visionKind.summary).font(.caption).foregroundStyle(.secondary)
      }
      if let message = validationMessage {
        Text(message).font(.caption).foregroundStyle(.red)
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        Button("Add", action: submit).keyboardShortcut(.defaultAction)
          .disabled(validationMessage != nil)
          .accessibilityIdentifier("confirmAddResourceButton")
      }
    }
    .padding(24)
    .frame(width: 420)
    .onAppear { nameFocused = true }
    .onChange(of: availableDevices.map(\.id)) { _, ids in
      draft.physicalDeviceID = WorkspaceSelectionRules.reconciled(
        draft.physicalDeviceID, availableIDs: ids)
    }
    .onChange(of: componentOptions.map(\.id)) { _, ids in
      draft.videoComponentID = WorkspaceSelectionRules.reconciled(
        draft.videoComponentID, availableIDs: ids)
    }
    .onChange(
      of: WorkspaceInternalID.checkedIDs(
        audioDevices, of: "Audio Input Device", internalID: \.internalID)
    ) { _, ids in
      draft.audioDeviceID = WorkspaceSelectionRules.reconciled(
        draft.audioDeviceID, availableIDs: ids)
    }
    .onChange(of: draft.componentKind) { _, kind in draft.name = kind.rawValue }
  }

  private var availableDevices: [WorkspaceAddDeviceOption] {
    devices.filter { sheet == .device ? $0.isAudio : !$0.isAudio }
  }

  private var componentOptions: [WorkspaceSelectionOption<Int64>] {
    videoComponents.compactMap {
      guard $0.canBeVisionInput,
        let id = WorkspaceInternalID.checked($0.internalID, of: "Video Component"), id > 0,
        let name = $0.displayName
      else { return nil }
      return .init(id: id, name: name)
    }
  }

  private var selectedDeviceName: String {
    guard sheet == .device else { return "" }
    return devices.first { $0.id == draft.physicalDeviceID }?.name ?? ""
  }
}
