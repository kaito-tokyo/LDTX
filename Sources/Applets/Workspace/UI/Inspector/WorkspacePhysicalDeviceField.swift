// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel
import SwiftUI

struct WorkspacePhysicalDeviceField: View {
  @Environment(\.workspaceReportError) private var reportError
  let title: String
  let internalID: Int64
  let isAudio: Bool
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let deviceRegistry: any WorkspaceDeviceRegistry
  var isEditable = true

  var runtimeActions: () -> (any WorkspaceRuntimeActions)? = { nil }
  @State private var isShowingPicker = false
  @State private var draft: WorkspacePhysicalDeviceID?

  private var deviceLabel: String {
    let name =
      isAudio
      ? document.workspaceDefinition.audioDevices.first { $0.internalID == internalID }?.displayName
      : document.workspaceDefinition.videoComponents.first { $0.internalID == internalID }?
        .displayName
    guard let name, !name.isEmpty else { return title }
    return "\(title) for \(name)"
  }

  private var assignment: String {
    guard let selected = appletData.physicalDeviceID(for: internalID) else {
      return String(localized: "Unassigned")
    }
    return options.first { $0.id == selected }?.name ?? String(localized: "Unavailable")
  }

  private var options: [WorkspaceSelectionOption<WorkspacePhysicalDeviceID>] {
    if isAudio {
      return deviceRegistry.audioInputDevices.map {
        .init(id: .coreAudioDevice(uid: $0.id), name: $0.name)
      }
    }
    return deviceRegistry.cameras.map {
      .init(id: .avCaptureDevice(uniqueID: $0.id), name: $0.name)
    }
  }

  var body: some View {
    VStack(alignment: .leading) {
      LabeledContent(title) {
        HStack {
          Text(assignment)
          Button("Choose…") {
            deviceRegistry.refresh()
            let current = appletData.physicalDeviceID(for: internalID)
            draft = options.contains { $0.id == current } ? current : nil
            isShowingPicker = true
          }
          .accessibilityLabel("Choose \(deviceLabel)…")
          .accessibilityValue(assignment)
        }
      }
      .disabled(!isEditable || document.isOutputActive)
      .onAppear { if !deviceRegistry.hasRefreshed { deviceRegistry.refresh() } }
      if isAudio, let message = deviceRegistry.errorMessage {
        Text(message).font(.caption).foregroundStyle(.red)
      }
    }
    .sheet(isPresented: $isShowingPicker) {
      VStack {
        Form {
          WorkspaceChoicePicker(
            title, id: "workspace.physicalDevice", selection: $draft,
            options: [(nil, "Unassigned")] + options.map { (Optional($0.id), $0.name) },
            accessibilityTitle: deviceLabel
          )
          .disabled(!isEditable || document.isOutputActive)
        }
        HStack {
          Spacer()
          Button("Cancel", role: .cancel) { isShowingPicker = false }
            .keyboardShortcut(.cancelAction)
          Button("Choose") {
            do {
              try applySelection(draft)
              try runtimeActions()?.updateDeviceAssignments(
                availableCameraIDs: Set(deviceRegistry.cameras.map(\.id)))
              isShowingPicker = false
            } catch {
              reportError(
                WorkspaceCommandFailureNotification.stalledCommands([.updateDeviceAssignment])[0]
                  .error(causedBy: error as NSError))
            }
          }
          .disabled(!isEditable || document.isOutputActive)
          .accessibilityLabel("Use Selected \(deviceLabel)")
          .keyboardShortcut(.defaultAction)
        }
      }
      .padding()
      .frame(width: 400)
      .onChange(of: options.map(\.id)) { _, ids in
        draft = WorkspaceSelectionRules.reconciled(draft, availableIDs: ids)
      }
    }
  }

  func applySelection(_ proposed: WorkspacePhysicalDeviceID?) throws {
    guard isEditable, !document.isOutputActive else {
      throw WorkspaceSelectionError(message: "Stop output before changing an assignment.")
    }
    let exists =
      isAudio
      ? document.workspaceDefinition.audioDevices.contains { $0.internalID == internalID }
      : document.workspaceDefinition.videoComponents.contains {
        guard case .vfxSource(let source) = $0.videoComponent else { return false }
        return source.internalID == internalID
      }
    guard exists else { throw WorkspaceSelectionError(message: "This resource no longer exists.") }
    if proposed != nil { deviceRegistry.refresh(reportErrors: false) }
    if proposed != nil, isAudio, let error = deviceRegistry.error {
      throw error
    }
    guard proposed == nil || options.contains(where: { $0.id == proposed }) else {
      throw WorkspaceSelectionError(message: "The selected device is unavailable.")
    }
    appletData.setPhysicalDeviceID(proposed, for: internalID)
  }

}
