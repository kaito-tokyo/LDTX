// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

struct ClockInspector: View {
  @Environment(\.undoManager) private var undoManager
  let document: WorkspaceDocument
  let appletData: WorkspaceAppletData
  let internalID: Int64

  var body: some View {
    Form {
      // Disable the controls rather than the Form, which would also stop the Form from scrolling.
      Group {
        VideoComponentProgramLayers(
          document: document, appletData: appletData, componentID: internalID)
        formContent
        WorkspaceResourceDeleteButton(
          document: document, kind: .videoComponent, id: internalID)
      }
      .disabled(isRecording || document.isClosed)
    }
    .formStyle(.grouped)
  }

  @ViewBuilder
  private var formContent: some View {
    if let component {
      Section("Clock") {
        TextField(
          "Name",
          text: componentBinding(\.displayName, initial: component.displayName).defaulting(to: "")
        )
        .groupsWorkspaceEdits()
        .disabled(isRecording)
        numericField(
          "Font Size", value: rationalBinding(\.fontSize, initial: component.fontSize))
        Toggle(
          "Show Date",
          isOn: componentBinding(\.showsDate, initial: component.showsDate).defaulting(to: false))
        Toggle(
          "Show Seconds",
          isOn: componentBinding(\.showsSeconds, initial: component.showsSeconds).defaulting(
            to: false))
        Toggle(
          "24-Hour Time",
          isOn: componentBinding(\.uses24HourTime, initial: component.uses24HourTime).defaulting(
            to: false))
        Toggle("Use Fixed UTC Offset", isOn: hasUtcOffsetBinding)
        if component.utcOffsetMinutes != nil {
          LabeledContent("UTC Offset (minutes)") {
            TextField("Minutes", value: utcOffsetBinding, format: .number)
              .groupsWorkspaceEdits()
              .multilineTextAlignment(.trailing)
              .frame(width: 90)
          }
        }
        ColorPicker(
          "Foreground Color",
          selection: colorBinding(\.foregroundExtendedSrgbColor), supportsOpacity: true)
      }
      Section("Text Outlines") {
        ForEach(component.outlines.indices, id: \.self) { index in
          VStack(alignment: .leading) {
            Text("Outline \(index + 1)").font(.headline)
            ColorPicker(
              "Color", selection: outlineColorBinding(at: index, undoManager: undoManager),
              supportsOpacity: true
            )
            .accessibilityLabel("Outline \(index + 1) Color")
            ClockOutlineWidthField(
              number: index + 1,
              value: outlineBinding(
                at: index, \.thickness, initial: component.outlines[index].thickness,
                undoManager: undoManager
              ).defaulting(to: .init()))
            HStack {
              Spacer()
              Button("Remove Outline", role: .destructive) {
                removeOutline(at: index, undoManager: undoManager)
              }
              .accessibilityLabel("Remove Outline \(index + 1)")
            }
          }
        }
        // Membership changes discard row-local drafts and focus, including through Undo/Redo.
        .id(component.outlines.count)
        Button("Add Outline", systemImage: "plus") {
          addOutline(undoManager: undoManager)
        }
        .disabled(component.outlines.count >= 2)
        Text(
          "Up to two outlines, ordered from back to front. New widths must be from 0 to 64 pixels."
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    } else {
      Section("Clock") {
        Text("This item is no longer present in the Workspace.")
          .foregroundStyle(.secondary)
      }
    }

  }

  func outlineBinding<Value>(
    at index: Int, _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_ClockTextOutline, Value>,
    initial: Value, undoManager: UndoManager?
  ) -> Binding<Value> {
    Binding(
      get: {
        guard let component, component.outlines.indices.contains(index) else { return initial }
        return component.outlines[index][keyPath: keyPath]
      },
      set: { next in
        editOutlines(undoManager: undoManager) { outlines in
          guard outlines.indices.contains(index) else { return }
          outlines[index][keyPath: keyPath] = next
        }
      })
  }

  func outlineColorBinding(at index: Int, undoManager: UndoManager?) -> Binding<Color> {
    let binding = outlineBinding(
      at: index, \.extendedSrgbColor, initial: .init(), undoManager: undoManager)
    return Binding(
      get: { binding.wrappedValue?.extendedSRGBSwiftUIColor ?? .clear },
      set: { next in
        guard let color = Ldtx_Workspace_V4_Color(extendedSRGBSwiftUIColor: next) else { return }
        binding.wrappedValue = color
      })
  }

  func addOutline(undoManager: UndoManager?) {
    editOutlines(undoManager: undoManager) { outlines in
      guard outlines.count < 2 else { return }
      outlines.append(
        .with {
          $0.thickness = .with { $0.set(num: 1, den: 1) }
          $0.extendedSrgbColor = .with { $0.alpha = 1 }
        })
    }
  }

  func removeOutline(at index: Int, undoManager: UndoManager?) {
    editOutlines(undoManager: undoManager) { outlines in
      guard outlines.indices.contains(index) else { return }
      outlines.remove(at: index)
    }
  }

  private func editOutlines(
    undoManager: UndoManager?,
    _ mutation: (inout [Ldtx_Workspace_V4_ClockTextOutline]) -> Void
  ) {
    edit(undoManager: undoManager) { value in
      mutation(&value.outlines)
    }
  }

  private var component: Ldtx_Workspace_V4_ClockComponent? {
    document.videoComponent(internalID)
  }

  private var isRecording: Bool { document.isOutputActive }

  private func componentBinding<Value>(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_ClockComponent, Value>, initial: Value
  ) -> Binding<Value> {
    document.videoComponentBinding(
      internalID, keyPath, fallback: initial, undoManager: undoManager)
  }

  private func rationalBinding(
    _ keyPath: WritableKeyPath<Ldtx_Workspace_V4_ClockComponent, Ldtx_Workspace_V4_Rational32?>,
    initial: Ldtx_Workspace_V4_Rational32?
  ) -> Binding<Ldtx_Workspace_V4_Rational32> {
    componentBinding(keyPath, initial: initial).defaulting(to: .with { $0.set(num: 48, den: 1) })
  }

  private func colorBinding(
    _ colorKeyPath: WritableKeyPath<Ldtx_Workspace_V4_ClockComponent, Ldtx_Workspace_V4_Color?>
  ) -> Binding<Color> {
    document.videoComponentColorBinding(
      internalID, colorKeyPath, fallback: .clear, undoManager: undoManager)
  }

  private var hasUtcOffsetBinding: Binding<Bool> {
    Binding(
      get: { component?.utcOffsetMinutes != nil },
      set: { enabled in
        edit(undoManager: undoManager) { value in
          if enabled { value.utcOffsetMinutes = 0 } else { value.utcOffsetMinutes = nil }
        }
      }
    )
  }

  private var utcOffsetBinding: Binding<Int32> {
    Binding(
      get: { component?.utcOffsetMinutes ?? 0 },
      set: { next in
        edit(undoManager: undoManager) { value in
          value.utcOffsetMinutes = next
        }
      }
    )
  }

  private func numericField(_ title: String, value: Binding<Ldtx_Workspace_V4_Rational32>)
    -> some View
  {
    LabeledContent(title) {
      TextField(title, value: value, format: RationalFormatStyle())
        .groupsWorkspaceEdits()
        .labelsHidden()
        .multilineTextAlignment(.trailing).frame(width: 90).disabled(isRecording)
    }
  }
  /// Applies `mutation` to this Clock as one Undo step.
  private func edit(
    undoManager: UndoManager?, _ mutation: (inout Ldtx_Workspace_V4_ClockComponent) -> Void
  ) {
    document.editVideoComponent(internalID, undoManager: undoManager, mutation)
  }

}

/// The renderer caps outlines at 64 pixels. Preserve older saved values until edited.
private struct ClockOutlineWidthField: View {
  let number: Int
  @Binding var value: Ldtx_Workspace_V4_Rational32
  @State private var draft = ""
  @State private var hasInvalidDraft = false
  @FocusState private var isFocused: Bool
  @Environment(\.workspaceEditGroup) private var editGroup
  @State private var editOwner = UUID()

  var body: some View {
    LabeledContent("Width (pixels)") {
      TextField(
        "Width (pixels)",
        text: Binding(
          get: { draft },
          set: { text in
            draft = text
            guard let parsed = try? RationalParseStrategy().parse(text),
              (0...64).contains(parsed.double)
            else {
              hasInvalidDraft = true
              return
            }
            hasInvalidDraft = false
            value = parsed
          })
      )
      .labelsHidden()
      .accessibilityLabel("Outline \(number) Width in Pixels")
      .multilineTextAlignment(.trailing)
      .frame(width: 90)
      .focused($isFocused)
      // Typing a width is one Undo step.
      .onChange(of: isFocused) { _, focused in
        editGroup?.continuousEditChanged(focused, owner: editOwner)
      }
      .onDisappear { editGroup?.endContinuousEdit(editOwner) }
    }
    .onChange(of: value, initial: true) { _, next in
      guard !isFocused || !hasInvalidDraft else { return }
      // Preserve valid typing such as "3." while following external Undo/Redo.
      if !isFocused || (try? RationalParseStrategy().parse(draft)) != next {
        draft = RationalFormatStyle().format(next)
      }
    }
    if hasInvalidDraft {
      Text("Enter a width from 0 to 64 pixels. The last accepted width is unchanged.")
        .font(.caption).foregroundStyle(.secondary)
    } else if value.double > 64 {
      Text("This saved width renders at 64 pixels. Enter 0–64 to change it.")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
}
