// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import Combine
import Foundation
import LDTXCapture
import LDTXCorelibs
import LDTXWorkspaceAppletInterface
import Observation

@MainActor
@Observable
public final class WorkspaceScreenCaptures {
  public enum State: Equatable, Sendable {
    case unselected, selecting, starting, capturing, unavailable
    case failed(String)
  }

  /// A replacement can take ownership while start() is suspended. Keep its
  /// outcome with this generation, independent of the current component ID.
  @MainActor
  private final class Capture {
    let scheduler: ScreenVideoFrameScheduler
    var startedStream: (any ScreenVideoStream)?

    init(scheduler: ScreenVideoFrameScheduler) { self.scheduler = scheduler }
  }

  public nonisolated let frames = ScreenVideoFrameStore()
  /// A removed or superseded input no longer has a status in which to show its failure.
  @ObservationIgnored public var onStopFailure: (@MainActor (NSError) -> Void)?
  private var states: [Int64: State] = [:]
  public private(set) var selectionErrors: [Int64: String] = [:]
  private var settings: [Int64: ScreenVideoSettings] = [:]
  private var timings: [Int64: ScreenCaptureTiming] = [:]
  private var resolutions: [Int64: CGSize] = [:]
  @ObservationIgnored private var captures: [Int64: Capture] = [:]
  @ObservationIgnored private var screenChanges: AnyCancellable?
  private let displays: @MainActor () -> [ScreenVideoDisplay]
  @ObservationIgnored private var targets: [Int64: any ScreenVideoTarget] = [:]
  @ObservationIgnored private var generations: [Int64: UUID] = [:]
  @ObservationIgnored private var operations: [Int64: Task<Void, Never>] = [:]
  private var requests: [Int64: UUID] = [:]
  @ObservationIgnored private var closed = false
  @ObservationIgnored private var shutdownFailures: [NSError] = []
  private let present: (@escaping ScreenVideoPicker.Completion) -> Bool

  public convenience init() {
    self.init(present: { ScreenVideoPicker.shared.present($0) })
  }

  init(
    displays: @escaping @MainActor () -> [ScreenVideoDisplay] = { ScreenVideoDisplay.current },
    present: @escaping (@escaping ScreenVideoPicker.Completion) -> Bool
  ) {
    self.displays = displays
    self.present = present
    screenChanges = NotificationCenter.default.publisher(
      for: NSApplication.didChangeScreenParametersNotification
    ).sink { [weak self] _ in
      Task { @MainActor in self?.refreshTimings() }
    }
  }

  public func state(for id: Int64) -> State {
    if isSelecting(id), targets[id] == nil { return .selecting }
    return states[id] ?? .unselected
  }
  public func timing(for id: Int64) -> ScreenCaptureTiming? { timings[id] }
  public func savedSettings(for id: Int64) -> ScreenVideoSettings? { settings[id] }
  public func resolution(for id: Int64) -> CGSize? { resolutions[id] }
  public func isSelecting(_ id: Int64) -> Bool { requests[id] != nil }

  func refreshTimings() {
    guard !captures.isEmpty else { return }
    let screens = displays()
    for (id, capture) in captures {
      guard let target = targets[id], let config = settings[id] else { continue }
      let scheduler = capture.scheduler
      let display = ScreenVideoDisplay.resolve(ids: target.displayIDs, in: screens)
      scheduler.apply(ScreenVideoPlan(display: display, fps: config.frameRate))
      let applied = scheduler.timing
      if let current = timings[id], current != applied { timings[id] = applied }
    }
  }

  public func synchronize(_ definition: Ldtx_Workspace_V4_WorkspaceDefinitionV4) {
    guard !closed else { return }
    let rate = Int(definition.canvasConfiguration?.frameRate ?? 0)
    var next: [Int64: ScreenVideoSettings] = [:]
    for wrapper in definition.videoComponents {
      guard let id = wrapper.internalID, id > 0 else { continue }
      let fps = rate == 0 ? 60 : rate
      switch wrapper.videoComponent {
      case .screenCaptureVideo(let component):
        let size = wrapper.renderingSize.flatMap {
          ScreenVideoSize(width: Int($0.width), height: Int($0.height))
        }
        guard component.usesAutomaticSize || size != nil else { continue }
        next[id] = ScreenVideoSettings(
          fixedSize: size,
          frameRate: fps, showsCursor: component.hidesCursor != true)
      case .directScreenCaptureVideo(let component):
        next[id] = ScreenVideoSettings(
          fixedSize: nil, frameRate: fps, showsCursor: component.hidesCursor != true)
      default: continue
      }
    }
    for id in settings.keys where next[id] == nil { stop(id, removingComponent: true) }
    let previous = settings
    settings = next
    for (id, value) in next where previous[id] != value {
      // An uncapped stream has no dependency on the Canvas rate.
      if let old = previous[id], old.fixedSize == value.fixedSize,
        old.showsCursor == value.showsCursor
      {
        continue
      }
      if let target = targets[id] { start(target, for: id) }
    }
    refreshTimings()
  }

  /// Returns false if no saved component exists or the shared picker is busy.
  /// Report only a failure of this picker request. Stream failures are persistent state.
  @discardableResult
  public func select(
    _ id: Int64, onFailure: @escaping @MainActor (Error) -> Void = { _ in }
  ) -> Bool {
    guard let completion = beginSelection(id, onFailure: onFailure) else { return false }
    guard present(completion) else {
      cancelSelection(id)
      return false
    }
    return true
  }

  /// Invalidate a picker response without retiring an existing stream or its frames.
  public func cancelSelection(_ id: Int64) {
    requests[id] = nil
  }

  /// Close can wait for other work before draining the existing streams.
  public func cancelPendingSelections() {
    requests.removeAll()
  }

  func beginSelection(
    _ id: Int64, onFailure: @escaping @MainActor (Error) -> Void
  ) -> ScreenVideoPicker.Completion? {
    guard !closed, settings[id] != nil, requests[id] == nil else { return nil }
    let request = UUID()
    selectionErrors[id] = nil
    requests[id] = request
    return { [weak self] result in
      guard let self, self.requests[id] == request else { return }
      self.requests[id] = nil
      switch result {
      case .success(let target?):
        self.start(target, for: id)
      case .success(nil), .failure(is CancellationError):
        break
      case .failure(let error as CocoaError) where error.code == .userCancelled:
        break
      case .failure(let error):
        self.selectionErrors[id] = error.localizedDescription
        if self.targets[id] == nil { self.states[id] = .failed(error.localizedDescription) }
        onFailure(error)
      }
    }
  }

  public func stop(_ id: Int64, removingComponent: Bool = false) {
    selectionErrors[id] = nil
    cancelSelection(id)
    targets[id] = nil
    states[id] = nil
    replaceStream(for: id, with: nil, removingComponent: removingComponent)
  }

  func start(_ target: any ScreenVideoTarget, for id: Int64) {
    guard let config = settings[id], !closed else { return }
    targets[id] = target
    states[id] = .starting
    replaceStream(for: id, with: (target, config))
  }

  private func refreshPresentation(for id: Int64) {
    // ScreenCaptureKit can deliver a frame before startCapture returns. Report
    // its geometry only once the slot is installed for both Canvases.
    guard timings[id] != nil, let scheduler = captures[id]?.scheduler else { return }
    let presentation = scheduler.presentation
    resolutions[id] = presentation.size
    states[id] = presentation.blank ? .unavailable : .capturing
  }

  /// Serialize stop/start per component, including when a save or close races a pending start.
  /// Replacing the output also isolates callbacks already queued with the old dimensions.
  private func replaceStream(
    for id: Int64, with next: ((any ScreenVideoTarget), ScreenVideoSettings)?,
    removingComponent: Bool = false
  ) {
    let token = UUID()
    generations[id] = token
    timings[id] = nil
    resolutions[id] = nil
    let old = captures.removeValue(forKey: id)
    old?.scheduler.retire()
    frames.install(nil, for: id)
    let previous = operations[id]
    if next == nil && previous == nil && old == nil {
      generations[id] = nil
      return
    }
    operations[id] = Task { @MainActor [weak self] in
      await previous?.value
      await old?.scheduler.drain()
      if let old, let stream = old.startedStream, !old.scheduler.streamEnded {
        do { try await stream.stop() } catch {
          guard let self else { return }
          if self.closed {
            // Closing retires every generation, including a stop already in flight.
            self.shutdownFailures.append(error as NSError)
          } else if !removingComponent, self.generations[id] == token, self.settings[id] != nil {
            // An ordinary stop or replacement still owns the current component.
            self.states[id] = .failed(error.localizedDescription)
            self.targets[id] = nil
            self.generations[id] = nil
            self.operations[id] = nil
            return
          } else {
            // Saving a deletion or restoring this ID can supersede the stop
            // while it is suspended. Never write its error to the new input.
            self.onStopFailure?(error as NSError)
          }
        }
      }
      guard let self, self.generations[id] == token else { return }
      defer {
        if self.generations[id] == token { self.operations[id] = nil }
      }
      guard let (target, config) = next else {
        self.operations[id] = nil
        self.generations[id] = nil
        return
      }
      let display = ScreenVideoDisplay.resolve(ids: target.displayIDs, in: self.displays())
      let scheduler = ScreenVideoFrameScheduler(
        plan: ScreenVideoPlan(
          display: display, fps: self.settings[id]?.frameRate ?? config.frameRate),
        writer: ScreenVideoFrameWriter(settings: config),
        availabilityChanged: { [weak self] slot in
          Task { @MainActor in
            guard let self, self.generations[id] == token, !slot.retired else { return }
            self.refreshPresentation(for: id)
          }
        }
      ) { [weak self] reason in
        Task { @MainActor in
          guard let self, self.generations[id] == token else { return }
          self.stop(id)
          if let reason { self.states[id] = .failed(reason) }
        }
      }
      let capture = Capture(scheduler: scheduler)
      self.captures[id] = capture
      do {
        let stream = try target.makeStream(settings: config, receive: scheduler.receive)
        try await stream.start()
        // A superseding operation must stop a successful start, even if
        // this generation can no longer publish frames.
        capture.startedStream = stream
        guard self.generations[id] == token, !scheduler.slot.retired else { return }
        self.frames.install(scheduler, for: id)
        self.timings[id] = scheduler.timing
        self.refreshPresentation(for: id)
      } catch {
        // A failed start may still deliver queued callbacks during a retry.
        scheduler.retire()
        guard self.generations[id] == token else { return }
        self.captures[id] = nil
        self.resolutions[id] = nil
        self.generations[id] = nil
        self.operations[id] = nil
        self.targets[id] = nil
        self.states[id] = .failed(error.localizedDescription)
      }
    }
  }

  public func shutdown() {
    guard !closed else { return }
    closed = true
    screenChanges = nil
    for id in settings.keys { stop(id) }
    settings.removeAll()
  }

  /// Deliver all stop failures to the closing Workspace after the last stream
  /// drains. An explicit retry of Close must not present them a second time.
  public func shutdownAndWait() async -> [NSError] {
    shutdown()
    for operation in Array(operations.values) { await operation.value }
    defer { shutdownFailures.removeAll() }
    return shutdownFailures
  }
}
