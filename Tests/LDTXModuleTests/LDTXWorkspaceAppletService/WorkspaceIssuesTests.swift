// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import LDTXWorkspaceAppletInterface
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
    expectEqual(issues[0].selector, .vfxVideoComponent(2))
    expectEqual(issues[2].selector, .ocrVision(4))
    expectEqual(issues[3].selector, .workspaceOutput)
  }

  @Test("LUB-1087: Only failed screens add an error for the issue announcer")
  func screenCaptureIssues() {
    var model = definition()
    model.videoComponents.insert(
      .with {
        $0.videoComponent = .screenCaptureVideo(
          .with {
            $0.internalID = 5
            $0.displayName = "Game"
          })
      }, at: 2)
    func issues(_ state: WorkspaceScreenCaptureStatus.State?) -> [WorkspaceIssue] {
      WorkspaceIssues.make(
        definition: model, physicalDeviceID: devices, unavailableCameraIDs: ["gone"],
        screenCaptureStatus: { $0 == 5 ? state.map { .init(state: $0) } : nil },
        visionFailureMessages: [:], outputFailureMessage: nil)
    }
    let failed = issues(.failed("Stream ended."))
    expectEqual(failed.map(\.id), ["camera-2", "screen-5", "camera-3"])
    expectEqual(
      failed.first { $0.id == "screen-5" },
      WorkspaceIssue(
        id: "screen-5", severity: .error, subject: "Game", message: "Stream ended.",
        selector: .screenCaptureVideoComponent(5)))
    for state: WorkspaceScreenCaptureStatus.State? in [
      nil, .unselected, .selecting, .starting, .unavailable, .changingContent, .capturing,
    ] {
      expectEqual(issues(state).map(\.id), ["camera-2", "camera-3"])
    }
  }

  @Test("Resolved failures leave no issues")
  func resolvedFailuresLeaveNoIssues() {
    let issues = WorkspaceIssues.make(
      definition: definition(), physicalDeviceID: { _ in .avCaptureDevice(uniqueID: "present") },
      unavailableCameraIDs: [], visionFailureMessages: [:], outputFailureMessage: nil)
    expectTrue(issues.isEmpty)
  }
}
