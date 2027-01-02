// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// Lists the Workspace's persistent failures between the preview and the
/// Content editor picker. It takes no space when there are no issues.
struct WorkspaceIssueList: View {
  let issues: [WorkspaceIssue]
  let select: (WorkspaceInspectorSelector) -> Void

  var body: some View {
    if !issues.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(issues) { issue in
          if let selector = issue.selector {
            Button {
              select(selector)
            } label: {
              WorkspaceIssueRow(issue: issue)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Shows it in the Inspector"))
          } else {
            WorkspaceIssueRow(issue: issue)
              .accessibilityElement(children: .combine)
          }
        }
      }
      .padding(.horizontal, 8)
      .padding(.top, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(Text("Issues"))
    }
  }
}

private struct WorkspaceIssueRow: View {
  let issue: WorkspaceIssue

  var body: some View {
    Label {
      // Subject and message wrap instead of widening the Content pane.
      (Text(issue.subject).fontWeight(.semibold) + Text(" — ") + Text(issue.message))
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.leading)
    } icon: {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(issue.severity == .error ? Color.red : Color.yellow)
        .accessibilityLabel(issue.severity == .error ? Text("Error") : Text("Warning"))
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .contentShape(Rectangle())
  }
}

/// Announces error issues as they appear, for users who cannot see the list.
struct WorkspaceIssueAnnouncer: ViewModifier {
  let issues: [WorkspaceIssue]

  func body(content: Content) -> some View {
    content.onChange(of: issues) { previous, current in
      let known = Set(previous.map(\.id))
      for issue in current where issue.severity == .error && !known.contains(issue.id) {
        AccessibilityNotification.Announcement("\(issue.subject): \(issue.message)").post()
      }
    }
  }
}
