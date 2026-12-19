// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXBackgroundSegmentation
import LDTXInternalProtocols
import LDTXProgramRuntime
import LDTXTaskQueue
@testable import LDTXWorkspaceAppletController
import LDTXWorkspaceAppletModel
import LDTXWorkspaceAppletService
import LDTXWorkspaceAppletUI
import MetalKit

/// Component tests are composition roots for their independently constructed windows.
@MainActor
struct WorkspaceRuntimeFixture {
  let capture = WorkspaceCaptureSessionCoordinator()
  let landscape: ProgramRuntime
  let portrait: ProgramRuntime
  let metalView = MTKView(frame: .zero, device: nil)

  init() {
    let backgroundRemoval: BackgroundRemovalPreprocessorFactory = { device in
      BackgroundRemovalVideoInputPreprocessor(device: device)
    }
    if let stage = CameraInputStage(backgroundRemovalPreprocessorFactory: backgroundRemoval) {
      landscape = ProgramRuntime(captureSessionCoordinator: capture, cameraInputStage: stage)
      portrait = ProgramRuntime(captureSessionCoordinator: capture, cameraInputStage: stage)
    } else {
      landscape = ProgramRuntime(captureSessionCoordinator: capture)
      portrait = ProgramRuntime(captureSessionCoordinator: capture)
    }
    metalView.isPaused = true
  }
}

extension WorkspaceAppletCoordinator {
  convenience init(document: WorkspaceDocument, appletData: WorkspaceAppletData = .shared) {
    let resources = WorkspaceRuntimeFixture()
    self.init(
      document: document, appletData: appletData,
      landscapeRuntime: resources.landscape, portraitRuntime: resources.portrait,
      metalView: resources.metalView, captureSessionCoordinator: resources.capture)
  }

  convenience init(
    document: WorkspaceDocument, persistenceCoordinator: WorkspaceV4PersistenceCoordinator,
    appletData: WorkspaceAppletData, documentContext: any WorkspaceDocumentContext
  ) {
    let resources = WorkspaceRuntimeFixture()
    self.init(
      document: document, persistenceCoordinator: persistenceCoordinator,
      appletData: appletData, documentContext: documentContext,
      landscapeRuntime: resources.landscape, portraitRuntime: resources.portrait,
      metalView: resources.metalView, captureSessionCoordinator: resources.capture,
      onShutdown: {})
  }
}

extension WorkspaceDocumentConnection {
  convenience init(document: WorkspaceDocument) {
    self.init(
      document: document, runtimeCoordinator: WorkspaceAppletCoordinator(document: document))
  }
}

@MainActor
final class WorkspaceAppletDelegateFixture: WorkspaceAppletDelegate {
  let coordinator: WorkspaceAppletCoordinator

  init(coordinator: WorkspaceAppletCoordinator) {
    self.coordinator = coordinator
  }

  func workspaceCoordinator(for document: WorkspaceDocument) -> WorkspaceAppletCoordinator {
    coordinator
  }
}
