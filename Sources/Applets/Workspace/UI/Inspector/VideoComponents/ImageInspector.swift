// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI
import UniformTypeIdentifiers

/// Edits an Image Video Component: its name and the image it shows.
///
/// Choosing an image assigns a new image ID at once, like choosing a Vision model; the Program
/// shows the image after the Workspace is saved.
struct ImageInspector: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  /// The image types an Image accepts, matching the extensions saving accepts.
  static let allowedContentTypes: [UTType] = WorkspaceImageFiles.pathExtensions.sorted()
    .compactMap { UTType(filenameExtension: $0) }

  var body: some View {
    Form {
      VideoComponentProgramLayers(
        document: document, appletData: appletData, componentID: internalID)
      formContent
      WorkspaceResourceDeleteButton(
        document: document, kind: .videoComponent, id: internalID)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    Section("Image") {
      if component != nil {
        Group {
          TextField("Name", text: nameBinding)
          LabeledContent("Image") {
            ModelPathPicker(
              fileURL: imageURLBinding, placeholderString: "Choose Image…",
              accessibilityLabel: "Image", allowedContentTypes: Self.allowedContentTypes)
          }
        }
        .disabled(document.isOutputActive)
      } else {
        Text("This item is no longer present in the Workspace.")
          .foregroundStyle(.secondary)
      }
    }
  }

  private var component: Ldtx_Workspace_V4_ImageComponent? {
    document.videoComponent(internalID)
  }

  private var imageURLBinding: Binding<URL?> {
    Binding(
      get: { component.flatMap { WorkspaceImageFiles.imageURL(for: $0, in: document.images) } },
      set: { document.setImageURL($0, for: internalID, undoManager: undoManager) })
  }

  private var nameBinding: Binding<String> {
    document.videoComponentBinding(
      internalID, \Ldtx_Workspace_V4_ImageComponent.displayName, fallback: nil,
      undoManager: undoManager
    ).defaulting(to: "")
  }
}
