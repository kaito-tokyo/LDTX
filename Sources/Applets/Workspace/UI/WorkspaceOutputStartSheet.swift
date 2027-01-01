// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

/// Bit rates as the output start sheet and the output Inspector show them.
enum WorkspaceBitRateText {
  static func megabits(_ bitsPerSecond: Int) -> String {
    (Double(bitsPerSecond) / 1_000_000).formatted(.number.precision(.fractionLength(0...1)))
      + " Mbps"
  }
}

/// Present the requested output command or the Enhanced Broadcasting plan in one sheet.
private struct WorkspaceOutputStartSheet: ViewModifier {
  let document: WorkspaceDocument
  let respond: (WorkspaceOutputDialog, Bool) -> Void

  func body(content: Content) -> some View {
    content
      .sheet(
        isPresented: Binding(
          get: { document.outputDialog != nil || document.pendingOutputStart != nil },
          set: { _ in })
      ) {
        if let dialog = document.outputDialog {
          WorkspaceOutputDialogView(dialog: dialog, document: document, respond: respond)
            .id(dialog.id)
            .interactiveDismissDisabled()
        } else if let plan = document.pendingOutputStart {
          WorkspaceOutputStartPlanView(
            plan: plan,
            start: { document.resolveOutputStart(plan, proceed: true) },
            cancel: { document.resolveOutputStart(plan, proceed: false) }
          )
          .id(plan.id)
          .interactiveDismissDisabled()
        }
      }
  }
}

struct WorkspaceOutputStartPlanView: View {
  let plan: OutputStartPlan
  let start: () -> Void
  let cancel: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(plan.title).font(.headline)
      if let warning = plan.warning {
        Label {
          Text(Self.warningText(warning, link: plan.warningLink))
        } icon: {
          Image(systemName: "exclamationmark.triangle.fill")
        }
        .symbolRenderingMode(.multicolor)
        .fixedSize(horizontal: false, vertical: true)
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
        GridRow {
          Text("Destination")
          Text("Canvas")
          Text("Size")
          Text("Frame Rate").gridColumnAlignment(.trailing)
          Text("Bit Rate").gridColumnAlignment(.trailing)
          Text("Encode")
        }
        .font(.caption).foregroundStyle(.secondary)
        Divider()
        ForEach(Array(plan.streams.enumerated()), id: \.offset) { _, stream in
          GridRow {
            switch stream.destination {
            case .twitch: Text("Twitch")
            case .youtube: Text("YouTube")
            case .recording: Text("Recording")
            }
            Text(stream.isPortrait ? "Portrait" : "Landscape")
            Text(verbatim: "\(stream.width)×\(stream.height)")
            Text("\(stream.frameRate) fps")
            Text(WorkspaceBitRateText.megabits(stream.bitRate))
            Text(stream.sharesTwitchTrack ? "Twitch track" : "Own")
              .foregroundStyle(stream.sharesTwitchTrack ? .secondary : .primary)
          }
          .monospacedDigit()
        }
      }
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
        GridRow {
          Text("Upload")
          Text("\(WorkspaceBitRateText.megabits(plan.uploadBitRate)) including audio")
            .monospacedDigit()
        }
        GridRow {
          Text("Encoding")
          Text(
            "\(plan.encodeCount) H.264 encodes, \(Self.megapixels(plan.encoderPixelRate)) Mpx/s"
          )
          .monospacedDigit()
        }
      }
      .font(.callout)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        Button("Start", action: start).keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(minWidth: 520)
  }

  /// The warning with its link text, such as Twitch's "Click here", opening the link.
  static func warningText(_ warning: String, link: OutputStartPlan.Link?) -> AttributedString {
    var text = AttributedString(warning)
    if let link, let range = text.range(of: link.text) {
      text[range].link = link.url
    }
    return text
  }

  static func megapixels(_ pixelsPerSecond: Int) -> String {
    (Double(pixelsPerSecond) / 1_000_000).formatted(.number.precision(.fractionLength(0)))
  }
}

extension View {
  public func workspaceOutputStartSheet(
    document: WorkspaceDocument, respond: @escaping (WorkspaceOutputDialog, Bool) -> Void
  ) -> some View {
    modifier(WorkspaceOutputStartSheet(document: document, respond: respond))
  }
}
