// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import SwiftUI

struct TriggerEditor: View {
  @Binding var triggers: [Ldtx_Workspace_V4_VisionTriggerWrapper]
  @Environment(\.outputActive) var outputActive

  var body: some View {
    WorkspaceChoicePicker(
      "Update Interval", id: "workspace.vision.interval", selection: $triggers,
      options: [
        ([], "Manual"), ([intervalTrigger(seconds: 1)], "Every 1 Second"),
        ([intervalTrigger(seconds: 5)], "Every 5 Seconds"),
        ([intervalTrigger(seconds: 10)], "Every 10 Seconds"),
        ([intervalTrigger(seconds: 30)], "Every 30 Seconds"),
      ]
    )
    .disabled(outputActive)
  }

  private func intervalTrigger(seconds: Int32) -> Ldtx_Workspace_V4_VisionTriggerWrapper {
    .with {
      $0.trigger = .intervalTrigger(
        .with { $0.intervalSeconds = .with { $0.set(num: seconds, den: 1) } })
    }
  }
}

#if DEBUG
  #Preview {
    @Previewable @State var triggers = [Ldtx_Workspace_V4_VisionTriggerWrapper]()

    Form {
      TriggerEditor(triggers: $triggers)
    }
    .formStyle(.grouped)
  }
#endif
