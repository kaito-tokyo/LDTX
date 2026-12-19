// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXRichText
import LDTXVariableMacro
import LDTXWorkspaceAppletModel
import SwiftUI

struct DynamicTextInspector: View {
  @Environment(\.undoManager) private var undoManager
  let stateService: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  @State private var editorError: String?

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          stateService: stateService, appletData: appletData, componentID: internalID)
        if let component {
          Section("Dynamic Text") {
            TextField("Name", text: binding(\.displayName, fallback: component.displayName ?? ""))
              .groupsWorkspaceEdits()
            LabeledContent("Width") {
              TextField(
                "Width", value: binding(\.width, fallback: component.width ?? .init()),
                format: RationalFormatStyle()
              )
              .groupsWorkspaceEdits()
            }
            LabeledContent("Height") {
              TextField(
                "Height", value: binding(\.height, fallback: component.height ?? .init()),
                format: RationalFormatStyle()
              )
              .groupsWorkspaceEdits()
            }
            if let rtfd = component.rtfdDocument,
              let document = try? LDTXRichTextDocument(rtfd: rtfd)
            {
              let keys = [LDTXVariableKey: String](definition: stateService.workspaceDefinition)
                .keys
                .sorted {
                  $0.path < $1.path
                }.map { LDTXVariableReference(id: $0.id, sel: $0.sel) }
              LDTXVariableMacroEditor(
                document: document,
                keys: keys,
                name: { key in
                  let name = stateService.workspaceDefinition.visions.first {
                    $0.internalID.map(String.init) == key.id
                  }?.displayName
                  return "\(name ?? key.id) — \(key.sel)"
                },
                onDocumentChange: {
                  documentBinding(fallback: document).wrappedValue = $0
                  editorError = nil
                },
                onError: { editorError = $0.localizedDescription }
              )
              .id(internalID)
              .frame(minHeight: 120)
              Text(
                keys.isEmpty
                  ? "Add a Vision to make variables available."
                  : "Right-click the text to insert a variable. Click a variable to replace it."
              )
              .font(.caption).foregroundStyle(.secondary)
            } else {
              Text("This rich text document is invalid or unsupported.").foregroundStyle(
                .secondary)
            }
            Text("Variables update automatically after saving the Workspace.")
              .font(.caption).foregroundStyle(.secondary)
            if let editorError { Text(editorError).foregroundStyle(.red) }
          }
        } else {
          Text("This item is no longer present in the Workspace.")
        }
        WorkspaceResourceDeleteButton(
          stateService: stateService, kind: .videoComponent, id: internalID)
      }
      .disabled(stateService.isOutputActive)
    }
    .formStyle(.grouped)
  }

  private var component: Ldtx_Workspace_V4_DynamicTextComponent? {
    stateService.workspaceDefinition.videoComponents.first { $0.internalID == internalID }.flatMap {
      guard case .dynamicText(let text) = $0.videoComponent else { return nil }
      return text
    }
  }

  private func binding<T>(
    _ key: WritableKeyPath<Ldtx_Workspace_V4_DynamicTextComponent, T?>, fallback: T
  ) -> Binding<T> {
    Binding(
      get: { component?[keyPath: key] ?? fallback },
      set: { next in
        guard !stateService.isOutputActive,
          let index = stateService.workspaceDefinition.videoComponents.firstIndex(where: {
            $0.internalID == internalID
          }),
          var value = component
        else { return }
        value[keyPath: key] = next
        stateService.editWorkspace(undoManager: undoManager) { workspace in
          workspace.definition.videoComponents[index].videoComponent = .dynamicText(value)
        }
      })
  }

  private func documentBinding(fallback: LDTXRichTextDocument) -> Binding<
    LDTXRichTextDocument
  > {
    Binding(
      get: {
        component?.rtfdDocument.flatMap { try? LDTXRichTextDocument(rtfd: $0) } ?? fallback
      },
      set: { next in
        guard !stateService.isOutputActive, var value = component,
          let index = stateService.workspaceDefinition.videoComponents.firstIndex(where: {
            $0.internalID == internalID
          })
        else { return }
        value.rtfdDocument = next.rtfd
        stateService.editWorkspace(undoManager: undoManager) { workspace in
          workspace.definition.videoComponents[index].videoComponent = .dynamicText(value)
        }
      })
  }
}
