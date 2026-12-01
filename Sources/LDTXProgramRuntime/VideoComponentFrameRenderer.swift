// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXInternalProtocols

/// On-demand rendering using the same component pipeline as Program output.
/// Renderer state is confined to this serial queue, independently of preview consumers.
// @unchecked Sendable: `renderers` and every `ActiveProgramRenderer` in it are created, used and
// ended only on the serial `queue`; every other stored property is an immutable `let`.
public final class VideoComponentFrameRenderer: @unchecked Sendable {
  private let queue = DispatchQueue(
    label: "tokyo.kaito.ldtx.component-analysis", qos: .userInitiated)
  private let coordinator: WorkspaceCaptureSessionCoordinator
  private let stage: CameraInputStage?
  private var renderers: [Int64: ActiveProgramRenderer] = [:]

  /// Every component renders from one stage built from `backgroundRemovalPreprocessorFactory`.
  public convenience init(
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil
  ) {
    self.init(
      captureSessionCoordinator: captureSessionCoordinator,
      cameraInputStage: CameraInputStage(
        backgroundRemovalPreprocessorFactory: backgroundRemovalPreprocessorFactory))
  }

  /// Components render from `cameraInputStage`, which other renderers may share.
  public init(
    captureSessionCoordinator: WorkspaceCaptureSessionCoordinator,
    cameraInputStage: CameraInputStage?
  ) {
    coordinator = captureSessionCoordinator
    stage = cameraInputStage
  }

  public func render(componentID: Int64, configuration: ProgramRuntimeConfiguration) async throws
    -> ProgramFrame
  {
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        do {
          let renderer: ActiveProgramRenderer
          if let existing = renderers[componentID] {
            renderer = existing
          } else {
            renderer = ActiveProgramRenderer(
              captureSessionCoordinator: coordinator, cameraInputStage: stage)
            renderer.beginSession(1)
            renderers[componentID] = renderer
          }
          continuation.resume(
            returning: try renderer.render(
              configuration: configuration, sessionID: 1, frameID: 0))
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  public func retainComponents(_ ids: Set<Int64>) {
    queue.async { [self] in
      for id in Array(renderers.keys) where !ids.contains(id) {
        renderers.removeValue(forKey: id)?.endSession(1)
      }
    }
  }

  public func stopAndDrain(completionHandler: @escaping @Sendable () -> Void) {
    queue.async { [self] in
      for renderer in renderers.values { renderer.endSession(1) }
      renderers.removeAll()
      completionHandler()
    }
  }
}
