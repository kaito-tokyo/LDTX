// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Connects each Web Widget runtime to the canvases that show it.
///
/// A canvas's overlay registry attaches its texture store entry for a Web Widget step while the
/// step is placed on that canvas, and detaches it when the step leaves. The runtime publishes each
/// frame to every attached entry, and draws only while at least one is attached. Steps are named
/// by the Workspace, so the same Web Widget has the same name on every canvas.
// @unchecked Sendable: All mutable state is read and written only inside `lock`; the texture store
// is itself thread-safe and publishing to it never calls back into the board.
public final class WebWidgetPublicationBoard: @unchecked Sendable {
  private struct Sink {
    var store: ProgramOverlayTextureStore
    var generation: UUID
    /// Target pixels per CSS pixel at which the canvas draws the widget.
    var scale: Float
  }

  /// What a runtime needs to draw a frame.
  struct Demand: Equatable {
    var isVisible: Bool
    /// The largest scale at which any attached canvas draws the widget.
    var scale: Float
  }

  private let lock = NSLock()
  private var sinks: [String: [ObjectIdentifier: Sink]] = [:]
  private var latest: [String: RetainedOverlayTexture] = [:]
  /// The runtime generation allowed to publish under each name.
  private var publishers: [String: UUID] = [:]

  public init() {}

  func attach(
    _ name: String, store: ProgramOverlayTextureStore, generation: UUID, scale: Float
  ) {
    let texture: RetainedOverlayTexture? = lock.withLock {
      let key = ObjectIdentifier(store)
      let previous = sinks[name]?[key]
      sinks[name, default: [:]][key] = Sink(store: store, generation: generation, scale: scale)
      return previous?.generation == generation ? nil : latest[name]
    }
    // A newly attached entry shows the latest frame without waiting for the next one.
    if let texture { store.publish(texture, name: name, generation: generation) }
  }

  func detach(_ name: String, store: ProgramOverlayTextureStore) {
    lock.withLock {
      sinks[name]?.removeValue(forKey: ObjectIdentifier(store))
      if sinks[name]?.isEmpty == true { sinks.removeValue(forKey: name) }
    }
  }

  func demand(_ name: String) -> Demand {
    lock.withLock {
      let attached = sinks[name]?.values ?? [:].values
      return Demand(
        isVisible: !attached.isEmpty, scale: attached.map(\.scale).max() ?? 1)
    }
  }

  /// Lets the runtime of `generation` publish under `name`, and forgets any earlier runtime's
  /// frames.
  func register(_ name: String, generation: UUID) {
    lock.withLock {
      publishers[name] = generation
      latest.removeValue(forKey: name)
    }
  }

  /// Stops the runtime of `generation` from publishing under `name`. A later runtime is not
  /// affected.
  func retire(_ name: String, generation: UUID) {
    lock.withLock {
      guard publishers[name] == generation else { return }
      publishers.removeValue(forKey: name)
      latest.removeValue(forKey: name)
    }
  }

  /// Publishes a frame to every attached entry. Frames from a retired or replaced runtime are
  /// dropped.
  @discardableResult
  func publish(_ texture: RetainedOverlayTexture, name: String, generation: UUID) -> Bool {
    let targets: [Sink]? = lock.withLock {
      guard publishers[name] == generation else { return nil }
      latest[name] = texture
      return sinks[name].map { Array($0.values) } ?? []
    }
    guard let targets else { return false }
    for sink in targets {
      sink.store.publish(texture, name: name, generation: sink.generation)
    }
    return true
  }
}
