// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI
import UniformTypeIdentifiers

/// Keep the native menu and expose the same choices without requiring a menu traversal.
private struct OutputChoicePicker<Choice: Hashable>: View {
  let title: String
  let identifier: String
  let selection: Binding<Choice>
  let choices: [Choice]
  let label: (Choice) -> String
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    Picker(title, selection: selection) {
      ForEach(choices, id: \.self) { choice in
        Text(label(choice)).tag(choice)
      }
    }
    .accessibilityIdentifier(identifier)
    .accessibilityActions {
      if isEnabled {
        ForEach(choices, id: \.self) { choice in
          Button("Set \(title) to \(label(choice))") {
            guard isEnabled, selection.wrappedValue != choice else { return }
            selection.wrappedValue = choice
          }
        }
      }
    }
  }
}

struct WorkspaceOutputInspector: View {
  @Binding var outputSettings: Ldtx_Workspace_V4_WorkspaceOutputSettingsV4
  /// Holds the video bit rate of each Canvas, which this Inspector edits as an output setting.
  @Binding var canvasConfiguration: Ldtx_Workspace_V4_CanvasConfiguration
  let externalID: UUID
  let isOutputActive: Bool
  @Bindable var appletData: WorkspaceAppletData
  let reportError: (Error) -> Void
  /// The Enhanced Broadcasting stream being sent, shown while output runs.
  var twitchBroadcast: TwitchEnhancedBroadcastingSummary? = nil
  @Environment(\.openSettings) private var openSettings
  @State private var showsCustomFields = false
  @State private var streamKeyLoadError: String?
  @State private var twitchStreamKeyLoadError: String?
  @State private var newCustomFieldKey = ""

  private var recording: Binding<Ldtx_Workspace_V4_RecordingOutputSettings> {
    $outputSettings.recordingSettings.defaulting(to: .init())
  }

  /// One menu over the YouTube and Twitch switches. The saved switches change only on a choice.
  var streamingChoice: Binding<WorkspaceStreamingChoice> {
    Binding(
      get: { outputSettings.streamingChoice },
      set: { outputSettings.setStreamingChoice($0) })
  }

  var youtubeIngestSelection: Binding<Ldtx_Workspace_V4_YouTubeIngestMode> {
    $outputSettings.youtubeSettings.defaulting(to: .init()).ingestMode.defaulting(
      to: .landscapeRtmps)
  }

  /// Shows every non-Portrait Canvas, including unspecified and unknown values, as the
  /// Landscape that Twitch output uses for it. The stored value changes only on a choice.
  private var twitchCanvasSelection: Binding<Ldtx_Workspace_V4_TwitchCanvas> {
    let canvas = $outputSettings.twitchSettings.defaulting(to: .init()).canvas
    return Binding(
      get: { (canvas.wrappedValue ?? .unspecified).usesPortrait ? .portrait : .landscape },
      set: { canvas.wrappedValue = $0 })
  }

  private var twitchSettings: Binding<Ldtx_Workspace_V4_TwitchOutputSettings> {
    $outputSettings.twitchSettings.defaulting(to: .init())
  }

  private var twitchMode: Ldtx_Workspace_V4_TwitchBroadcastMode {
    outputSettings.twitchSettings?.mode ?? .unspecified
  }

  /// Shows an unspecified or unknown mode as the Standard mode output uses for it. The stored
  /// value changes only on a choice.
  private var twitchModeSelection: Binding<Ldtx_Workspace_V4_TwitchBroadcastMode> {
    let mode = twitchSettings.mode
    return Binding(
      get: {
        switch mode.wrappedValue ?? .unspecified {
        case .enhancedBroadcasting: .enhancedBroadcasting
        case .dualFormat: .dualFormat
        case .unspecified, .standard, .unrecognized: .standard
        }
      },
      set: { mode.wrappedValue = $0 })
  }

  /// Canvas video bit rates offered for editing, in bits per second. They include YouTube's
  /// H.264 1080p minimum and recommended rates for 30 and 60 fps, and Standard Twitch's limit.
  static let videoBitRateChoices: [UInt32] = [
    25_000_000, 17_000_000, 14_000_000, 12_000_000, 10_000_000, 8_000_000, 6_800_000, 6_000_000,
    5_000_000,
  ]

  /// The published `docs/guides/bit-rate.html`. Released versions open it, so it must not move.
  static let bitRateGuideURL = URL(
    string: "https://kaito-tokyo.github.io/LDTX/guides/bit-rate.html")!

  /// A Canvas's saved bit rate, or `nil` when it follows the default. Zero also means the
  /// default. Choosing the default leaves the bit rate unset rather than saving a copy of it.
  func videoBitRateSelection(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?>
  ) -> Binding<UInt32?> {
    let configuration = $canvasConfiguration
    return Binding(
      get: {
        let saved = configuration.wrappedValue[keyPath: keyPath] ?? 0
        return saved == 0 ? nil : saved
      },
      set: { configuration.wrappedValue[keyPath: keyPath] = $0 })
  }

  /// Video track limits offered for Enhanced Broadcasting; `nil` lets Twitch decide.
  static let twitchMaximumVideoTrackChoices: [UInt32] = [2, 3, 4, 5, 6]
  /// Total video bit rate limits offered for Enhanced Broadcasting, in kilobits per second.
  static let twitchMaximumAggregateBitrateChoices: [UInt32] = [
    6_000, 8_000, 10_000, 15_000, 20_000, 25_000,
  ]

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        sections
      }
      .disabled(isOutputActive)
    }
    .onAppear(perform: refreshStreamKeys)
    .formStyle(.grouped)
    .sheet(isPresented: $showsCustomFields) {
      customFieldsSheet
    }
  }

  @ViewBuilder private var sections: some View {
    Section("Recording") {
      Toggle("Landscape", isOn: $outputSettings.recordsLandscape)
      Toggle("Portrait", isOn: $outputSettings.recordsPortrait)
      if outputSettings.recordsLandscape || outputSettings.recordsPortrait {
        if outputSettings.streamingChoice == .off {
          bitRateControls
        }
        recordingControls
      }
    }
    Section("Streaming") {
      OutputChoicePicker(
        title: "Streaming", identifier: "output.streaming", selection: streamingChoice,
        choices: WorkspaceStreamingChoice.allCases, label: \.title)
      switch outputSettings.streamingChoice {
      case .off: EmptyView()
      case .youtube:
        bitRateControls
        youtubeControls
      case .twitch:
        bitRateControls
        twitchControls
      case .youtubeAndTwitch:
        youtubeControls
        twitchControls
      }
    }
  }

  @ViewBuilder private var bitRateControls: some View {
    videoBitRatePicker(
      "Landscape Bit Rate", keyPath: \.landscapeVideoBitRate, target: .landscape)
    videoBitRatePicker(
      "Portrait Bit Rate", keyPath: \.portraitVideoBitRate, target: .portrait)
    LabeledContent("Bit Rate Guide") {
      HelpLink(destination: Self.bitRateGuideURL)
        .help("How to choose a bit rate")
        .accessibilityLabel("Bit Rate Guide")
    }
  }

  private func videoBitRatePicker(
    _ title: String,
    keyPath: WritableKeyPath<Ldtx_Workspace_V4_CanvasConfiguration, UInt32?>,
    target: WorkspaceCanvasTarget
  ) -> some View {
    presetPicker(
      title, value: videoBitRateSelection(keyPath), choices: Self.videoBitRateChoices,
      unsetTitle: "Default (\(WorkspaceBitRateText.megabits(target.defaultProfile.videoBitRate)))",
      label: { WorkspaceBitRateText.megabits(Int($0)) })
  }

  @ViewBuilder private var recordingControls: some View {
    LabeledContent("Recording Folder") {
      HStack {
        RecordingFolderPicker(path: appletData.recordingFolderPaths[externalID]) { url in
          appletData.setRecordingFolder(url, for: externalID)
        }
        Button("Reset") {
          appletData.setRecordingFolder(nil, for: externalID)
        }
      }
    }
    Button("Custom Fields…") {
      newCustomFieldKey = ""
      showsCustomFields = true
    }
  }

  @ViewBuilder private var youtubeControls: some View {
    OutputChoicePicker(
      title: "YouTube Ingest", identifier: "output.ingest",
      selection: youtubeIngestSelection,
      choices: [.landscapeRtmps, .portraitRtmps, .dualRtmps]
    ) { mode in
      switch mode {
      case .landscapeRtmps: "Landscape RTMPS"
      case .portraitRtmps: "Portrait RTMPS"
      case .dualRtmps: "Dual RTMPS"
      default: "Unknown"
      }
    }
    streamKeyPicker(
      "Landscape Stream Key", assignment: $appletData.landscapeYouTubeLiveStreamIDs[externalID]
    )
    .disabled(!(outputSettings.youtubeSettings?.ingestMode ?? .unspecified).usesLandscapeRTMPS)
    streamKeyPicker(
      "Portrait Stream Key", assignment: $appletData.portraitYouTubeLiveStreamIDs[externalID]
    )
    .disabled(!(outputSettings.youtubeSettings?.ingestMode ?? .unspecified).usesPortraitRTMPS)
    if let streamKeyLoadError {
      Text(streamKeyLoadError).font(.caption).foregroundStyle(.red)
    } else if appletData.youtubeStreamKeyConfigurations.isEmpty {
      Text("No stream keys. Add stream keys in Settings.")
        .font(.caption).foregroundStyle(.secondary)
    }
    Button("Edit Stream Keys in Settings…") { openStreamKeySettings(.youtube) }
  }

  @ViewBuilder private var twitchControls: some View {
    Picker("Twitch Mode", selection: twitchModeSelection) {
      Text("Standard").tag(Ldtx_Workspace_V4_TwitchBroadcastMode.standard)
      Text("Enhanced Broadcasting").tag(
        Ldtx_Workspace_V4_TwitchBroadcastMode.enhancedBroadcasting)
      Text("Dual Format").tag(Ldtx_Workspace_V4_TwitchBroadcastMode.dualFormat)
    }
    Picker("Twitch Canvas", selection: twitchCanvasSelection) {
      Text("Landscape").tag(Ldtx_Workspace_V4_TwitchCanvas.landscape)
      Text("Portrait").tag(Ldtx_Workspace_V4_TwitchCanvas.portrait)
    }
    .disabled(twitchMode.usesEnhancedBroadcasting)
    presetPicker(
      "Maximum Video Tracks", value: twitchSettings.maximumVideoTracks,
      choices: Self.twitchMaximumVideoTrackChoices, label: { "\($0)" }
    )
    .disabled(!twitchMode.usesEnhancedBroadcasting)
    if outputSettings.streamingChoice == .twitch {
      presetPicker(
        "Maximum Total Bit Rate", value: twitchSettings.maximumAggregateBitrateKbps,
        choices: Self.twitchMaximumAggregateBitrateChoices,
        label: { "\($0 / 1000) Mbps" }
      )
      .disabled(!twitchMode.usesEnhancedBroadcasting)
    }
    if let twitchBroadcast {
      twitchBroadcastStatus(twitchBroadcast)
    } else if twitchMode.usesEnhancedBroadcasting {
      Text(
        "Twitch chooses the tracks for this Mac when output starts. Dual Format adds the Portrait Canvas as vertical tracks."
      )
      .font(.caption).foregroundStyle(.secondary)
    }
    streamKeyPicker(
      "Twitch Stream Key", assignment: $appletData.twitchStreamKeyIDs[externalID],
      candidates: appletData.twitchStreamKeyConfigurations.map { ($0.id, $0.name) },
      select: selectTwitchStreamKey)
    if let twitchStreamKeyLoadError {
      Text(twitchStreamKeyLoadError).font(.caption).foregroundStyle(.red)
    } else if appletData.twitchStreamKeyConfigurations.isEmpty {
      Text("No Twitch stream keys. Add stream keys in Settings.")
        .font(.caption).foregroundStyle(.secondary)
    }
    Button("Edit Twitch Stream Keys in Settings…") { openStreamKeySettings(.twitch) }
  }

  /// What Twitch asked for and LDTX sends: each track's size, frame rate and bit rate, and the
  /// track and bit rate limits.
  private func twitchBroadcastStatus(_ summary: TwitchEnhancedBroadcastingSummary) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ForEach(Array(summary.tracks.enumerated()), id: \.offset) { _, track in
        LabeledContent(track.isPortrait ? "Portrait" : "Landscape") {
          Text(
            "\(track.width)×\(track.height) \(track.frameRate) fps \(WorkspaceBitRateText.megabits(track.bitRate))"
          )
          .monospacedDigit()
        }
      }
      LabeledContent("Video Tracks") {
        Text(
          "\(summary.tracks.count) (maximum \(summary.maximumVideoTracks.map(String.init) ?? "Auto"))"
        )
      }
      LabeledContent("Total Bit Rate") {
        Text(
          "\(WorkspaceBitRateText.megabits(summary.aggregateBitRate)) (maximum \(summary.maximumAggregateBitrateKbps.map { WorkspaceBitRateText.megabits($0 * 1000) } ?? "Auto"))"
        )
      }
      LabeledContent("VOD Audio") {
        Text(summary.vodAudioBitRate.map { "Separate track, \($0 / 1000) kbps" } ?? "Live audio")
          .monospacedDigit()
      }
    }
    .font(.caption)
    .accessibilityElement(children: .combine)
  }

  /// A menu of presets with the unset value (`nil`) first. A saved value outside the presets is
  /// shown as a disabled item, like an unavailable stream key, until the user picks another.
  private func presetPicker(
    _ title: String, value: Binding<UInt32?>, choices: [UInt32], unsetTitle: String = "Auto",
    label: @escaping (UInt32) -> String
  ) -> some View {
    Picker(title, selection: value) {
      Text(unsetTitle).tag(UInt32?.none)
      ForEach(choices, id: \.self) { choice in
        Text(label(choice)).tag(Optional(choice))
      }
      if let saved = value.wrappedValue, !choices.contains(saved) {
        Text("\(label(saved)) (Custom)").tag(Optional(saved)).disabled(true)
      }
    }
  }

  private var customFieldsSheet: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("Custom Fields").font(.headline)
      customFieldControls
        .disabled(isOutputActive)
      HStack {
        Spacer()
        Button("Done") { showsCustomFields = false }
          .keyboardShortcut(.cancelAction)
      }
    }
    .padding(20)
    .frame(width: 480)
  }

  private var customFieldControls: some View {
    let fields = recording.wrappedValue.customFields
    return VStack(alignment: .leading, spacing: 12) {
      if !fields.isEmpty {
        ScrollView {
          VStack(spacing: 8) {
            ForEach(fields.keys.sorted(), id: \.self) { key in
              HStack {
                Text(key).lineLimit(1).truncationMode(.head)
                  .frame(width: 196, alignment: .leading).help(key)
                TextField("Value", text: Binding(recording.customFields[key]) ?? .constant(""))
                  .labelsHidden()
                  .accessibilityLabel(key)
                  .groupsWorkspaceEdits()
                Button("Remove", systemImage: "minus", role: .destructive) {
                  recording.wrappedValue.customFields.removeValue(forKey: key)
                }
                .labelStyle(.iconOnly)
                .accessibilityLabel("Remove \(key)")
              }
            }
          }
          .padding(4)
        }
        .frame(height: min(240, CGFloat(fields.count) * 36 + 8))
        Divider()
      }
      HStack {
        TextField("Key", text: $newCustomFieldKey)
          .labelsHidden()
          .onSubmit(addCustomField)
        Button("Add Field", action: addCustomField)
          .disabled(newCustomFieldKey.isEmpty || fields[newCustomFieldKey] != nil)
      }
    }
    .textFieldStyle(.roundedBorder)
  }

  private func addCustomField() {
    guard !isOutputActive, !newCustomFieldKey.isEmpty,
      recording.wrappedValue.customFields[newCustomFieldKey] == nil
    else { return }
    recording.wrappedValue.customFields[newCustomFieldKey] = ""
    newCustomFieldKey = ""
  }

  /// A plain dropdown bound to the saved assignment. A saved ID without a configuration is
  /// listed as an unavailable, unselectable item, so it stays visible and is not rewritten
  /// until the user picks another stream key or None.
  private func streamKeyPicker(_ title: String, assignment: Binding<String?>) -> some View {
    streamKeyPicker(
      title, assignment: assignment,
      candidates: appletData.youtubeStreamKeyConfigurations.map { ($0.id, $0.name) },
      select: selectStreamKey)
  }

  private func streamKeyPicker(
    _ title: String, assignment: Binding<String?>, candidates: [(id: String, name: String)],
    select: @escaping (String?, Binding<String?>) throws -> Void
  ) -> some View {
    Picker(
      title,
      selection: Binding(
        get: { assignment.wrappedValue },
        set: { selected in
          do { try select(selected, assignment) } catch { reportError(error) }
        })
    ) {
      Text("None").tag(String?.none)
      ForEach(candidates, id: \.id) { candidate in
        Text(candidate.name).tag(Optional(candidate.id))
      }
      if let assigned = assignment.wrappedValue,
        !candidates.contains(where: { $0.id == assigned })
      {
        Text("Unavailable").tag(Optional(assigned)).disabled(true)
      }
    }
    .pickerStyle(.menu)
  }

  private func openStreamKeySettings(_ service: StreamKeysSettingsService) {
    UserDefaults.standard.set(service.rawValue, forKey: StreamKeysSettingsService.defaultsKey)
    UserDefaults.standard.set(
      ApplicationSettingsTab.streamKeys.rawValue, forKey: ApplicationSettingsTab.defaultsKey)
    openSettings()
  }

  private func refreshStreamKeys() {
    do {
      _ = try appletData.loadYouTubeStreamKeyConfigurations()
      streamKeyLoadError = nil
    } catch {
      streamKeyLoadError = error.localizedDescription
      reportError(error)
    }
    do {
      _ = try appletData.loadTwitchStreamKeyConfigurations()
      twitchStreamKeyLoadError = nil
    } catch {
      twitchStreamKeyLoadError = error.localizedDescription
      reportError(error)
    }
  }

  func selectStreamKey(_ selected: String?, assignment: Binding<String?>) throws {
    guard !isOutputActive else {
      throw WorkspaceSelectionError(message: "Stop output before changing a stream key.")
    }
    if selected != nil { _ = try appletData.loadYouTubeStreamKeyConfigurations() }
    guard
      selected == nil
        || appletData.youtubeStreamKeyConfigurations.contains(where: { $0.id == selected })
    else {
      throw WorkspaceSelectionError(message: "The selected stream key no longer exists.")
    }
    assignment.wrappedValue = selected
  }

  func selectTwitchStreamKey(_ selected: String?, assignment: Binding<String?>) throws {
    guard !isOutputActive else {
      throw WorkspaceSelectionError(message: "Stop output before changing a stream key.")
    }
    if selected != nil { _ = try appletData.loadTwitchStreamKeyConfigurations() }
    guard
      selected == nil
        || appletData.twitchStreamKeyConfigurations.contains(where: { $0.id == selected })
    else {
      throw WorkspaceSelectionError(message: "The selected stream key no longer exists.")
    }
    assignment.wrappedValue = selected
  }
}

private struct RecordingFolderPicker: View {
  let path: String?
  let select: (URL?) -> Void
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.workspaceReportError) private var reportError
  @State private var isImporting = false

  var body: some View {
    HStack {
      Button {
        isImporting = true
      } label: {
        Text(path ?? String(localized: "(Default)"))
          .lineLimit(1).truncationMode(.middle)
      }
      .accessibilityLabel("Recording Folder")
      if path != nil {
        Button("Use Default", systemImage: "xmark.circle") { select(nil) }
          .labelStyle(.iconOnly)
      }
    }
    .fileImporter(isPresented: $isImporting, allowedContentTypes: [.folder]) { result in
      guard isEnabled else { return }
      do { select(try result.get()) } catch { reportError(error) }
    }
  }
}

#if DEBUG
  import Security

  @MainActor
  private enum WorkspaceOutputInspectorPreviewFixtures {
    static func makeStore(isOutputActive: Bool = false) -> WorkspaceDocument {
      let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
      var outputSettings = Ldtx_Workspace_V4_WorkspaceOutputSettingsV4()
      outputSettings.recordingEnabled = true
      outputSettings.recordingSettings = .with {
        $0.recordsLandscape = true
        $0.recordsPortrait = true
        $0.customFields = ["game": "Pokémon UNITE", "player": "Preview Player"]
      }
      outputSettings.youtubeSettings = .with { $0.ingestMode = .dualRtmps }
      return WorkspaceDocument(
        definition: definition, preferences: .init(), isOutputActive: isOutputActive,
        outputSettings: outputSettings)
    }

    static func makeAppletData() -> WorkspaceAppletData {
      WorkspaceAppletData(
        userDefaults: UserDefaults(suiteName: "WorkspaceOutputInspectorPreview.\(UUID())")!,
        streamKeyKeychainOperations: DataProtectionKeychainItem.Operations(
          copyMatching: { _, _ in errSecItemNotFound },
          add: { _, _ in errSecSuccess },
          update: { _, _ in errSecItemNotFound },
          delete: { _ in errSecItemNotFound }))
    }
  }

  #Preview("Output Settings") {
    @Previewable @State var document = WorkspaceOutputInspectorPreviewFixtures.makeStore()
    @Previewable @State var appletData = WorkspaceOutputInspectorPreviewFixtures.makeAppletData()

    @Bindable var boundStore = document
    WorkspaceOutputInspector(
      outputSettings: boundStore.editingBinding(\.outputSettings, undoManager: nil),
      canvasConfiguration: boundStore.editingBinding(
        \.definition.canvasConfiguration, undoManager: nil
      ).defaulting(to: .init()),
      externalID: UUID(),
      isOutputActive: document.isOutputActive, appletData: appletData,
      reportError: { _ in }
    )
    .frame(width: 480, height: 640)
  }

  #Preview("Output Active") {
    @Previewable @State var document = WorkspaceOutputInspectorPreviewFixtures.makeStore(
      isOutputActive: true)
    @Previewable @State var appletData = WorkspaceOutputInspectorPreviewFixtures.makeAppletData()

    @Bindable var boundStore = document
    WorkspaceOutputInspector(
      outputSettings: boundStore.editingBinding(\.outputSettings, undoManager: nil),
      canvasConfiguration: boundStore.editingBinding(
        \.definition.canvasConfiguration, undoManager: nil
      ).defaulting(to: .init()),
      externalID: UUID(),
      isOutputActive: document.isOutputActive, appletData: appletData,
      reportError: { _ in }
    )
    .frame(width: 480, height: 640)
  }
#endif
