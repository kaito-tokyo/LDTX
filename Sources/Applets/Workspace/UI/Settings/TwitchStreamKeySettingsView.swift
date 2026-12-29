// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

/// The Settings pane that adds, edits and deletes Twitch stream key configurations.
///
/// Configurations are edited one at a time in a sheet and saved to the Keychain when the
/// sheet's Save button succeeds. Workspaces choose which configuration they use in their
/// Output inspector.
public struct TwitchStreamKeySettingsView: View {
  @State private var model: TwitchStreamKeySettingsModel
  @State private var editingDraft: TwitchStreamKeyEditorDraft?
  @State private var pendingDeletion: TwitchStreamKeyConfiguration?
  @State private var errorMessage: String?

  public init(appletData: WorkspaceAppletData = .shared) {
    _model = State(initialValue: TwitchStreamKeySettingsModel(appletData: appletData))
  }

  public var body: some View {
    Form {
      Section {
        if let loadErrorMessage = model.loadErrorMessage {
          HStack {
            Label(loadErrorMessage, systemImage: "exclamationmark.triangle")
              .foregroundStyle(.red)
            Spacer()
            Button("Try Again", action: model.reload)
          }
        } else if model.configurations.isEmpty {
          Text("No stream keys. Add one to stream to Twitch over RTMPS.")
            .foregroundStyle(.secondary)
        }
        ForEach(model.configurations) { configuration in
          row(for: configuration)
        }
      } header: {
        Text("Twitch Stream Keys")
      } footer: {
        Text(
          "Stream keys are stored in the Keychain on this Mac and shared by all Workspaces. Choose the stream key each Workspace uses in its Output inspector."
        )
        .foregroundStyle(.secondary)
      }
      Section {
        HStack {
          Button("Add Stream Key…", systemImage: "plus") {
            errorMessage = nil
            editingDraft = TwitchStreamKeyEditorDraft(configuration: .init(), isNew: true)
          }
          .accessibilityLabel("Add Twitch Stream Key…")
          .disabled(model.loadErrorMessage != nil)
          Spacer()
        }
        if let errorMessage {
          Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        }
      }
    }
    .formStyle(.grouped)
    .onAppear(perform: model.reload)
    .sheet(item: $editingDraft) { draft in
      TwitchStreamKeyEditor(
        draft: draft,
        validationMessage: {
          TwitchStreamKeySettingsModel.validationMessage(for: $0, among: model.configurations)
        },
        save: { try model.save($0) }
      )
    }
    .confirmationDialog(
      "Delete “\(pendingDeletion?.name ?? "")”?",
      isPresented: Binding(
        get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
      presenting: pendingDeletion
    ) { configuration in
      Button("Delete", role: .destructive) { delete(configuration) }
    } message: { _ in
      Text(
        "The stream key is removed from the Keychain. Workspaces that use it show it as unavailable until another stream key is chosen."
      )
    }
  }

  private func row(for configuration: TwitchStreamKeyConfiguration) -> some View {
    HStack {
      VStack(alignment: .leading) {
        Text(configuration.name)
        if configuration.isBandwidthTest {
          Text("Bandwidth Test")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Text(configuration.serverURL)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Spacer()
      Button("Edit…") { edit(configuration) }
        .accessibilityLabel("Edit Twitch Stream Key \(configuration.name)…")
      Button("Delete", systemImage: "trash", role: .destructive) {
        pendingDeletion = configuration
      }
      .labelStyle(.iconOnly)
      .help("Delete")
      .accessibilityLabel("Delete Twitch Stream Key \(configuration.name)…")
    }
    .contextMenu {
      Button("Edit…") { edit(configuration) }
      Button("Delete…", role: .destructive) { pendingDeletion = configuration }
    }
  }

  private func edit(_ configuration: TwitchStreamKeyConfiguration) {
    errorMessage = nil
    editingDraft = TwitchStreamKeyEditorDraft(configuration: configuration, isNew: false)
  }

  private func delete(_ configuration: TwitchStreamKeyConfiguration) {
    pendingDeletion = nil
    do {
      try model.delete(id: configuration.id)
      errorMessage = nil
    } catch {
      errorMessage = error.localizedDescription
    }
  }
}

struct TwitchStreamKeyEditorDraft: Identifiable {
  let id = UUID()
  var configuration: TwitchStreamKeyConfiguration
  let isNew: Bool
}

/// The sheet that edits one Twitch stream key configuration. Cancel discards the draft; Save
/// keeps the sheet open and shows the error when the configuration cannot be saved.
struct TwitchStreamKeyEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State private var configuration: TwitchStreamKeyConfiguration
  @State private var saveErrorMessage: String?
  private let isNew: Bool
  private let validationMessage: (TwitchStreamKeyConfiguration) -> String?
  private let save: (TwitchStreamKeyConfiguration) throws -> Void

  init(
    draft: TwitchStreamKeyEditorDraft,
    validationMessage: @escaping (TwitchStreamKeyConfiguration) -> String?,
    save: @escaping (TwitchStreamKeyConfiguration) throws -> Void
  ) {
    _configuration = State(initialValue: draft.configuration)
    isNew = draft.isNew
    self.validationMessage = validationMessage
    self.save = save
  }

  var body: some View {
    let problem = validationMessage(configuration)
    VStack(alignment: .leading, spacing: 0) {
      Form {
        Section {
          TextField("Name", text: $configuration.name, prompt: Text("My Channel"))
          LabeledContent("Server URL") {
            HStack {
              TextField(
                "Server URL", text: $configuration.serverURL,
                prompt: Text(TwitchStreamKeyConfiguration.defaultServerURL)
              )
              .labelsHidden()
              Button("Use Default") {
                configuration.serverURL = TwitchStreamKeyConfiguration.defaultServerURL
              }
              .disabled(configuration.serverURL == TwitchStreamKeyConfiguration.defaultServerURL)
            }
          }
          SecureField("Stream Key", text: $configuration.streamKey)
          Toggle("Bandwidth Test", isOn: $configuration.isBandwidthTest)
            .toggleStyle(.checkbox)
            .disabled(configuration.streamKey.isEmpty)
        } header: {
          Text(isNew ? "Add Stream Key" : "Edit Stream Key")
        } footer: {
          VStack(alignment: .leading, spacing: 4) {
            Text(
              "Copy the primary stream key from the Twitch Creator Dashboard. The default server routes to a nearby Twitch ingest server; enter another RTMPS server URL only when Twitch recommends one."
            )
            .foregroundStyle(.secondary)
            Text(
              "Save a separate stream key for bandwidth tests, then select it in the Workspace’s Output inspector."
            )
            .foregroundStyle(.secondary)
            if (try? configuration.destination())?.usesTLS == false {
              Text("An rtmp:// server receives the stream and the stream key unencrypted.")
                .foregroundStyle(.secondary)
            }
            if let problem {
              Text(problem).foregroundStyle(.secondary)
            }
            if let saveErrorMessage {
              Label(saveErrorMessage, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
            }
          }
        }
      }
      .formStyle(.grouped)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }
          .keyboardShortcut(.cancelAction)
        Button("Save") {
          do {
            try save(configuration)
            dismiss()
          } catch {
            saveErrorMessage = error.localizedDescription
          }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(problem != nil)
      }
      .padding([.horizontal, .bottom], 20)
    }
    .frame(width: 480)
  }
}

/// The streaming service whose stream keys the Stream Keys Settings tab shows.
public enum StreamKeysSettingsService: String, Sendable {
  case youtube, twitch

  /// The user defaults key holding the selected service, so other views can preselect it.
  public static let defaultsKey = "tokyo.kaito.ldtx.settings.stream-keys-service"
}

/// The Stream Keys Settings tab, which switches between the YouTube and Twitch stream key lists.
public struct StreamKeysSettingsView<YouTubeContent: View>: View {
  private typealias Service = StreamKeysSettingsService

  @AppStorage(StreamKeysSettingsService.defaultsKey) private var service = Service.youtube
  private let youtubeContent: YouTubeContent
  private let appletData: WorkspaceAppletData

  public init(
    appletData: WorkspaceAppletData = .shared, @ViewBuilder youtube: () -> YouTubeContent
  ) {
    self.appletData = appletData
    youtubeContent = youtube()
  }

  public var body: some View {
    VStack(spacing: 0) {
      Picker("Service", selection: $service) {
        Text("YouTube").tag(Service.youtube)
        Text("Twitch").tag(Service.twitch)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      .padding(.top, 12)
      switch service {
      case .youtube: youtubeContent
      case .twitch: TwitchStreamKeySettingsView(appletData: appletData)
      }
    }
  }
}

#if DEBUG
  import Security

  #Preview("Twitch Stream Keys") {
    TwitchStreamKeySettingsView(
      appletData: WorkspaceAppletData(
        userDefaults: UserDefaults(suiteName: "TwitchStreamKeySettingsPreview.\(UUID())")!,
        streamKeyKeychainOperations: DataProtectionKeychainItem.Operations(
          copyMatching: { _, _ in errSecItemNotFound },
          add: { _, _ in errSecSuccess },
          update: { _, _ in errSecItemNotFound },
          delete: { _ in errSecItemNotFound }))
    )
    .frame(width: 560, height: 360)
  }
#endif
