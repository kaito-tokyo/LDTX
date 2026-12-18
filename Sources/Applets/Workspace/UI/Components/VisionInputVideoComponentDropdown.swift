// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import SwiftUI

struct VisionInputVideoComponentDropdown: View {
  let videoComponents: [Ldtx_Workspace_V4_VideoComponentWrapper]
  @Binding var selection: Int64?
  var title: LocalizedStringResource = "Video Component"
  var requiresPositiveSize = false

  private var options: [WorkspaceSelectionOption<Int64>] {
    videoComponents.compactMap {
      guard $0.canBeVisionInput,
        let id = WorkspaceInternalID.checked($0.internalID, of: "Video Component"), id > 0,
        let name = $0.displayName,
        !requiresPositiveSize || $0.renderingSize.map({ $0.width > 0 && $0.height > 0 }) == true
      else { return nil }
      return .init(id: id, name: name)
    }
  }

  var body: some View {
    Picker(title, selection: $selection) {
      Text("Choose…").tag(Int64?.none).disabled(true)
      ForEach(options) { option in
        Text(option.name).tag(Optional(option.id))
      }
      if let selection, !options.contains(where: { $0.id == selection }) {
        Text("Unavailable").tag(Optional(selection))
      }
    }
    .pickerStyle(.menu)
  }
}
