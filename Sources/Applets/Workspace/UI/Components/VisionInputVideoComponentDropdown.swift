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

  static func choices(
    _ videoComponents: [Ldtx_Workspace_V4_VideoComponentWrapper], requiresPositiveSize: Bool
  ) -> [WorkspaceSelectionOption<Int64>] {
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
    let options = Self.choices(videoComponents, requiresPositiveSize: requiresPositiveSize)
    WorkspaceChoicePicker(
      String(localized: title), id: "workspace.vision.videoComponent", selection: $selection,
      options: options.map { (Optional($0.id), $0.name) },
      placeholder: (nil, options.isEmpty ? "No VFX Source" : "Choose…"),
      unavailable: { _ in "Unavailable" }
    )
    .pickerStyle(.menu)
    .accessibilityHint(options.isEmpty ? "Add a VFX Source under Video Components first." : "")
  }
}
