// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import UniformTypeIdentifiers

/// Chooses one file for a Workspace resource, such as a Vision model or an image.
struct ModelPathPicker: View {
  @Binding var fileURL: URL?
  var placeholderString: LocalizedStringResource = "Choose Model…"
  var accessibilityLabel: LocalizedStringResource = "Model"
  var allowedContentTypes: [UTType] = [
    UTType(filenameExtension: "mlmodel") ?? .data,
    UTType(filenameExtension: "mlpackage", conformingTo: .package) ?? .package,
  ]
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.workspaceReportError) private var reportError
  @State private var isImporting = false

  var body: some View {
    HStack {
      Button {
        isImporting = true
      } label: {
        if let fileURL {
          Text(fileURL.lastPathComponent).lineLimit(1).truncationMode(.middle)
        } else {
          Text(String(localized: placeholderString))
        }
      }
      .accessibilityLabel("Choose \(String(localized: accessibilityLabel))…")
      .accessibilityValue(fileURL?.lastPathComponent ?? String(localized: "None"))
      if fileURL != nil {
        Button("Clear", systemImage: "xmark.circle") { fileURL = nil }
          .labelStyle(.iconOnly)
          .accessibilityLabel("Clear \(String(localized: accessibilityLabel))")
      }
    }
    .fileImporter(
      isPresented: $isImporting,
      allowedContentTypes: allowedContentTypes
    ) { result in
      guard isEnabled else { return }
      do { fileURL = try result.get() } catch { reportError(error) }
    }
  }
}
