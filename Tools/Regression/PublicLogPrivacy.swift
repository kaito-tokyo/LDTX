// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXWorkspaceAppletModel

@main struct Probe {
  static func main() async throws {
    precondition(ProcessInfo.processInfo.environment["OS_ACTIVITY_DT_MODE"] == nil)
    let name = "ISSUE220_PRIVATE_STEP_OCR"
    let step = CompositeProgramStep(
      id: name, component: .inputCameraDevice(InputDeviceComponent(destinationX: 120)))
    let config = ProgramRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [step, step]), audioChannels: [],
      canvasWidth: 320, canvasHeight: 180, outputWidth: 320, outputHeight: 180, frameRate: 60,
      timeSeconds: 0, videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
      cameraInputColorOverrides: [:], backgroundRemovalInputKeys: [])
    let state = ProgramRuntimeState()
    state.replace(with: config)
    precondition(state.read { $0?.composite.steps.count } == 1)
    // Folder bookmark creation logs the system cause with PublicErrorDiagnostic.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "ISSUE220_PRIVATE_PATH-\(UUID().uuidString)", isDirectory: true)
    precondition(SecurityScopedFolder.bookmark(for: folder) == nil)
    print("Production log probe passed pid=\(ProcessInfo.processInfo.processIdentifier)")
  }
}
