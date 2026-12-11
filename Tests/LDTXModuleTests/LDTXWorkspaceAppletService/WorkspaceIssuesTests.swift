// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletUI
import Testing

@Suite(.tags(.easy))
struct WorkspaceIssuesUnitTestSuite {
  private func definition() -> Ldtx_Workspace_V4_WorkspaceDefinitionV4 {
    var definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4()
    for (id, name) in [(1, "Assigned"), (2, "Disconnected"), (3, "Unassigned")] {
      var source = Ldtx_Workspace_V4_VfxSourceComponent()
      source.internalID = Int64(id)
      source.displayName = name
      var component = Ldtx_Workspace_V4_VideoComponentWrapper()
      component.videoComponent = .vfxSource(source)
      definition.videoComponents.append(component)
    }
    var ocr = Ldtx_Workspace_V4_OcrVision()
    ocr.internalID = 4
    ocr.displayName = "Score"
    var vision = Ldtx_Workspace_V4_VisionWrapper()
    vision.vision = .ocrVision(ocr)
    definition.visions.append(vision)
    return definition
  }

  private func devices(_ id: Int64) -> WorkspacePhysicalDeviceID? {
    switch id {
    case 1: .avCaptureDevice(uniqueID: "present")
    case 2: .avCaptureDevice(uniqueID: "gone")
    default: nil
    }
  }

  @Test("Unavailable and unassigned cameras, vision and output failures become issues")
  func failuresBecomeIssuesInSidebarOrder() {
    let issues = WorkspaceIssues.make(
      definition: definition(), physicalDeviceID: devices, unavailableCameraIDs: ["gone"],
      visionFailureMessages: [4: "Model could not be prepared."],
      outputFailureMessage: "Recording stopped.")
    expectEqual(issues.map(\.id), ["camera-2", "camera-3", "vision-4", "output"])
    expectEqual(issues.map(\.subject), ["Disconnected", "Unassigned", "Score", "Output"])
    expectTrue(issues.allSatisfy { $0.severity == .error })
    expectEqual(issues[0].selector, .init(kind: .vfxVideoComponent, internalID: 2))
    expectEqual(issues[2].selector, .init(kind: .ocrVision, internalID: 4))
    expectEqual(issues[3].selector, .init(kind: .workspaceOutput))
  }

  @Test("Resolved failures leave no issues")
  func resolvedFailuresLeaveNoIssues() {
    let issues = WorkspaceIssues.make(
      definition: definition(), physicalDeviceID: { _ in .avCaptureDevice(uniqueID: "present") },
      unavailableCameraIDs: [], visionFailureMessages: [:], outputFailureMessage: nil)
    expectTrue(issues.isEmpty)
  }
}
