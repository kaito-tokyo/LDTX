// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import SwiftUI

struct ScreenCaptureVideoInspector: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64
  let runtimeActions: () -> (any WorkspaceRuntimeActions)?
  @State private var pickerBusy = false
  private typealias Screen = Ldtx_Workspace_V4_ScreenCaptureVideoComponent

  var body: some View {
    Form {
      switch document.workspaceDefinition.videoComponents.first(where: {
        $0.internalID == internalID
      })?.videoComponent {
      case .screenCaptureVideo(let component):
        VideoComponentProgramLayers(
          document: document, appletData: appletData, componentID: internalID)
        settings(component, title: "Screen Capture Video")
        capture(name: component.displayName ?? "Screen Capture Video")
        WorkspaceResourceDeleteButton(document: document, kind: .videoComponent, id: internalID)
      default:
        Text("This item is no longer present in the Workspace.").foregroundStyle(.secondary)
      }
    }
    .formStyle(.grouped)
  }

  func binding<
    Component: WorkspaceScreenCaptureVideo & WorkspaceVideoComponentCase, Value: Equatable
  >(
    _ key: WritableKeyPath<Component, Value?>, default fallback: Value, undoManager: UndoManager?
  ) -> Binding<Value> {
    document.videoComponentBinding(internalID, key, fallback: nil, undoManager: undoManager)
      .defaulting(to: fallback)
  }

  func automaticSize(undoManager: UndoManager?) -> Binding<Bool> {
    Binding(
      get: { [weak document, internalID] in
        document?.videoComponent(internalID, as: Screen.self)?.usesAutomaticSize ?? true
      },
      set: { [weak document, internalID] automatic in
        document?.editVideoComponent(internalID, as: Screen.self, undoManager: undoManager) {
          screen in
          guard automatic != screen.usesAutomaticSize else { return }
          screen.width = automatic ? nil : 1920
          screen.height = automatic ? nil : 1080
        }
      })
  }

  private func settings(_ component: Screen, title: LocalizedStringKey) -> some View {
    let hidden = binding(\Screen.hidesCursor, default: false, undoManager: undoManager)
    return Section(title) {
      TextField(
        "Name", text: binding(\Screen.displayName, default: "", undoManager: undoManager)
      )
      .groupsWorkspaceEdits()
      WorkspaceChoicePicker(
        String(localized: "Capture Size"), id: "screenCaptureSize",
        selection: automaticSize(undoManager: undoManager),
        options: [(true, String(localized: "Auto")), (false, String(localized: "Custom"))])
      if !component.usesAutomaticSize {
        LabeledContent("Width (px)") {
          IntegerField(
            "Width", value: binding(\Screen.width, default: 0, undoManager: undoManager)
          )
          .frame(width: 90).accessibilityIdentifier("screenCaptureWidth")
        }
        LabeledContent("Height (px)") {
          IntegerField(
            "Height", value: binding(\Screen.height, default: 0, undoManager: undoManager)
          )
          .frame(width: 90).accessibilityIdentifier("screenCaptureHeight")
        }
        if [component.width, component.height].contains(where: {
          ($0 ?? 0) == 0 || $0?.isMultiple(of: 2) != true
        }) {
          Text("Enter positive even numbers for width and height.").foregroundStyle(.red)
        }
      }
      Toggle(
        "Show Cursor",
        isOn: Binding(
          get: { !hidden.wrappedValue },
          set: { hidden.wrappedValue = !$0 })
      )
      .accessibilityIdentifier("screenCaptureShowCursor")
    }
    .disabled(document.isOutputActive || document.isClosed)
  }

  private func resolution(_ size: CGSize?) -> some View {
    LabeledContent(
      "Resolution", value: size.map { "\(Int($0.width)) × \(Int($0.height)) px" } ?? "—"
    )
    .accessibilityIdentifier("screenCaptureResolution")
  }

  @ViewBuilder
  private func capture(name: String) -> some View {
    let status = runtimeActions()?.screenCaptureStatus(internalID)
    Section("Capture") {
      if let status {
        let active =
          status.state == .capturing || status.state == .changingContent
          || status.state == .unavailable
        LabeledContent("Status") {
          switch status.state {
          case .unselected: Text("Not Selected")
          case .selecting: Text("Selecting…")
          case .starting: Text("Starting…")
          case .capturing: Text("Capturing")
          case .unavailable: Text("Content Unavailable")
          case .changingContent: Text("Capturing while selecting new content…")
          case .failed: Text("Capture Failed")
          }
        }
        .accessibilityIdentifier("screenCaptureStatus")
        resolution(active ? status.resolution : nil)
        ScreenCaptureTimingView(timing: status.timing)
        if let message = status.captureError {
          Text(message).foregroundStyle(.red)
        }
        if let error = status.selectionError, error != status.captureError {
          Text(error).foregroundStyle(.red)
        }
        Button(active ? "Change Content…" : "Select Content…") {
          [runtimeActions, internalID, busy = $pickerBusy] in
          busy.wrappedValue = runtimeActions()?.selectScreenContent(internalID) != true
        }
        .accessibilityLabel(active ? "Change content for \(name)" : "Select content for \(name)")
        .accessibilityIdentifier("selectScreenContent")
        .disabled(
          status.state == .selecting || status.state == .starting
            || status.state == .changingContent)
        if pickerBusy {
          Text("Finish the current screen selection and try again.").foregroundStyle(.secondary)
        }
        if active || status.state == .starting || status.state == .selecting {
          Button("Stop Capture") { [runtimeActions, internalID, busy = $pickerBusy] in
            busy.wrappedValue = false
            runtimeActions()?.stopScreenCapture(internalID)
          }
          .accessibilityLabel("Stop capture for \(name)")
          .accessibilityIdentifier("stopScreenCapture")
        }
      } else {
        resolution(nil)
        ScreenCaptureTimingView(timing: nil)
        Text("Save the Workspace before selecting content.").foregroundStyle(.secondary)
      }
    }
    .disabled(document.isClosed)
  }
}

/// The controller reports the installed policy. No display access or mode
/// selection is needed here, even when no Inspector was open during a change.
struct ScreenCaptureTimingView: View {
  let timing: ScreenCaptureTiming?

  var refreshRate: String {
    guard let timing else { return "—" }
    guard let range = timing.refreshRate else { return String(localized: "Unknown") }
    let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
    let low = range.lowerBound.formatted(format)
    let high = range.upperBound.formatted(format)
    return low == high ? "\(low) Hz" : "\(low)–\(high) Hz"
  }

  var quality: String {
    switch timing?.quality {
    case .optimal: String(localized: "Optimal")
    case .scheduled: String(localized: "Scheduled")
    case .buffered: String(localized: "Buffered")
    case .bestEffort: String(localized: "Best Effort")
    case nil: "—"
    }
  }

  private var explanation: LocalizedStringKey {
    switch timing?.quality {
    case .optimal: "The display refresh rate is an integer multiple of the canvas frame rate."
    case .scheduled: "Frames are selected according to the display and canvas timing."
    case .buffered:
      "Up to two frames are buffered to reduce frame loss. This adds about one frame of latency."
    case .bestEffort: "The latest available frame is used. Frame timing may be uneven."
    case nil: "Select content to see the active capture quality."
    }
  }

  @ViewBuilder private var badge: some View {
    switch timing?.quality {
    case .optimal: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .scheduled: Image(systemName: "clock.fill").foregroundStyle(.blue)
    case .buffered: Image(systemName: "square.stack.3d.up.fill").foregroundStyle(.orange)
    case .bestEffort: Image(systemName: "circle.fill").foregroundStyle(.secondary)
    case nil: EmptyView()
    }
  }

  var body: some View {
    LabeledContent("Refresh Rate", value: refreshRate)
      .accessibilityIdentifier("screenCaptureRefreshRate")
    LabeledContent("Capture Quality") {
      HStack(spacing: 5) {
        badge.accessibilityHidden(true)
        Text(quality)
      }
    }
    .help(explanation)
    .accessibilityHint(Text(explanation))
    .accessibilityIdentifier("screenCaptureQuality")
  }
}
