// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRendering
import LDTXVideoComposition
import Metal
import OSLog

/// Places every overlay step (Clock, Dynamic Text, and Web Widget) in the texture store and
/// runs the Clock overlay runtimes. Confined to its producer queue; never synchronized from the
/// frame-render loop.
// @unchecked Sendable: `entriesByStepName`, `webWidgetGenerationsByStepName`, and
// `textureStore` are touched only on the
// `ProgramOverlayProducer` serial queue that owns this registry (its sole user), `draining` is a
// thread-safe `DispatchGroup`, and the other members are immutable `let`s.
final class ProgramOverlayRegistry: @unchecked Sendable {
  private struct Entry {
    var runtime: TextOverlayRuntime
    var generation: UUID
  }

  struct Placement {
    var destinationRect: SIMD4<UInt32>
    var sourceRect: SIMD4<Float>
    var pixelWidth: Int
    var pixelHeight: Int
  }

  /// A completed texture can be shared by Programs with different placements.
  /// Keep only the values needed to compare layouts and clip the retained raster.
  struct Layout: Equatable, Sendable {
    let rect: SIMD4<Float>
    let outputWidth: Int
    let outputHeight: Int
    let usesNativeSize: Bool

    init?(_ step: CompositeProgramStep, outputWidth: Int, outputHeight: Int) {
      switch step.component {
      case .webWidget(let widget):
        rect = SIMD4(
          widget.destinationX, widget.destinationY, widget.destinationWidth,
          widget.destinationHeight)
        usesNativeSize = false
      case .textOverlay(let text):
        rect = SIMD4(
          text.destinationX, text.destinationY, text.destinationWidth, text.destinationHeight)
        usesNativeSize = text.fontSize != nil && text.resolvedRTFD == nil
      default: return nil
      }
      self.outputWidth = outputWidth
      self.outputHeight = outputHeight
    }

    func placement(nativeSize: SIMD2<Float>? = nil) -> Placement? {
      guard outputWidth > 0, outputHeight > 0 else { return nil }
      var width = rect.z
      var height = rect.w
      if let nativeSize {
        width *= nativeSize.x / Float(outputWidth)
        height *= nativeSize.y / Float(outputHeight)
      }
      return ProgramOverlayRegistry.placement(
        destinationX: rect.x, destinationY: rect.y, destinationWidth: width,
        destinationHeight: height, outputWidth: outputWidth, outputHeight: outputHeight)
    }
  }

  private let currentTimeProvider: any ClockCurrentTimeProviding
  private let renderer: MetalTextOverlayRenderer
  private var entriesByStepName: [String: Entry] = [:]
  /// Web Widget entries attached to `webWidgets`, whose runtimes publish into them.
  private var webWidgetGenerationsByStepName: [String: UUID] = [:]
  private let webWidgets: WebWidgetPublicationBoard?
  private var textureStore = ProgramOverlayTextureStore()
  private let draining = DispatchGroup()

  init(
    device: MTLDevice,
    currentTimeProvider: any ClockCurrentTimeProviding,
    webWidgets: WebWidgetPublicationBoard? = nil
  ) throws {
    self.currentTimeProvider = currentTimeProvider
    self.webWidgets = webWidgets
    renderer = try MetalTextOverlayRenderer(device: device)
  }

  func synchronize(
    composite: CompositeProgramDefinition,
    outputWidth: Int,
    outputHeight: Int,
    textures: ProgramOverlayTextureStore? = nil
  ) {
    if let textures, textures !== textureStore {
      deactivateAll()
      textureStore = textures
    }
    var activeStepNames: Set<String> = []
    for step in composite.steps {
      guard let layout = Layout(step, outputWidth: outputWidth, outputHeight: outputHeight) else {
        continue
      }
      if case .webWidget(let component) = step.component {
        guard let placement = layout.placement() else { continue }
        activeStepNames.insert(step.name)
        let generation = webWidgetGenerationsByStepName[step.name] ?? UUID()
        webWidgetGenerationsByStepName[step.name] = generation
        textureStore.place(
          step.name, generation: generation, layout: layout,
          destination: placement.destinationRect, source: placement.sourceRect)
        webWidgets?.attach(
          step.name, store: textureStore, generation: generation,
          scale: Self.webWidgetScale(
            component, outputWidth: outputWidth, outputHeight: outputHeight))
        continue
      }
      guard case .textOverlay(let component) = step.component else { continue }
      var nativeSize: SIMD2<Float>?
      var preservesRaster = false
      if layout.usesNativeSize {
        guard outputWidth > 0, outputHeight > 0 else { continue }
        let size: SIMD2<Float>
        if let renderedSize = renderer.naturalClockSize(for: component) {
          size = renderedSize
        } else {
          Logger(subsystem: "tokyo.kaito.ldtx", category: "overlay-producer").error(
            "Clock extent exceeds the rendering limits; retaining its previous texture.")
          guard let texture = entriesByStepName[step.name]?.runtime.retainedOverlay() else {
            continue
          }
          size = SIMD2(Float(texture.colorTexture.width), Float(texture.colorTexture.height))
          preservesRaster = true
        }
        nativeSize = size
      }
      guard var placement = layout.placement(nativeSize: nativeSize) else {
        if preservesRaster, let entry = entriesByStepName[step.name] {
          activeStepNames.insert(step.name)
          textureStore.place(
            step.name, generation: entry.generation, layout: layout,
            destination: .zero, source: SIMD4(0, 0, 1, 1))
        }
        continue
      }
      // Rasterize at the authored font size. The compositor applies layer scale
      // to the whole retained image, including padding and outlines.
      if let nativeSize {
        placement.pixelWidth = Int(nativeSize.x)
        placement.pixelHeight = Int(nativeSize.y)
      }
      activeStepNames.insert(step.name)

      if let entry = entriesByStepName[step.name] {
        textureStore.place(
          step.name, generation: entry.generation, layout: layout,
          destination: placement.destinationRect, source: placement.sourceRect)
        if !preservesRaster {
          entry.runtime.update(
            component: component,
            pixelWidth: placement.pixelWidth,
            pixelHeight: placement.pixelHeight
          )
        }
        continue
      }

      let generation = UUID()
      textureStore.place(
        step.name, generation: generation, layout: layout,
        destination: placement.destinationRect, source: placement.sourceRect)
      let runtime = TextOverlayRuntime(
        component: component,
        pixelWidth: placement.pixelWidth,
        pixelHeight: placement.pixelHeight,
        currentTimeProvider: currentTimeProvider,
        renderer: renderer,
        overlayDidChange: { [textureStore] texture in
          textureStore.publish(texture, name: step.name, generation: generation)
        }
      )
      entriesByStepName[step.name] = Entry(
        runtime: runtime,
        generation: generation
      )
      runtime.activate()
    }

    let removedStepNames = Set(entriesByStepName.keys).subtracting(activeStepNames)
    for stepName in removedStepNames {
      if let runtime = entriesByStepName.removeValue(forKey: stepName)?.runtime { retire(runtime) }
    }
    for name in webWidgetGenerationsByStepName.keys where !activeStepNames.contains(name) {
      webWidgets?.detach(name, store: textureStore)
      webWidgetGenerationsByStepName.removeValue(forKey: name)
    }
    textureStore.retain(activeStepNames)
  }

  func retainedTexture(forStepNamed stepName: String) -> RetainedTextureComponent? {
    textureStore.snapshot()[stepName]
  }

  func placement(forStepNamed stepName: String) -> ProgramOverlayTextureStore.Placement? {
    textureStore.placement(forStepNamed: stepName)
  }

  func deactivateAll(completionHandler: @escaping @Sendable () -> Void = {}) {
    textureStore.retain([])
    for name in webWidgetGenerationsByStepName.keys {
      webWidgets?.detach(name, store: textureStore)
    }
    webWidgetGenerationsByStepName.removeAll()
    let entries = entriesByStepName.values
    entriesByStepName.removeAll()
    for entry in entries {
      retire(entry.runtime)
    }
    draining.notify(queue: .global(qos: .utility), execute: completionHandler)
  }

  private func retire(_ runtime: TextOverlayRuntime) {
    draining.enter()
    runtime.deactivateAndDrain { [draining, runtime] in
      withExtendedLifetime(runtime) { draining.leave() }
    }
  }

  deinit {
    deactivateAll()
  }

  /// Target pixels per CSS pixel at which a Web Widget step is drawn.
  static func webWidgetScale(
    _ component: WebWidgetComponent, outputWidth: Int, outputHeight: Int
  ) -> Float {
    guard component.viewportWidth > 0, component.viewportHeight > 0 else { return 1 }
    let x = abs(component.destinationWidth) * Float(outputWidth) / Float(component.viewportWidth)
    let y =
      abs(component.destinationHeight) * Float(outputHeight) / Float(component.viewportHeight)
    let scale = max(x, y)
    return scale.isFinite ? scale : 1
  }

  /// Places a Canvas-normalized destination in output pixels, clipping it to the output.
  /// Negative extents mirror the source.
  private static func placement(
    destinationX: Float,
    destinationY: Float,
    destinationWidth: Float,
    destinationHeight: Float,
    outputWidth: Int,
    outputHeight: Int
  ) -> Placement? {
    let width = max(outputWidth, 0)
    let height = max(outputHeight, 0)
    guard width > 0, height > 0 else { return nil }
    let pixelWidth = intendedSize(destinationWidth, dimension: width)
    let pixelHeight = intendedSize(destinationHeight, dimension: height)
    guard pixelWidth > 0, pixelHeight > 0,
      let horizontal = clippedAxis(
        origin: destinationX + min(destinationWidth, 0),
        intendedSize: pixelWidth,
        dimension: width
      ),
      let vertical = clippedAxis(
        origin: destinationY + min(destinationHeight, 0),
        intendedSize: pixelHeight,
        dimension: height
      )
    else { return nil }
    return Placement(
      destinationRect: SIMD4<UInt32>(
        UInt32(horizontal.start),
        UInt32(vertical.start),
        UInt32(horizontal.end),
        UInt32(vertical.end)
      ),
      sourceRect: SIMD4<Float>(
        destinationWidth < 0 ? 1 - horizontal.sourceStart : horizontal.sourceStart,
        destinationHeight < 0 ? 1 - vertical.sourceStart : vertical.sourceStart,
        destinationWidth < 0 ? 1 - horizontal.sourceEnd : horizontal.sourceEnd,
        destinationHeight < 0 ? 1 - vertical.sourceEnd : vertical.sourceEnd
      ),
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight
    )
  }

  private static func intendedSize(_ normalized: Float, dimension: Int) -> Int {
    guard normalized.isFinite, normalized != 0 else { return 0 }
    let pixels = min(abs(Double(normalized)) * Double(dimension), 16_384)
    return Int(pixels.rounded(.down))
  }

  private static func clippedAxis(
    origin normalizedOrigin: Float,
    intendedSize: Int,
    dimension: Int
  ) -> (start: Int, end: Int, sourceStart: Float, sourceEnd: Float)? {
    guard normalizedOrigin.isFinite else { return nil }
    let unboundedOrigin = (Double(normalizedOrigin) * Double(dimension)).rounded(.down)
    let origin = Int(max(min(unboundedOrigin, Double(Int.max / 4)), Double(Int.min / 4)))
    let start = max(origin, 0)
    let end = min(origin + intendedSize, dimension)
    guard start < end else { return nil }
    return (
      start,
      end,
      Float(start - origin) / Float(intendedSize),
      Float(end - origin) / Float(intendedSize)
    )
  }
}
