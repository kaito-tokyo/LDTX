// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXWorkspaceAppletUI
import SwiftUI

private struct StreamDeckWorkspaceKey: FocusedValueKey {
  typealias Value = WorkspaceAppletCoordinator
}

extension FocusedValues {
  public var streamDeckWorkspace: WorkspaceAppletCoordinator? {
    get { self[StreamDeckWorkspaceKey.self] }
    set { self[StreamDeckWorkspaceKey.self] = newValue }
  }
}

/// One application-owned connection; no per-Workspace HID owners.
@MainActor
public final class WorkspaceStreamDeck {
  private let actions: [WorkspaceAction] = [
    .stopOutput, .startPauseOutput, .captureScreenshots, .showRecordingInFinder,
  ]
  /// The key after the output actions reloads every Web Widget.
  static let reloadWebWidgetsKey = 4
  private let target: () -> WorkspaceAppletCoordinator?
  private var worker: StreamDeckHID?
  private var timer: Timer?
  private var busy = false
  private var capturingWorkspaceIDs: Set<UUID> = []
  private(set) var published = StreamDeckFrame()
  private let generationValidator: ((UInt64) -> Bool)?
  private let performAction: (WorkspaceAppletCoordinator, WorkspaceAction) async -> Void
  private let hasWebWidgets: (WorkspaceAppletCoordinator) -> Bool
  private let reloadWebWidgets: (WorkspaceAppletCoordinator) -> Void

  public init(target: @escaping () -> WorkspaceAppletCoordinator?) {
    self.target = target
    generationValidator = nil
    performAction = { coordinator, action in _ = await coordinator.perform(action) }
    hasWebWidgets = { $0.hasWebWidgets }
    reloadWebWidgets = { $0.reloadAllWebWidgets() }
  }

  init(
    target: @escaping () -> WorkspaceAppletCoordinator?,
    generationValidator: @escaping (UInt64) -> Bool,
    performAction: @escaping (WorkspaceAppletCoordinator, WorkspaceAction) async -> Void,
    hasWebWidgets: @escaping (WorkspaceAppletCoordinator) -> Bool = { $0.hasWebWidgets },
    reloadWebWidgets: @escaping (WorkspaceAppletCoordinator) -> Void = { $0.reloadAllWebWidgets() }
  ) {
    self.target = target
    self.generationValidator = generationValidator
    self.performAction = performAction
    self.hasWebWidgets = hasWebWidgets
    self.reloadWebWidgets = reloadWebWidgets
  }

  public func start() {
    guard worker == nil else { return }
    let worker = StreamDeckHID { [weak self] key, frame, generation in
      Task { @MainActor [weak self] in
        await self?.pressed(key, frame: frame, generation: generation)
      }
    }
    self.worker = worker
    refresh()
    worker.start()
    timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }

  public func stop() {
    timer?.invalidate()
    timer = nil
    worker?.stop()
    worker = nil
  }

  func refresh() {
    var frame = StreamDeckFrame()
    if let coordinator = target(), !coordinator.isClosing {
      frame.target = coordinator.stateService.runtimeID
      frame.enabled =
        (busy
          ? actions.map { _ in false }
          : actions.map {
            coordinator.actionState($0).isEnabled
              && ($0 != .captureScreenshots
                || !capturingWorkspaceIDs.contains(coordinator.stateService.runtimeID))
          })
        // Reloading is immediate and touches no output, so it stays available while an output
        // action is running.
        + [hasWebWidgets(coordinator)]
      frame.pause = coordinator.actionState(.startPauseOutput).showsPause
    }
    published = frame
    worker?.update(frame)
  }

  func pressed(_ key: Int, frame: StreamDeckFrame, generation: UInt64) async {
    refresh()
    guard (generationValidator?(generation) ?? worker?.isCurrent(generation)) == true,
      frame == published,
      frame.enabled.indices.contains(key),
      frame.enabled[key], let coordinator = target(),
      coordinator.stateService.runtimeID == frame.target
    else { return }
    if key == Self.reloadWebWidgetsKey {
      reloadWebWidgets(coordinator)
      return
    }
    guard !busy else { return }
    // A slow save blocks duplicate captures, while Stop/Pause stay dispatchable.
    let action = actions[key]
    let workspaceID = coordinator.stateService.runtimeID
    if action == .captureScreenshots {
      capturingWorkspaceIDs.insert(workspaceID)
    } else {
      busy = true
    }
    refresh()
    defer {
      if action == .captureScreenshots {
        capturingWorkspaceIDs.remove(workspaceID)
      } else {
        busy = false
      }
      refresh()
    }
    await performAction(coordinator, action)
  }
}

struct StreamDeckFrame: Equatable, Sendable {
  var target: UUID?
  var enabled = [false, false, false, false, false]
  var pause = false
}
