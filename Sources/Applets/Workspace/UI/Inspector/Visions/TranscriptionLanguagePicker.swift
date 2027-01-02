// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

struct TranscriptionLanguagePicker: View {
  @Binding var selection: String
  let locales: [String]
  @State private var presented = false
  @Environment(\.isEnabled) private var isEnabled

  var body: some View {
    LabeledContent("Language") {
      Button {
        presented = true
      } label: {
        HStack {
          Text(LiveTranscriptionVisionInspector.localizedName(selection)).lineLimit(1)
          Image(systemName: "chevron.down").accessibilityHidden(true)
        }
      }
      .accessibilityIdentifier("workspace.liveTranscription.language")
      .accessibilityLabel("Language")
      .modifier(
        WorkspaceChoiceActions(
          title: "Language", selection: $selection,
          options: locales.map { ($0, LiveTranscriptionVisionInspector.localizedName($0)) })
      )
      .popover(isPresented: $presented) {
        TranscriptionLanguageSearch(selection: selection, locales: locales) { choice in
          if isEnabled, let choice, choice != selection { selection = choice }
          presented = false
        }
      }
      .onChange(of: isEnabled) { if !isEnabled { presented = false } }
    }
  }
}

struct TranscriptionLanguageSearch: View {
  let selection: String
  let locales: [String]
  let finish: (String?) -> Void
  @State private var query = ""
  @State private var highlight: String?

  static func results(in locales: [String], query: String) -> [String] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return locales }
    var preferred: [String] = []
    var matches: [String] = []
    for id in locales {
      if id.caseInsensitiveCompare(term) == .orderedSame
        || id.lowercased().hasPrefix(term.lowercased() + "-")
      {
        preferred.append(id)
      } else if id.localizedCaseInsensitiveContains(term)
        || [Locale.current, Locale(identifier: "en"), Locale(identifier: id)].contains(where: {
          $0.localizedString(forIdentifier: id)?.localizedStandardContains(term) == true
        })
      {
        matches.append(id)
      }
    }
    return preferred + matches
  }

  var body: some View {
    let results = Self.results(in: locales, query: query)
    let current = highlight.flatMap { results.contains($0) ? $0 : nil } ?? results.first
    VStack(spacing: 8) {
      LanguageSearchField(
        changed: {
          query = $0
          highlight = nil
        },
        move: { offset in
          guard let current, let index = results.firstIndex(of: current) else { return }
          let next = index + offset
          if results.indices.contains(next) { highlight = results[next] }
        },
        submit: { if let current { finish(current) } },
        cancel: { finish(nil) }
      )
      .frame(height: 24)
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 2) {
            if results.isEmpty {
              Text("No matching languages").foregroundStyle(.secondary).padding()
            }
            ForEach(results, id: \.self) { id in
              Button {
                finish(id)
              } label: {
                HStack {
                  Text(LiveTranscriptionVisionInspector.localizedName(id))
                  Spacer()
                  if id == selection { Image(systemName: "checkmark") }
                }
                .padding(6)
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .background(
                current == id ? Color.accentColor.opacity(0.2) : .clear,
                in: RoundedRectangle(cornerRadius: 5)
              )
              .accessibilityAddTraits(current == id ? .isSelected : [])
            }
          }
        }
        .onChange(of: current, initial: true) { if let current { proxy.scrollTo(current) } }
      }
    }
    .padding(12)
    .frame(width: 320, height: 340)
    .onAppear { highlight = selection }
  }
}

/// Handle navigation as text commands so the input method gets first use of each key.
private struct LanguageSearchField: NSViewRepresentable {
  let changed: (String) -> Void
  let move: (Int) -> Void
  let submit: () -> Void
  let cancel: () -> Void

  func makeNSView(context: Context) -> Field {
    let field = Field()
    field.placeholderString = String(localized: "Search languages")
    field.setAccessibilityIdentifier("workspace.liveTranscription.language.search")
    field.delegate = field
    return field
  }

  func updateNSView(_ field: Field, context: Context) {
    field.actions = self
  }

  final class Field: NSSearchField, NSSearchFieldDelegate {
    var actions: LanguageSearchField?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      window?.makeFirstResponder(self)
    }

    func controlTextDidChange(_ notification: Notification) {
      actions?.changed(stringValue)
    }

    func control(
      _ control: NSControl, textView: NSTextView, doCommandBy command: Selector
    ) -> Bool {
      guard !textView.hasMarkedText(), let actions else { return false }
      switch command {
      case #selector(NSResponder.moveUp(_:)): actions.move(-1)
      case #selector(NSResponder.moveDown(_:)): actions.move(1)
      case #selector(NSResponder.insertNewline(_:)): actions.submit()
      case #selector(NSResponder.cancelOperation(_:)): actions.cancel()
      default: return false
      }
      return true
    }
  }
}
