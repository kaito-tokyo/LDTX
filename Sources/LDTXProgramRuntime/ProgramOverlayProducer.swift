// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import Metal
import OSLog

/// Owns overlay generation independently of frame rendering and its consumers.
public final class ProgramOverlayProducer: Sendable {
  public let textures = ProgramOverlayTextureStore()
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.overlay-producer", qos: .userInitiated)
  // @unchecked Sendable: Every property is read and written only inside closures run on the
  // producer's serial `queue` (`update`, `stop` and `deinit`), except `factory` and `uptime`,
  // which are immutable `let`s.
  private final class State: @unchecked Sendable {
    var registry: ProgramOverlayRegistry?
    var failedConfiguration: InitializationConfiguration?
    var retryAfter: TimeInterval = 0
    let factory: @Sendable () throws -> ProgramOverlayRegistry
    let uptime: @Sendable () -> TimeInterval
    init(
      factory: @escaping @Sendable () throws -> ProgramOverlayRegistry,
      uptime: @escaping @Sendable () -> TimeInterval
    ) {
      self.factory = factory
      self.uptime = uptime
    }
  }
  private let state: State

  /// `webWidgets` connects this canvas's Web Widget steps to the Workspace's Web Widget runtimes.
  public convenience init(
    currentTimeProvider: any ClockCurrentTimeProviding = SystemClockCurrentTimeProvider(),
    webWidgets: WebWidgetPublicationBoard? = nil
  ) {
    self.init(registryFactory: {
      guard let device = MTLCreateSystemDefaultDevice() else {
        throw MetalTextOverlayRendererError.textureCreationFailed
      }
      return try ProgramOverlayRegistry(
        device: device, currentTimeProvider: currentTimeProvider, webWidgets: webWidgets)
    })
  }

  /// `uptime` reads the seconds that the one-second retry delay after a failed setup counts.
  init(
    registryFactory: @escaping @Sendable () throws -> ProgramOverlayRegistry,
    uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  ) {
    state = State(factory: registryFactory, uptime: uptime)
  }

  public func update(
    configuration: ProgramRuntimeConfiguration, preferences: ProgramPreferences = .init()
  ) {
    let composite = compositeApplyingVideoLayerVisibility(
      configuration.composite, preferences: preferences,
      programName: configuration.videoLayerProgramName)
    queue.async { [state, textures] in
      let hasOverlays = composite.steps.contains {
        switch $0.component {
        case .textOverlay, .webWidget: true
        default: false
        }
      }
      guard hasOverlays else {
        state.registry?.deactivateAll()
        textures.retain([])
        state.failedConfiguration = nil
        return
      }
      let key = InitializationConfiguration(
        steps: composite.steps.compactMap {
          switch $0.component {
          case .textOverlay(let component):
            InitializationConfiguration.Step(name: $0.name, component: component)
          case .webWidget(let component):
            InitializationConfiguration.Step(name: $0.name, component: component)
          default:
            nil
          }
        }, outputWidth: configuration.outputWidth, outputHeight: configuration.outputHeight)
      if state.registry == nil {
        guard
          state.failedConfiguration != key
            || state.uptime() >= state.retryAfter
        else { return }
        do {
          state.registry = try state.factory()
          state.failedConfiguration = nil
        } catch {
          state.failedConfiguration = key
          state.retryAfter = state.uptime() + 1
          Logger(subsystem: "tokyo.kaito.ldtx", category: "overlay-producer").error(
            "Overlay preparation failed: \((error as NSError).domain, privacy: .private) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
          )
          return
        }
      }
      state.registry?.synchronize(
        composite: composite, outputWidth: configuration.outputWidth,
        outputHeight: configuration.outputHeight, textures: textures)
    }
  }

  /// Returns once every update submitted before the call has been applied. Tests use it to
  /// observe what an update did not do.
  func waitForPendingUpdates() {
    queue.sync {}
  }

  public func stop(completionHandler: @escaping @Sendable () -> Void = {}) {
    queue.async { [state, textures] in
      textures.retain([])
      state.failedConfiguration = nil
      if let registry = state.registry {
        registry.deactivateAll(completionHandler: completionHandler)
      } else {
        completionHandler()
      }
    }
  }

  deinit {
    queue.async { [state, textures] in
      state.registry?.deactivateAll()
      textures.retain([])
    }
  }

  private struct InitializationConfiguration: Equatable {
    struct Step: Equatable {
      var name: String
      var scalarBitPatterns: [UInt32]
      var showsSeconds: Bool
      var uses24HourTime: Bool
      var showsDate: Bool
      var usesSystemTimeZone: Bool
      var utcOffsetMinutes: Int32
      var resolvedRTFD: Data?
      var outlineDescriptions: [String]
      var webWidgetDescriptions: [String] = []

      init(name: String, component: TextOverlayComponent) {
        self.name = name
        scalarBitPatterns = [
          component.destinationX.bitPattern,
          component.destinationY.bitPattern,
          component.destinationWidth.bitPattern,
          component.destinationHeight.bitPattern,
          component.fontSize?.bitPattern ?? 0,
          component.foregroundRed.bitPattern,
          component.foregroundGreen.bitPattern,
          component.foregroundBlue.bitPattern,
          component.foregroundAlpha.bitPattern,
        ]
        showsSeconds = component.showsSeconds
        uses24HourTime = component.uses24HourTime
        showsDate = component.showsDate
        usesSystemTimeZone = component.usesSystemTimeZone
        utcOffsetMinutes = component.utcOffsetMinutes
        resolvedRTFD = component.resolvedRTFD
        outlineDescriptions = component.outlines.map { "\($0.thickness.bitPattern):\($0.color)" }
      }

      init(name: String, component: WebWidgetComponent) {
        self.name = name
        scalarBitPatterns = [
          component.destinationX.bitPattern,
          component.destinationY.bitPattern,
          component.destinationWidth.bitPattern,
          component.destinationHeight.bitPattern,
        ]
        showsSeconds = false
        uses24HourTime = false
        showsDate = false
        usesSystemTimeZone = false
        utcOffsetMinutes = 0
        resolvedRTFD = nil
        outlineDescriptions = []
        webWidgetDescriptions = [
          component.url, "\(component.viewportWidth)x\(component.viewportHeight)",
          "\(component.frameRate)",
        ]
      }
    }

    var steps: [Step]
    var outputWidth: Int
    var outputHeight: Int
  }

}
