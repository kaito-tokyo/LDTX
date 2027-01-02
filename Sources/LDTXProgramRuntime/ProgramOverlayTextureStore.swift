// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXVideoComposition

/// The compositor reads immutable completed textures. Only the independent producer publishes.
// @unchecked Sendable: `entries` is read and written only inside `lock`, and the published
// `RetainedOverlayTexture` values are immutable once stored.
public final class ProgramOverlayTextureStore: @unchecked Sendable {
  fileprivate struct Entry: Sendable {
    var generation: UUID
    var layout: ProgramOverlayRegistry.Layout?
    var destination: SIMD4<UInt32>
    var source: SIMD4<Float>
    var texture: RetainedOverlayTexture?

    var component: RetainedTextureComponent? {
      guard let texture else { return nil }
      return RetainedTextureComponent(
        colorTexture: texture.colorTexture, alphaTexture: texture.alphaTexture,
        destinationRect: destination, sourceRect: source, owner: texture)
    }
  }
  private let lock = NSLock()
  private var entries: [String: Entry] = [:]

  /// Where a step's texture is drawn, in output pixels, and which part of the texture is drawn.
  struct Placement: Equatable {
    var destinationRect: SIMD4<UInt32>
    var sourceRect: SIMD4<Float>
  }

  public init() {}

  /// Hold the published textures and their placement together until render.
  struct Snapshot: Sendable {
    fileprivate let entries: [String: Entry]

    subscript(_ name: String) -> RetainedTextureComponent? { entries[name]?.component }

    /// Until the producer catches up, draw an existing texture at this tick's
    /// location. Never change the store or a previous tick's placement.
    func component(for step: CompositeProgramStep, outputWidth: Int, outputHeight: Int)
      -> RetainedTextureComponent?
    {
      guard let entry = entries[step.name], var texture = entry.component else { return nil }
      guard let previous = entry.layout,
        let current = ProgramOverlayRegistry.Layout(
          step, outputWidth: outputWidth, outputHeight: outputHeight),
        current != previous
      else { return texture }
      let size =
        current.usesNativeSize
        ? SIMD2(Float(texture.colorTexture.width), Float(texture.colorTexture.height)) : nil
      guard let placement = current.placement(nativeSize: size) else { return nil }
      texture.destinationRect = placement.destinationRect
      texture.sourceRect = placement.sourceRect
      return texture
    }
  }

  func retainedSnapshot() -> Snapshot {
    lock.withLock { Snapshot(entries: entries) }
  }

  public func snapshot() -> [String: RetainedTextureComponent] {
    retainedSnapshot().entries.compactMapValues(\.component)
  }

  /// The placement of a step, whether or not its texture has been published.
  func placement(forStepNamed name: String) -> Placement? {
    lock.withLock {
      entries[name].map { Placement(destinationRect: $0.destination, sourceRect: $0.source) }
    }
  }

  func place(
    _ name: String, generation: UUID, layout: ProgramOverlayRegistry.Layout? = nil,
    destination: SIMD4<UInt32>, source: SIMD4<Float>
  ) {
    lock.withLock {
      let texture = entries[name].flatMap { $0.generation == generation ? $0.texture : nil }
      entries[name] = Entry(
        generation: generation, layout: layout, destination: destination, source: source,
        texture: texture)
    }
  }

  func publish(_ texture: RetainedOverlayTexture, name: String, generation: UUID) {
    lock.withLock {
      guard entries[name]?.generation == generation else { return }
      entries[name]?.texture = texture
    }
  }

  func retain(_ names: Set<String>) {
    lock.withLock { entries = entries.filter { names.contains($0.key) } }
  }
}
