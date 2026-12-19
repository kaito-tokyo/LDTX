// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Metal
import OSLog

private let clockOverlayRuntimeLogger = Logger(
  subsystem: "tokyo.kaito.ldtx",
  category: "clock-overlay"
)

public protocol ClockCurrentTimeProviding: Sendable {
  func now() -> Date
}

public struct SystemClockCurrentTimeProvider: ClockCurrentTimeProviding {
  public init() {}

  public func now() -> Date {
    Date()
  }
}

/// A deterministic, locale-independent Clock presentation.
struct ClockTextFormatter: Sendable {
  private let timeZoneProvider: @Sendable () -> TimeZone

  init(timeZoneProvider: @escaping @Sendable () -> TimeZone = { .autoupdatingCurrent }) {
    self.timeZoneProvider = timeZoneProvider
  }

  func string(from date: Date, component: TextOverlayComponent) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone =
      component.usesSystemTimeZone
      ? timeZoneProvider()
      : TimeZone(secondsFromGMT: Int(min(max(component.utcOffsetMinutes, -840), 840)) * 60)
        ?? TimeZone(
          secondsFromGMT: 0)!
    switch (component.uses24HourTime, component.showsSeconds) {
    case (true, true):
      formatter.dateFormat = "HH:mm:ss"
    case (true, false):
      formatter.dateFormat = "HH:mm"
    case (false, true):
      formatter.dateFormat = "h:mm:ss a"
    case (false, false):
      formatter.dateFormat = "h:mm a"
    }
    let time = formatter.string(from: date)
    guard component.showsDate else { return time }
    formatter.dateFormat = "yyyy/MM/dd"
    return formatter.string(from: date) + "\n" + time
  }
}

struct TextOverlayRenderRequest: Sendable, Equatable {
  var text: String
  var component: TextOverlayComponent
  var pixelWidth: Int
  var pixelHeight: Int
}

/// Schedules the one-second refresh of a Clock and the one-second retry of Dynamic Text. Tests
/// replace it to fire the schedule by hand instead of waiting for wall-clock time.
protocol TextOverlayScheduling: Sendable {
  /// Calls `handler` one second from now, and then every second when `repeats` is true, until
  /// the returned closure cancels it.
  func schedule(
    repeats: Bool, handler: @escaping @Sendable () -> Void
  ) -> @Sendable () -> Void
}

/// Schedules on a Dispatch timer with 100 ms of leeway.
struct DispatchTextOverlayScheduler: TextOverlayScheduling {
  func schedule(
    repeats: Bool, handler: @escaping @Sendable () -> Void
  ) -> @Sendable () -> Void {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    timer.setEventHandler(handler: handler)
    timer.schedule(
      deadline: .now() + .seconds(1), repeating: repeats ? .seconds(1) : .never,
      leeway: .milliseconds(100))
    timer.resume()
    return {
      timer.setEventHandler {}
      timer.cancel()
    }
  }
}

/// Metal implementation point for the retained Clock texture generator.
///
/// Implementations may use half/float working textures and structured buffers,
/// but must return an RGB565 cache and optional R8 alpha cache.
protocol TextOverlayRendering: Sendable {
  func renderTextOverlay(_ request: TextOverlayRenderRequest) throws -> RetainedOverlayTexture
}

/// Owns the low-frequency lifecycle and retained output for one Clock component.
///
/// It renders immediately when activated, runs a timer only while active, and
/// coalesces requests while one render is in flight. A failed refresh leaves the
/// previous texture and successful request intact, so the next notification or
/// configuration update retries it. Dynamic Text failures schedule a one-second
/// retry instead of polling at the canvas frame rate.
// @unchecked Sendable: All mutable state lives in `state` and is read and written only inside
// `lock`; the other members are immutable `let`s, and rendering runs on `rendererQueue` without
// holding `lock`.
final class TextOverlayRuntime: @unchecked Sendable {
  typealias OverlayDidChange = @Sendable (RetainedOverlayTexture) -> Void

  private struct State {
    var component: TextOverlayComponent
    var pixelWidth: Int
    var pixelHeight: Int
    var isActive = false
    var renderInFlight = false
    var renderRequested = false
    var renderGeneration: UInt64 = 0
    var cancelTimer: (@Sendable () -> Void)?
    var timerGeneration: UInt64 = 0
    var retainedTexture: RetainedOverlayTexture?
    var lastSuccessfulRequest: TextOverlayRenderRequest?
    var needsRetry = false
  }

  private let lock: NSLock
  private var state: State
  private let currentTimeProvider: any ClockCurrentTimeProviding
  private let formatter: ClockTextFormatter
  private let renderer: any TextOverlayRendering
  private let rendererQueue: DispatchQueue
  private let scheduler: any TextOverlayScheduling
  private let overlayDidChange: OverlayDidChange

  init(
    component: TextOverlayComponent,
    pixelWidth: Int = 256,
    pixelHeight: Int = 96,
    currentTimeProvider: any ClockCurrentTimeProviding = SystemClockCurrentTimeProvider(),
    formatter: ClockTextFormatter = ClockTextFormatter(),
    renderer: any TextOverlayRendering,
    rendererQueue: DispatchQueue = DispatchQueue(
      label: "tokyo.kaito.ldtx.TextOverlayRuntime.renderer",
      qos: .userInitiated
    ),
    scheduler: any TextOverlayScheduling = DispatchTextOverlayScheduler(),
    overlayDidChange: @escaping OverlayDidChange = { _ in }
  ) {
    lock = NSLock()
    state = State(
      component: component,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight
    )
    self.currentTimeProvider = currentTimeProvider
    self.formatter = formatter
    self.renderer = renderer
    self.rendererQueue = rendererQueue
    self.scheduler = scheduler
    self.overlayDidChange = overlayDidChange
  }

  func activate() {
    lock.withLock {
      guard !state.isActive else { return }
      state.isActive = true
      state.renderGeneration &+= 1
      synchronizeTimerLocked()
    }
    requestRender()
  }

  /// Called only while holding the state lock.
  private func synchronizeTimerLocked() {
    let isDynamicText = state.component.resolvedRTFD != nil
    if isDynamicText && !state.needsRetry {
      if state.cancelTimer != nil {
        state.timerGeneration &+= 1
        cancelTimerLocked()
      }
      return
    }
    guard state.cancelTimer == nil else { return }
    state.timerGeneration &+= 1
    let generation = state.timerGeneration
    state.cancelTimer = scheduler.schedule(repeats: !isDynamicText) { [weak self] in
      self?.requestRender(timerGeneration: generation)
    }
  }

  /// Called only while holding the state lock.
  private func cancelTimerLocked() {
    state.cancelTimer?()
    state.cancelTimer = nil
  }

  func update(
    component: TextOverlayComponent,
    pixelWidth: Int? = nil,
    pixelHeight: Int? = nil
  ) {
    let needsRender = lock.withLock { () -> Bool in
      let nextPixelWidth = pixelWidth ?? state.pixelWidth
      let nextPixelHeight = pixelHeight ?? state.pixelHeight
      let overlayContentChanged =
        !state.component.hasEquivalentOverlayContent(to: component)
        || state.pixelWidth != nextPixelWidth
        || state.pixelHeight != nextPixelHeight
      let configurationChanged =
        !state.component.hasEquivalentClockConfiguration(to: component)
        || state.pixelWidth != nextPixelWidth
        || state.pixelHeight != nextPixelHeight
      state.component = component
      if state.isActive { synchronizeTimerLocked() }
      state.pixelWidth = nextPixelWidth
      state.pixelHeight = nextPixelHeight
      if overlayContentChanged {
        state.renderGeneration &+= 1
      }
      // A placement-only update normally reuses the retained texture. If a
      // render is already running, keep one follow-up request so the same
      // configuration update also retries that render if it fails. Equivalent
      // per-frame synchronization must not turn a failed low-frequency refresh
      // into retries at the canvas frame rate.
      return overlayContentChanged
        || (configurationChanged && (state.needsRetry || state.renderInFlight))
    }
    if needsRender {
      requestRender()
    }
  }

  func deactivate() {
    lock.withLock {
      if state.isActive {
        state.renderGeneration &+= 1
      }
      state.isActive = false
      state.renderRequested = false
      state.timerGeneration &+= 1
      cancelTimerLocked()
    }
  }

  func retainedOverlay() -> RetainedOverlayTexture? {
    lock.withLock { state.retainedTexture }
  }

  func deactivateAndDrain(completionHandler: @escaping @Sendable () -> Void) {
    deactivate()
    rendererQueue.async(execute: completionHandler)
  }

  deinit {
    deactivate()
  }

  func requestRender() {
    requestRender(timerGeneration: nil)
  }

  private func requestRender(timerGeneration: UInt64?) {
    let shouldStart = lock.withLock { () -> Bool in
      guard state.isActive else { return false }
      // Cancellation does not remove callbacks already queued by an older timer.
      if let timerGeneration, timerGeneration != state.timerGeneration { return false }
      if timerGeneration != nil, state.component.resolvedRTFD != nil {
        cancelTimerLocked()
      }
      state.renderRequested = true
      guard !state.renderInFlight else { return false }
      state.renderInFlight = true
      return true
    }
    guard shouldStart else { return }
    rendererQueue.async { [weak self] in
      self?.renderRequestedOverlays()
    }
  }

  private func renderRequestedOverlays() {
    while true {
      let renderConfiguration = lock.withLock {
        () -> (TextOverlayComponent, Int, Int, UInt64)? in
        guard state.isActive, state.renderRequested else {
          state.renderInFlight = false
          return nil
        }
        state.renderRequested = false
        return (
          state.component,
          state.pixelWidth,
          state.pixelHeight,
          state.renderGeneration
        )
      }
      guard let (component, pixelWidth, pixelHeight, generation) = renderConfiguration else {
        return
      }

      let request = TextOverlayRenderRequest(
        text: component.resolvedRTFD == nil
          ? formatter.string(from: currentTimeProvider.now(), component: component) : "",
        component: component,
        pixelWidth: pixelWidth,
        pixelHeight: pixelHeight
      ).normalizedForRendering
      let isAlreadyCurrent = lock.withLock { () -> Bool in
        guard state.lastSuccessfulRequest?.rendersEquivalentOverlay(to: request) == true else {
          return false
        }
        if state.renderGeneration == generation {
          state.needsRetry = false
          synchronizeTimerLocked()
        }
        return true
      }
      if isAlreadyCurrent {
        continue
      }

      do {
        let texture = try renderer.renderTextOverlay(request)
        let shouldPublish = lock.withLock { () -> Bool in
          guard state.isActive, state.renderGeneration == generation else {
            return false
          }
          state.retainedTexture = texture
          state.lastSuccessfulRequest = request
          state.needsRetry = false
          synchronizeTimerLocked()
          return true
        }
        if shouldPublish {
          overlayDidChange(texture)
        }
      } catch {
        // Retain the last successful texture/request. A future pulse or
        // configuration change will retry this request. Dynamic Text has no
        // periodic pulse, so schedule a delayed retry for transient failures.
        // Size limits cannot recover until the configuration changes.
        clockOverlayRuntimeLogger.error(
          "Clock overlay render failed: \((error as NSError).domain, privacy: .private) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
        )
        lock.withLock {
          if state.isActive, state.renderGeneration == generation {
            if case MetalTextOverlayRendererError.invalidTextureSize = error {
              state.needsRetry = false
            } else {
              state.needsRetry = true
            }
            synchronizeTimerLocked()
          }
        }
      }
    }
  }
}

extension TextOverlayRenderRequest {
  var normalizedForRendering: Self {
    var normalized = self
    normalized.component = component.normalizedForTextOverlayRendering
    return normalized
  }

  fileprivate func rendersEquivalentOverlay(to other: Self) -> Bool {
    text == other.text
      && pixelWidth == other.pixelWidth
      && pixelHeight == other.pixelHeight
      && component.hasEquivalentOverlayContent(to: other.component)
  }
}

extension TextOverlayComponent {
  var normalizedForTextOverlayRendering: Self {
    let defaults = Self()
    var normalized = self
    normalized.foregroundRed = Self.normalizedUnit(foregroundRed, fallback: defaults.foregroundRed)
    normalized.foregroundGreen = Self.normalizedUnit(
      foregroundGreen,
      fallback: defaults.foregroundGreen
    )
    normalized.foregroundBlue = Self.normalizedUnit(
      foregroundBlue,
      fallback: defaults.foregroundBlue
    )
    normalized.foregroundAlpha = Self.normalizedUnit(
      foregroundAlpha,
      fallback: defaults.foregroundAlpha
    )
    normalized.utcOffsetMinutes = min(max(utcOffsetMinutes, -840), 840)
    normalized.outlines = outlines.prefix(2).map { outline in
      ClockTextOutline(
        thickness: outline.thickness.isFinite ? min(max(outline.thickness, 0), 64) : 0,
        color: outline.color
      )
    }
    return normalized
  }

  fileprivate func hasEquivalentOverlayContent(to other: Self) -> Bool {
    // Placement is consumed by the compositor, while its resulting pixel size
    // is compared separately by TextOverlayRuntime.
    var lhs = normalizedForTextOverlayRendering
    var rhs = other.normalizedForTextOverlayRendering
    lhs.destinationX = 0
    lhs.destinationY = 0
    lhs.destinationWidth = 0
    lhs.destinationHeight = 0
    rhs.destinationX = 0
    rhs.destinationY = 0
    rhs.destinationWidth = 0
    rhs.destinationHeight = 0
    return lhs == rhs
  }

  fileprivate func hasEquivalentClockConfiguration(to other: Self) -> Bool {
    let lhs = normalizedForTextOverlayRendering
    let rhs = other.normalizedForTextOverlayRendering
    return lhs.destinationX.bitPattern == rhs.destinationX.bitPattern
      && lhs.fontSize?.bitPattern == rhs.fontSize?.bitPattern
      && lhs.destinationY.bitPattern == rhs.destinationY.bitPattern
      && lhs.destinationWidth.bitPattern == rhs.destinationWidth.bitPattern
      && lhs.destinationHeight.bitPattern == rhs.destinationHeight.bitPattern
      && lhs.foregroundRed.bitPattern == rhs.foregroundRed.bitPattern
      && lhs.foregroundGreen.bitPattern == rhs.foregroundGreen.bitPattern
      && lhs.foregroundBlue.bitPattern == rhs.foregroundBlue.bitPattern
      && lhs.foregroundAlpha.bitPattern == rhs.foregroundAlpha.bitPattern
      && lhs.showsSeconds == rhs.showsSeconds
      && lhs.uses24HourTime == rhs.uses24HourTime
      && lhs.showsDate == rhs.showsDate
      && lhs.usesSystemTimeZone == rhs.usesSystemTimeZone
      && lhs.utcOffsetMinutes == rhs.utcOffsetMinutes
      && lhs.resolvedRTFD == rhs.resolvedRTFD
  }

  private static func normalizedUnit(_ value: Float, fallback: Float) -> Float {
    guard value.isFinite else { return fallback }
    return min(max(value, 0), 1)
  }
}
