// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// The native menu and its direct actions use the same choices and setter.
struct WorkspaceChoicePicker<Choice: Hashable>: View {
  let title: String
  let identifier: String
  let selection: Binding<Choice>
  let options: [(Choice, String)]
  let accessibilityTitle: String?
  var placeholder: (Choice, String)?
  var unavailable: ((Choice) -> String)?

  var body: some View {
    let actions = WorkspaceChoiceActions(
      title: accessibilityTitle ?? title, selection: selection, options: options)
    let labels = actions.optionLabels
    Picker(title, selection: selection) {
      if let placeholder {
        Text(placeholder.1).tag(placeholder.0).disabled(true)
      }
      ForEach(options, id: \.0) { option in
        Text(option.1)
          .accessibilityLabel(labels[option.0] ?? option.1)
          .tag(option.0)
      }
      if let unavailable, !options.contains(where: { $0.0 == selection.wrappedValue }),
        placeholder?.0 != selection.wrappedValue
      {
        Text(unavailable(selection.wrappedValue)).tag(selection.wrappedValue).disabled(true)
      }
    }
    .accessibilityIdentifier(identifier)
    .accessibilityLabel(accessibilityTitle ?? title)
    .modifier(actions)
  }

  init(
    _ title: String, id: String, selection: Binding<Choice>, options: [(Choice, String)],
    placeholder: (Choice, String)? = nil, unavailable: ((Choice) -> String)? = nil,
    accessibilityTitle: String? = nil
  ) {
    self.title = title
    self.identifier = id
    self.selection = selection
    self.options = options
    self.accessibilityTitle = accessibilityTitle
    self.placeholder = placeholder
    self.unavailable = unavailable
  }
}

struct WorkspaceChoiceActions<Choice: Hashable>: ViewModifier {
  let title: String
  let selection: Binding<Choice>
  let options: [(Choice, String)]
  let optionLabels: [Choice: String]
  @Environment(\.isEnabled) private var isEnabled

  init(title: String, selection: Binding<Choice>, options: [(Choice, String)]) {
    self.title = title
    self.selection = selection
    self.options = options
    // Preserve native values unless a display name is ambiguous.
    let groups = Dictionary(grouping: options, by: { $0.1 })
    var labels: [Choice: String] = [:]
    for (index, option) in options.enumerated() where groups[option.1]?.count != 1 {
      labels[option.0] = "\(option.1) (option \(index + 1))"
    }
    // An actual device name can itself end in an option number.
    if labels.values.contains(where: { groups[$0] != nil }) {
      for (index, option) in options.enumerated() {
        labels[option.0] = "\(option.1) (option \(index + 1))"
      }
    }
    optionLabels = labels
  }

  var actions: [(Choice, String)] {
    options.map { ($0.0, "Set \(title) to \(optionLabels[$0.0] ?? $0.1)") }
  }

  func body(content: Content) -> some View {
    let label = optionLabels[selection.wrappedValue]
    content
      .accessibilityValue(label ?? "", isEnabled: label != nil)
      .accessibilityActions {
        if isEnabled {
          // SwiftUI prepends each custom action. Match the order in the native menu.
          ForEach(actions.reversed(), id: \.0) { choice, name in
            Button(name) {
              guard isEnabled, selection.wrappedValue != choice else { return }
              selection.wrappedValue = choice
            }
          }
        }
      }
  }
}
