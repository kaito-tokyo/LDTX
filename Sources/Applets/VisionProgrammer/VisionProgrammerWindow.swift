// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import SwiftUI

/// The Vision Programmer window, shared by LDTXApp and the standalone Vision Programmer app.
public struct VisionProgrammerWindow: Scene {
  public init() {}

  public var body: some Scene {
    Window("Vision Programmer", id: VisionProgrammerView.id) {
      VisionProgrammerView()
    }
    .defaultSize(width: 700, height: 500)
    .windowToolbarStyle(.unified)
  }
}
