// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import LDTXWorkspaceAppletModel

/// A persistent failure of one Workspace subject, derived from runtime state.
///
/// Issues are not persisted and not part of Undo. They disappear when the
/// state they are derived from no longer reports the failure.
public struct WorkspaceIssue: Identifiable, Hashable, Sendable {
  public enum Severity: Hashable, Sendable {
    case error
    case warning
  }

  /// Stable for one subject and kind of failure, so a list keeps its rows.
  public let id: String
  public let severity: Severity
  public let subject: String
  public let message: String
  /// The Sidebar item that shows the subject in the Inspector.
  public let selector: WorkspaceInspectorSelector?

  public init(
    id: String, severity: Severity, subject: String, message: String,
    selector: WorkspaceInspectorSelector?
  ) {
    self.id = id
    self.severity = severity
    self.subject = subject
    self.message = message
    self.selector = selector
  }
}

public enum WorkspaceIssues {
  /// Collects the Workspace's issues in Sidebar order: video components,
  /// visions, then output.
  ///
  /// - Parameters:
  ///   - physicalDeviceID: The app-local device assigned to a resource.
  ///   - unavailableCameraIDs: Assigned cameras that the last capture
  ///     synchronization found disconnected or could not start.
  ///   - outputScreenInputs: Screens retained by output, including any removed from the editor.
  ///   - screenCaptureStatus: Current activity and unresolved failure of each saved screen input.
  public static func make(
    definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4,
    physicalDeviceID: (Int64) -> WorkspacePhysicalDeviceID?,
    unavailableCameraIDs: Set<String>,
    outputScreenInputs: [(id: Int64, name: String?)] = [],
    screenCaptureStatus: (Int64) -> WorkspaceScreenCaptureStatus? = { _ in nil },
    visionFailureMessages: [Int64: String],
    outputFailureMessage: String?
  ) -> [WorkspaceIssue] {
    var issues: [WorkspaceIssue] = []
    var editableScreens: Set<Int64> = []
    func appendScreenFailure(_ id: Int64, name: String?, selector: WorkspaceInspectorSelector?) {
      guard let message = screenCaptureStatus(id)?.captureError else { return }
      issues.append(
        WorkspaceIssue(
          id: "screen-\(id)", severity: .error,
          subject: name ?? String(localized: "Screen Capture Video"),
          message: message, selector: selector))
    }
    for component in definition.videoComponents {
      switch component.videoComponent {
      case .screenCaptureVideo, .directScreenCaptureVideo:
        guard let id = WorkspaceInternalID.checked(component.internalID, of: "Screen Capture Video")
        else { continue }
        editableScreens.insert(id)
        appendScreenFailure(
          id, name: component.displayName, selector: .screenCaptureVideoComponent(id))
      case .vfxSource(let source):
        guard let id = WorkspaceInternalID.checked(source.internalID, of: "VFX Source") else {
          continue
        }
        let message: String
        switch physicalDeviceID(id) {
        case nil:
          message = String(localized: "No camera is assigned.")
        case .avCaptureDevice(let uniqueID) where unavailableCameraIDs.contains(uniqueID):
          message = String(localized: "The assigned camera is unavailable.")
        default:
          continue
        }
        issues.append(
          WorkspaceIssue(
            id: "camera-\(id)", severity: .error,
            subject: source.displayName ?? String(localized: "Video Component"),
            message: message,
            selector: .vfxVideoComponent(id)))
      default:
        continue
      }
    }
    for screen in outputScreenInputs where !editableScreens.contains(screen.id) {
      appendScreenFailure(screen.id, name: screen.name, selector: nil)
    }
    for vision in definition.visions {
      guard let id = WorkspaceInternalID.checked(vision.internalID, of: "Vision"),
        let message = visionFailureMessages[id]
      else {
        continue
      }
      let selector: WorkspaceInspectorSelector? =
        switch vision.vision {
        case .ocrVision: .ocrVision(id)
        case .ldtxSceneDetectorVision: .ldtxSceneDetectorVision(id)
        case .liveTranscriptionVision: .liveTranscriptionVision(id)
        case nil: nil
        }
      issues.append(
        WorkspaceIssue(
          id: "vision-\(id)", severity: .error,
          subject: vision.displayName ?? String(localized: "Vision"), message: message,
          selector: selector))
    }
    if let outputFailureMessage {
      issues.append(
        WorkspaceIssue(
          id: "output", severity: .error, subject: String(localized: "Output"),
          message: outputFailureMessage,
          selector: WorkspaceInspectorSelector.workspaceOutput))
    }
    return issues
  }
}
