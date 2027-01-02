// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreText
import CoreVideo
import Foundation
import LDTXCorelibs
@testable import LDTXProgramRuntime
import LDTXRichText
import Metal
import Testing

extension TextOverlayRuntimeIntegrationTestSuite {
  @Test("LUB-1054: Oversized clock refresh preserves previous texture")
  func oversizedClockRefreshPreservesPreviousTexture() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device, currentTimeProvider: FixedClockCurrentTimeProvider(date: Date()))
    defer { registry.deactivateAll() }
    var component = TextOverlayComponent(fontSize: 48)
    func synchronize() {
      registry.synchronize(
        composite: .init(steps: [.init(id: "clock", component: .textOverlay(component))]),
        outputWidth: 1920, outputHeight: 1080)
    }
    synchronize()
    waitUntil(timeout: 2) { registry.retainedTexture(forStepNamed: "clock") != nil }
    let previous = try require(registry.retainedTexture(forStepNamed: "clock"))
    component.fontSize = 20_000
    synchronize()
    let retained = try require(registry.retainedTexture(forStepNamed: "clock"))
    expectTrue(retained.colorTexture === previous.colorTexture)
    component.destinationX = 0.25
    component.destinationY = 0.125
    component.destinationWidth = 0.5
    component.destinationHeight = 2
    synchronize()
    let moved = try require(registry.retainedTexture(forStepNamed: "clock"))
    expectTrue(moved.colorTexture === previous.colorTexture)
    expectEqual(
      moved.destinationRect,
      SIMD4(
        480, 135, 480 + UInt32(previous.colorTexture.width / 2),
        135 + UInt32(previous.colorTexture.height * 2)))
    component.destinationX = -0.01
    synchronize()
    let clipped = try require(registry.retainedTexture(forStepNamed: "clock"))
    expectEqual(clipped.destinationRect.x, 0)
    expectTrue(clipped.sourceRect.x > 0)
    component.destinationX = 2
    synchronize()
    expectEqual(registry.retainedTexture(forStepNamed: "clock")?.destinationRect, .zero)
    component.destinationX = 0.25
    synchronize()
    let returned = try require(registry.retainedTexture(forStepNamed: "clock"))
    expectTrue(returned.colorTexture === previous.colorTexture)
    expectEqual(returned.destinationRect, moved.destinationRect)
    registry.synchronize(composite: .init(steps: []), outputWidth: 1920, outputHeight: 1080)
    expectTrue(registry.retainedTexture(forStepNamed: "clock") == nil)
  }

  @Test("LUB-1054: Natural clock extent includes both outlines")
  func naturalClockExtentIncludesBothOutlines() throws {
    let renderer = try MetalTextOverlayRenderer(device: require(MTLCreateSystemDefaultDevice()))
    var component = TextOverlayComponent(fontSize: 48)
    let plain = try require(renderer.naturalClockSize(for: component))
    component.outlines = [
      ClockTextOutline(thickness: 8, color: "black"),
      ClockTextOutline(thickness: 8, color: "white"),
    ]
    let outlined = try require(renderer.naturalClockSize(for: component))
    expectEqual(outlined, plain + SIMD2<Float>(repeating: 32))
    for thickness: Float in [64, 65, 20_000] {
      component.outlines = [
        ClockTextOutline(thickness: thickness, color: "black"),
        ClockTextOutline(thickness: thickness, color: "white"),
      ]
      let capped = try require(renderer.naturalClockSize(for: component))
      expectEqual(capped, plain + SIMD2<Float>(repeating: 256))
    }
    component.outlines = [ClockTextOutline(thickness: .infinity, color: "black")]
    expectEqual(renderer.naturalClockSize(for: component), plain)
  }

  @Test("Bundled Clock metrics match the renderer without a Metal device")
  func bundledClockMetricsMatchRenderer() throws {
    let renderer = try MetalTextOverlayRenderer(device: require(MTLCreateSystemDefaultDevice()))
    var component = TextOverlayComponent(fontSize: 48)
    component.showsDate = true
    component.outlines = [ClockTextOutline(thickness: 4, color: "black")]
    let expected = try require(renderer.naturalClockSize(for: component))
    expectEqual(TextOverlayMetrics.naturalPixelSize(for: component), expected)
    component.fontSize = nil
    expectTrue(TextOverlayMetrics.naturalPixelSize(for: component) == nil)
  }

  @Test("LUB-1054: Font sized clock uses native raster before layer scaling on either canvas")
  func fontSizedClockUsesNativeRasterBeforeLayerScalingOnEitherCanvas() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    let component = TextOverlayComponent(
      destinationWidth: 0.5, destinationHeight: 0.5, fontSize: 48)
    let native = try require(renderer.naturalClockSize(for: component))
    for (width, height) in [(1920, 1080), (1080, 1920)] {
      let registry = try ProgramOverlayRegistry(
        device: device,
        currentTimeProvider: FixedClockCurrentTimeProvider(
          date: Date(timeIntervalSince1970: 1_700_000_000)))
      defer { registry.deactivateAll() }
      registry.synchronize(
        composite: .init(steps: [.init(id: "font-sized", component: .textOverlay(component))]),
        outputWidth: width, outputHeight: height)
      waitUntil(timeout: 2) { registry.retainedTexture(forStepNamed: "font-sized") != nil }
      let texture = try require(registry.retainedTexture(forStepNamed: "font-sized"))
      expectEqual(texture.colorTexture.width, Int(native.x))
      expectEqual(texture.colorTexture.height, Int(native.y))
      expectEqual(texture.destinationRect.z, UInt32((native.x * 0.5).rounded(.down)))
      expectEqual(texture.destinationRect.w, UInt32((native.y * 0.5).rounded(.down)))
    }
  }

  @Test("LUB-1054: Font size determines natural extent and retained texture")
  func fontSizeDeterminesNaturalExtentAndRetainedTexture() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    let small = TextOverlayComponent(fontSize: 24)
    var large = small
    large.fontSize = 48
    let smallSize = try require(renderer.naturalClockSize(for: small))
    let largeSize = try require(renderer.naturalClockSize(for: large))
    expectTrue(largeSize.x > smallSize.x && largeSize.y > smallSize.y)
    var dated = large
    dated.showsDate = true
    let dateSize = try require(renderer.naturalClockSize(for: dated))
    expectTrue(dateSize.y > largeSize.y)
    let rendered = try renderer.renderTextOverlay(
      .init(
        text: "12:34:56", component: large,
        pixelWidth: Int(largeSize.x), pixelHeight: Int(largeSize.y)))
    expectEqual(rendered.colorTexture.width, Int(largeSize.x))
    expectEqual(rendered.colorTexture.height, Int(largeSize.y))
    let alpha = try readR8Texture(require(rendered.alphaTexture), using: device)
    expectEqual(alpha.min(), 0)
    expectTrue(alpha.contains { $0 > 0 })
    large.fontSize = .infinity
    expectTrue(renderer.naturalClockSize(for: large) == nil)
  }
}

@Suite(.tags(.hard), .serialized)
struct TextOverlayRuntimeIntegrationTestSuite {
  @Test("LUB-1054: Deactivate drain waits for in flight render")
  func deactivateDrainWaitsForInFlightRender() async throws {
    let renderer = ClockOverlayRendererSpy(
      device: try require(MTLCreateSystemDefaultDevice()), blocksFirstCall: true)
    let runtime = TextOverlayRuntime(component: TextOverlayComponent(), renderer: renderer)
    runtime.activate()
    guard renderer.waitForFirstCall(timeout: 2) else {
      renderer.unblockFirstCall()
      Issue.record("Expected running overlay render")
      return
    }
    let completed = DrainCompletionCounter()
    let finished = AsyncStream<Void>.makeStream()
    runtime.deactivateAndDrain {
      completed.increment()
      finished.continuation.yield(())
      finished.continuation.finish()
    }
    expectEqual(completed.value, 0)
    renderer.unblockFirstCall()
    var events = finished.stream.makeAsyncIterator()
    _ = await events.next()
    expectEqual(completed.value, 1)
    expectTrue(runtime.retainedOverlay() == nil)
  }

  @Test("LUB-1054: Dynamic text size failure waits for configuration change")
  func dynamicTextSizeFailureWaitsForConfigurationChange() async throws {
    let renderer = ClockOverlayRendererSpy(
      device: try unwrap(MTLCreateSystemDefaultDevice()), failingCalls: [1],
      failure: .invalidTextureSize)
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("text")
    let queue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.invalid-size")
    let scheduler = ManualTextOverlayScheduler()
    let runtime = TextOverlayRuntime(
      component: component, pixelWidth: 16_384, pixelHeight: 16_384,
      renderer: renderer, rendererQueue: queue, scheduler: scheduler)
    defer { runtime.deactivate() }
    runtime.activate()
    queue.sync {}
    for _ in 0..<10 { runtime.update(component: component) }
    queue.sync {}
    expectEqual(scheduler.armedCount, 0)
    scheduler.fire()
    queue.sync {}
    expectEqual(renderer.requests.count, 1)
    expectTrue(runtime.retainedOverlay() == nil)
    runtime.update(component: component, pixelWidth: 256, pixelHeight: 96)
    try await waitForClock(timeout: 3) { runtime.retainedOverlay() != nil }
    expectEqual(renderer.requests.count, 2)
  }

  @Test("LUB-1054: Dynamic text retries failures without updates and stops after success")
  func dynamicTextRetriesFailuresWithoutUpdatesAndStopsAfterSuccess() async throws {
    let renderer = ClockOverlayRendererSpy(
      device: try unwrap(MTLCreateSystemDefaultDevice()), failingCalls: [1, 3])
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("first")
    let queue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.retry")
    let scheduler = ManualTextOverlayScheduler()
    let runtime = TextOverlayRuntime(
      component: component, renderer: renderer, rendererQueue: queue, scheduler: scheduler)
    defer { runtime.deactivate() }
    runtime.activate()
    queue.sync {}
    expectEqual(renderer.requests.count, 1)
    expectEqual(scheduler.armedCount, 1)
    scheduler.fire()
    queue.sync {}
    expectEqual(renderer.requests.count, 2)
    expectEqual(scheduler.armedCount, 0)
    let firstTexture = try unwrap(runtime.retainedOverlay())
    component.resolvedRTFD = try richTextData("second")
    runtime.update(component: component)
    queue.sync {}
    expectEqual(renderer.requests.count, 3)
    expectTrue(runtime.retainedOverlay() === firstTexture)
    expectEqual(scheduler.armedCount, 1)
    scheduler.fire()
    queue.sync {}
    expectEqual(renderer.requests.count, 4)
    expectTrue(runtime.retainedOverlay() !== firstTexture)
    expectEqual(scheduler.armedCount, 0)
    scheduler.fire()
    queue.sync {}
    expectEqual(renderer.requests.count, 4)
  }

  @Test("LUB-1054: Dynamic text deactivation cancels pending retry")
  func dynamicTextDeactivationCancelsPendingRetry() async throws {
    let renderer = ClockOverlayRendererSpy(
      device: try unwrap(MTLCreateSystemDefaultDevice()), failingCalls: [1])
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("text")
    let queue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.retry-cancellation")
    let scheduler = ManualTextOverlayScheduler()
    let runtime = TextOverlayRuntime(
      component: component, renderer: renderer, rendererQueue: queue, scheduler: scheduler)
    runtime.activate()
    queue.sync {}
    expectEqual(scheduler.armedCount, 1)
    runtime.deactivate()
    expectEqual(scheduler.armedCount, 0)
    scheduler.fire()
    queue.sync {}
    expectEqual(renderer.requests.count, 1)
    expectTrue(runtime.retainedOverlay() == nil)
  }

  @Test("LUB-1054: Rich text preserves colors and font sizes without shrinking")
  func richTextPreservesColorsAndFontSizesWithoutShrinking() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    let text = NSMutableAttributedString(
      string: "Red ",
      attributes: [.font: NSFont(name: "Helvetica-Bold", size: 48)!, .foregroundColor: NSColor.red])
    text.append(
      NSAttributedString(
        string: "Blue",
        attributes: [
          .font: NSFont(name: "Helvetica-Oblique", size: 24)!, .foregroundColor: NSColor.blue,
        ]))
    var component = TextOverlayComponent()
    component.resolvedRTFD = try LDTXRichTextDocument(text).rtfd
    let overlay = try renderer.renderTextOverlay(
      .init(text: "", component: component, pixelWidth: 256, pixelHeight: 80))
    let alpha = try readR8Texture(unwrap(overlay.alphaTexture), using: device)
    var color = [UInt16](repeating: 0, count: 256 * 80)
    color.withUnsafeMutableBytes {
      overlay.colorTexture.getBytes(
        $0.baseAddress!, bytesPerRow: 512, from: MTLRegionMake2D(0, 0, 256, 80), mipmapLevel: 0)
    }
    let redPixels = color.indices.filter {
      alpha[$0] > 128 && (color[$0] >> 11) > 20 && (color[$0] & 31) < 5
    }
    let bluePixels = color.indices.filter {
      alpha[$0] > 128 && (color[$0] & 31) > 20 && (color[$0] >> 11) < 5
    }
    expectTrue(!redPixels.isEmpty)
    expectTrue(!bluePixels.isEmpty)
    let redRows = Set(redPixels.map { $0 / 256 })
    let blueRows = Set(bluePixels.map { $0 / 256 })
    expectTrue(redRows.count > blueRows.count)
    let bitmap = try unwrap(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 256, pixelsHigh: 80, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 1024, bitsPerPixel: 32))
    for index in color.indices {
      let p = bitmap.bitmapData! + index * 4
      p[0] = UInt8((color[index] >> 11) * 255 / 31)
      p[1] = UInt8(((color[index] >> 5) & 63) * 255 / 63)
      p[2] = UInt8((color[index] & 31) * 255 / 31)
      p[3] = alpha[index]
    }
    try unwrap(bitmap.representation(using: .png, properties: [:])).write(
      to: URL(fileURLWithPath: "/tmp/ldtx-rtfd-render.png"))
    // Adding text beyond a one-line frame must not reduce the first glyph's size.
    func cropped(_ value: String) throws -> [UInt8] {
      var component = TextOverlayComponent()
      component.resolvedRTFD = try richTextData(value)
      let output = try renderer.renderTextOverlay(
        .init(text: "", component: component, pixelWidth: 40, pixelHeight: 60))
      return try readR8Texture(unwrap(output.alphaTexture), using: device)
    }
    try expectEqual(cropped("M"), cropped(String(repeating: "M", count: 30)))
  }

  @Test("LUB-1054: Dynamic text rejects excessive raster memory before allocation")
  func dynamicTextRejectsExcessiveRasterMemoryBeforeAllocation() throws {
    let renderer = try MetalTextOverlayRenderer(device: unwrap(MTLCreateSystemDefaultDevice()))
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("Text")
    for (width, height) in [(16_384, 16_384), (4096, 2049)] {
      do {
        _ = try renderer.renderTextOverlay(
          .init(text: "Text", component: component, pixelWidth: width, pixelHeight: height))
        Issue.record("Expected oversized Dynamic Text to be rejected")
      } catch MetalTextOverlayRendererError.invalidTextureSize {}
    }
    // Exercise the inclusive budget boundary without drawing millions of glyph pixels.
    let overlay = try renderer.renderTextOverlay(
      .init(text: "", component: component, pixelWidth: 4096, pixelHeight: 2048))
    expectEqual(overlay.colorTexture.width, 4096)
    expectEqual(overlay.colorTexture.height, 2048)
  }

  @Test("LUB-1054: Dynamic text texture preserves upright glyph orientation")
  func dynamicTextTexturePreservesUprightGlyphOrientation() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("F")
    let overlay = try renderer.renderTextOverlay(
      .init(
        text: "F", component: component, pixelWidth: 128, pixelHeight: 128))
    let alpha = try readR8Texture(unwrap(overlay.alphaTexture), using: device)
    let rows = (0..<128).map { y in alpha[(y * 128)..<((y + 1) * 128)].filter { $0 > 128 }.count }
    let top = try unwrap(rows.firstIndex(where: { $0 > 0 }))
    let bottom = try unwrap(rows.lastIndex(where: { $0 > 0 }))
    let quarter = max(1, (bottom - top + 1) / 4)
    // F's top bar is wider than its lower stem. An inverted bitmap reverses this.
    assertGreaterThan(
      rows[top..<(top + quarter)].reduce(0, +), rows[(bottom - quarter + 1)...bottom].reduce(0, +))
  }

  @Test("LUB-1054: Dynamic text updates without polling time")
  func dynamicTextUpdatesWithoutPollingTime() async throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let time = CountingClockCurrentTimeProvider(date: Date())
    let renderer = ClockOverlayRendererSpy(device: device)
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("first")
    let queue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.no-polling")
    let scheduler = ManualTextOverlayScheduler()
    let runtime = TextOverlayRuntime(
      component: component, currentTimeProvider: time, renderer: renderer,
      rendererQueue: queue, scheduler: scheduler)
    defer { runtime.deactivate() }
    runtime.activate()
    queue.sync {}
    assertEqual(renderer.requests.count, 1)
    assertEqual(scheduler.armedCount, 0)
    scheduler.fire()
    queue.sync {}
    assertEqual(renderer.requests.count, 1)
    assertEqual(time.invocationCount, 0)
    component.resolvedRTFD = try richTextData("second")
    runtime.update(component: component)
    queue.sync {}
    assertEqual(renderer.requests.count, 2)
    assertEqual(renderer.requests.last?.component.resolvedRTFD, component.resolvedRTFD)
  }

  @Test("LUB-1054: Texture store rejects removed and replaced generations")
  func textureStoreRejectsRemovedAndReplacedGenerations() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let texture = try RetainedOverlayTexture(
      colorTexture: makeTexture(
        device: device, pixelFormat: .b5g6r5Unorm, width: 16, height: 16, usage: .shaderRead))
    let store = ProgramOverlayTextureStore()
    let old = UUID()
    let current = UUID()
    store.place(
      "text", generation: old, destination: .init(0, 0, 16, 16), source: .init(0, 0, 1, 1))
    store.place(
      "text", generation: current, destination: .init(0, 0, 16, 16), source: .init(0, 0, 1, 1))
    store.publish(texture, name: "text", generation: old)
    assertTrue(store.snapshot().isEmpty)
    store.publish(texture, name: "text", generation: current)
    assertNotNil(store.snapshot()["text"])
    let queued = store.retainedSnapshot()
    store.retain([])
    store.publish(texture, name: "text", generation: current)
    assertTrue(store.snapshot().isEmpty)
    assertTrue(queued["text"]?.owner === texture)
    assertEqual(queued["text"]?.destinationRect, SIMD4<UInt32>(0, 0, 16, 16))
  }

  @Test("LUB-1054: Dynamic text renders unicode and clears empty values")
  func dynamicTextRendersUnicodeAndClearsEmptyValues() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    var component = TextOverlayComponent()
    component.resolvedRTFD = try richTextData("勝利\nピカチュウ")
    let overlay = try renderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "", component: component, pixelWidth: 320, pixelHeight: 100))
    let alpha = try readR8Texture(unwrap(overlay.alphaTexture), using: device)
    assertEqual(alpha.min(), 0)
    assertEqual(alpha.first, 0)
    assertEqual(alpha.last, 0)
    assertGreaterThan(alpha.max() ?? 0, 0)
    component.resolvedRTFD = try richTextData("")
    let empty = try renderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "", component: component, pixelWidth: 320, pixelHeight: 100))
    let emptyAlpha = try readR8Texture(unwrap(empty.alphaTexture), using: device)
    assertEqual(emptyAlpha.max(), 0)
  }

  @Test("LUB-1054: Timer refreshes only while active and restarts after deactivation")
  func timerRefreshesOnlyWhileActiveAndRestartsAfterDeactivation() async throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let timeProvider = CountingClockCurrentTimeProvider(
      date: Date(timeIntervalSince1970: 1_700_000_000))
    let rendererQueue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.timer")
    let scheduler = ManualTextOverlayScheduler()
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(), currentTimeProvider: timeProvider,
      renderer: ClockOverlayRendererSpy(device: device), rendererQueue: rendererQueue,
      scheduler: scheduler)
    defer { runtime.deactivate() }

    runtime.activate()
    runtime.activate()
    rendererQueue.sync {}
    assertEqual(scheduler.armedCount, 1)
    let activeCount = timeProvider.invocationCount
    scheduler.fire()
    rendererQueue.sync {}
    assertEqual(timeProvider.invocationCount, activeCount + 1)
    runtime.deactivate()
    rendererQueue.sync {}
    assertEqual(scheduler.armedCount, 0)
    let stoppedCount = timeProvider.invocationCount
    scheduler.fire()
    rendererQueue.sync {}
    assertEqual(timeProvider.invocationCount, stoppedCount)

    runtime.activate()
    rendererQueue.sync {}
    assertEqual(scheduler.armedCount, 1)
    scheduler.fire()
    rendererQueue.sync {}
    assertEqual(timeProvider.invocationCount, stoppedCount + 2)
  }

  @Test("LUB-1054: Deinitialization cancels timer without retaining runtime")
  func deinitializationCancelsTimerWithoutRetainingRuntime() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let timeProvider = CountingClockCurrentTimeProvider(
      date: Date(timeIntervalSince1970: 1_700_000_000))
    let rendererQueue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.timer-deinit")
    let scheduler = ManualTextOverlayScheduler()
    weak var releasedRuntime: TextOverlayRuntime?
    do {
      let runtime = TextOverlayRuntime(
        component: TextOverlayComponent(), currentTimeProvider: timeProvider,
        renderer: ClockOverlayRendererSpy(device: device), rendererQueue: rendererQueue,
        scheduler: scheduler)
      releasedRuntime = runtime
      runtime.activate()
      rendererQueue.sync {}
      assertEqual(scheduler.armedCount, 1)
    }
    waitUntil(timeout: 2) { releasedRuntime == nil }
    assertEqual(scheduler.armedCount, 0)
    let stoppedCount = timeProvider.invocationCount
    scheduler.fire()
    rendererQueue.sync {}
    assertEqual(timeProvider.invocationCount, stoppedCount)
  }

  @Test("LUB-1054: Retained clock texture rejects invalid compositor contracts")
  func retainedClockTextureRejectsInvalidCompositorContracts() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let validColor = try makeTexture(
      device: device,
      pixelFormat: .b5g6r5Unorm,
      width: 16,
      height: 16,
      usage: .shaderRead
    )
    let validAlpha = try makeTexture(
      device: device,
      pixelFormat: .r8Unorm,
      width: 16,
      height: 16,
      usage: .shaderRead
    )

    assertNoThrow(
      try RetainedOverlayTexture(colorTexture: validColor, alphaTexture: validAlpha)
    )
    assertThrowsError(
      try RetainedOverlayTexture(
        colorTexture: makeTexture(
          device: device,
          pixelFormat: .rgba8Unorm,
          width: 16,
          height: 16,
          usage: .shaderRead
        )
      )
    ) { error in
      assertEqual(error as? RetainedOverlayTextureError, .colorTextureMustBeRGB565)
    }
    assertThrowsError(
      try RetainedOverlayTexture(
        colorTexture: makeTexture(
          device: device,
          pixelFormat: .b5g6r5Unorm,
          width: 16,
          height: 16,
          usage: .renderTarget
        )
      )
    ) { error in
      assertEqual(error as? RetainedOverlayTextureError, .colorTextureMustBeSampleable2D)
    }
    assertThrowsError(
      try RetainedOverlayTexture(
        colorTexture: validColor,
        alphaTexture: makeTexture(
          device: device,
          pixelFormat: .rgba8Unorm,
          width: 16,
          height: 16,
          usage: .shaderRead
        )
      )
    ) { error in
      assertEqual(error as? RetainedOverlayTextureError, .alphaTextureMustBeR8)
    }
    assertThrowsError(
      try RetainedOverlayTexture(
        colorTexture: validColor,
        alphaTexture: makeTexture(
          device: device,
          pixelFormat: .r8Unorm,
          width: 16,
          height: 16,
          usage: .renderTarget
        )
      )
    ) { error in
      assertEqual(error as? RetainedOverlayTextureError, .alphaTextureMustBeSampleable2D)
    }
    assertThrowsError(
      try RetainedOverlayTexture(
        colorTexture: validColor,
        alphaTexture: makeTexture(
          device: device,
          pixelFormat: .r8Unorm,
          width: 8,
          height: 16,
          usage: .shaderRead
        )
      )
    ) { error in
      assertEqual(error as? RetainedOverlayTextureError, .textureSizeMismatch)
    }
  }

  @Test("LUB-1054: Metal renderer creates retained rgb565 and r8 textures")
  func metalRendererCreatesRetainedRGB565AndR8Textures() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = try MetalTextOverlayRenderer(device: device)
    let translucent = try renderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "12:34:56",
        component: TextOverlayComponent(),
        pixelWidth: 320,
        pixelHeight: 96
      ))

    assertEqual(translucent.colorTexture.pixelFormat, .b5g6r5Unorm)
    assertEqual(translucent.alphaTexture?.pixelFormat, .r8Unorm)
    assertEqual(translucent.colorTexture.width, 320)
    assertEqual(translucent.colorTexture.height, 96)

    let malformed = try renderer.renderTextOverlay(
      TextOverlayRenderRequest(
        text: "12:34",
        component: TextOverlayComponent(
          foregroundRed: .nan,
          foregroundGreen: -1,
          foregroundBlue: 2,
          foregroundAlpha: .infinity
        ),
        pixelWidth: 128,
        pixelHeight: 64
      ))
    assertEqual(malformed.colorTexture.pixelFormat, .b5g6r5Unorm)
    assertEqual(malformed.alphaTexture?.pixelFormat, .r8Unorm)
  }

  @Test("LUB-1054: Metal renderer reports unavailable font without crashing")
  func metalRendererReportsUnavailableFontWithoutCrashing() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let missingFontURL = URL(fileURLWithPath: "/nonexistent/ldtx-clock-font.ttf")

    assertThrowsError(
      try MetalTextOverlayRenderer(device: device, fontURL: missingFontURL)
    ) { error in
      guard case MetalTextOverlayRendererError.fontDataUnavailable = error else {
        fail("Expected fontDataUnavailable, got \(error)")
        return
      }
    }
  }

  @Test("LUB-1054: Program clock registry retains texture only while clock is present")
  func programClockRegistryRetainsTextureOnlyWhileClockIsPresent() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device,
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      )
    )
    let step = CompositeProgramStep(
      id: "clock",
      component: .textOverlay(TextOverlayComponent())
    )
    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [step]),
      outputWidth: 640,
      outputHeight: 360
    )

    waitUntil(timeout: 2) {
      registry.retainedTexture(forStepNamed: step.name) != nil
    }

    registry.synchronize(
      composite: CompositeProgramDefinition(),
      outputWidth: 640,
      outputHeight: 360
    )
    assertNil(registry.retainedTexture(forStepNamed: step.name))
  }

  @Test(
    "LUB-1054: Program clock registry deactivates zero sized clock and reactivates when visible")
  func programClockRegistryDeactivatesZeroSizedClockAndReactivatesWhenVisible() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device,
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      )
    )
    let visibleStep = CompositeProgramStep(
      id: "clock",
      component: .textOverlay(TextOverlayComponent(destinationWidth: 0.5, destinationHeight: 0.2))
    )

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [visibleStep]),
      outputWidth: 640,
      outputHeight: 360
    )
    waitUntil(timeout: 2) {
      registry.retainedTexture(forStepNamed: visibleStep.name) != nil
    }

    let zeroSizedStep = CompositeProgramStep(
      id: visibleStep.id,
      component: .textOverlay(TextOverlayComponent(destinationWidth: 0, destinationHeight: 0.2))
    )
    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [zeroSizedStep]),
      outputWidth: 640,
      outputHeight: 360
    )
    assertNil(registry.retainedTexture(forStepNamed: visibleStep.name))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [visibleStep]),
      outputWidth: 640,
      outputHeight: 360
    )
    waitUntil(timeout: 2) {
      registry.retainedTexture(forStepNamed: visibleStep.name) != nil
    }

    registry.deactivateAll()
  }

  @Test("LUB-1054: Clock destination rect clamps extreme output dimensions without trapping")
  func clockDestinationRectClampsExtremeOutputDimensionsWithoutTrapping() {
    let rect = TextOverlayComponent(
      destinationX: 0,
      destinationY: 0,
      destinationWidth: 1,
      destinationHeight: 1
    ).destinationRect(outputWidth: .max, outputHeight: .max)

    assertEqual(
      rect,
      SIMD4<UInt32>(0, 0, UInt32.max, UInt32.max)
    )
    assertEqual(
      TextOverlayComponent().destinationRect(outputWidth: -1, outputHeight: -1),
      .zero
    )
  }

  @Test("LUB-1054: Program clock registry tracks multiple clocks independently")
  func programClockRegistryTracksMultipleClocksIndependently() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device,
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      )
    )
    let first = CompositeProgramStep(
      id: "first-clock",
      component: .textOverlay(TextOverlayComponent(destinationWidth: 0.25))
    )
    let second = CompositeProgramStep(
      id: "second-clock",
      component: .textOverlay(
        TextOverlayComponent(destinationX: 0.5, destinationWidth: 0.4, showsSeconds: false))
    )

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [first, second]),
      outputWidth: 640,
      outputHeight: 360
    )

    waitUntil(timeout: 2) {
      registry.retainedTexture(forStepNamed: first.name) != nil
        && registry.retainedTexture(forStepNamed: second.name) != nil
    }
    assertEqual(
      registry.retainedTexture(forStepNamed: first.name)?.destinationRect,
      SIMD4<UInt32>(0, 0, 160, 360)
    )
    assertEqual(
      registry.retainedTexture(forStepNamed: second.name)?.destinationRect,
      SIMD4<UInt32>(320, 0, 576, 360)
    )

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [second]),
      outputWidth: 640,
      outputHeight: 360
    )
    assertNil(registry.retainedTexture(forStepNamed: first.name))

    registry.deactivateAll()
  }

  @Test("LUB-1054: Clock placement clips without changing rendered size")
  func clockPlacementClipsWithoutChangingRenderedSize() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device,
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      )
    )
    let stepName = "clock"
    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(
          id: stepName,
          component: .textOverlay(TextOverlayComponent(destinationX: 0.25))
        )
      ]),
      outputWidth: 640,
      outputHeight: 360
    )
    waitUntil(timeout: 2) { registry.retainedTexture(forStepNamed: stepName) != nil }
    let first = try unwrap(registry.retainedTexture(forStepNamed: stepName))
    assertEqual(first.colorTexture.width, 640)
    assertEqual(first.colorTexture.height, 360)
    assertEqual(first.destinationRect, SIMD4<UInt32>(160, 0, 640, 360))
    assertEqual(first.sourceRect, SIMD4<Float>(0, 0, 0.75, 1))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(
          id: stepName,
          component: .textOverlay(TextOverlayComponent(destinationX: 0.5))
        )
      ]),
      outputWidth: 640,
      outputHeight: 360
    )
    let moved = try unwrap(registry.retainedTexture(forStepNamed: stepName))
    assertTrue(moved.colorTexture === first.colorTexture)
    assertEqual(moved.destinationRect, SIMD4<UInt32>(320, 0, 640, 360))
    assertEqual(moved.sourceRect, SIMD4<Float>(0, 0, 0.5, 1))
    registry.deactivateAll()
  }

  @Test("LUB-1054: Negative clock dimensions mirror the retained texture")
  func negativeClockDimensionsMirrorTheRetainedTexture() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device,
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)))
    defer { registry.deactivateAll() }
    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(
          id: "clock",
          component: .textOverlay(
            TextOverlayComponent(
              destinationX: 0.5, destinationY: 1,
              destinationWidth: -1, destinationHeight: -1)))
      ]), outputWidth: 640, outputHeight: 360)
    waitUntil(timeout: 2) { registry.retainedTexture(forStepNamed: "clock") != nil }
    let texture = try unwrap(registry.retainedTexture(forStepNamed: "clock"))
    assertEqual(texture.colorTexture.width, 640)
    assertEqual(texture.destinationRect, SIMD4<UInt32>(0, 0, 320, 360))
    assertEqual(texture.sourceRect, SIMD4<Float>(0.5, 1, 0, 0))
  }

  @Test("LUB-1072: Program overlay registry places Web Widgets without publishing textures")
  func programOverlayRegistryPlacesWebWidgetsWithoutPublishingTextures() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let registry = try ProgramOverlayRegistry(
      device: device, currentTimeProvider: SystemClockCurrentTimeProvider())
    func widget(x: Float, y: Float, width: Float, height: Float) -> CompositeProgramStep {
      CompositeProgramStep(
        id: "widget",
        component: .webWidget(
          WebWidgetComponent(
            url: "https://example.com", viewportWidth: 400, viewportHeight: 300,
            destinationX: x, destinationY: y, destinationWidth: width,
            destinationHeight: height)))
    }
    let clock = CompositeProgramStep(id: "clock", component: .textOverlay(TextOverlayComponent()))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        widget(x: 0.25, y: 0.5, width: 0.25, height: 0.25), clock,
      ]),
      outputWidth: 640, outputHeight: 360)
    assertEqual(
      registry.placement(forStepNamed: "widget"),
      ProgramOverlayTextureStore.Placement(
        destinationRect: SIMD4<UInt32>(160, 180, 320, 270), sourceRect: SIMD4<Float>(0, 0, 1, 1)))
    waitUntil(timeout: 2) { registry.retainedTexture(forStepNamed: "clock") != nil }
    assertNil(registry.retainedTexture(forStepNamed: "widget"))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        widget(x: 0.875, y: 0.5, width: -0.25, height: 0.25)
      ]),
      outputWidth: 640, outputHeight: 360)
    assertEqual(
      registry.placement(forStepNamed: "widget"),
      ProgramOverlayTextureStore.Placement(
        destinationRect: SIMD4<UInt32>(400, 180, 560, 270), sourceRect: SIMD4<Float>(1, 0, 0, 1)))
    assertNil(registry.placement(forStepNamed: "clock"))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        widget(x: 0.875, y: 0.5, width: 0.25, height: 0.25)
      ]),
      outputWidth: 640, outputHeight: 360)
    assertEqual(
      registry.placement(forStepNamed: "widget"),
      ProgramOverlayTextureStore.Placement(
        destinationRect: SIMD4<UInt32>(560, 180, 640, 270),
        sourceRect: SIMD4<Float>(0, 0, 0.5, 1)))

    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [
        widget(x: 1.5, y: 0.5, width: 0.25, height: 0.25)
      ]),
      outputWidth: 640, outputHeight: 360)
    assertNil(registry.placement(forStepNamed: "widget"))
  }

  @Test("LUB-1072: Program overlay registry attaches Web Widget entries to their runtime")
  func programOverlayRegistryAttachesWebWidgetEntries() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let board = WebWidgetPublicationBoard()
    let registry = try ProgramOverlayRegistry(
      device: device, currentTimeProvider: SystemClockCurrentTimeProvider(), webWidgets: board)
    let step = CompositeProgramStep(
      id: "widget",
      component: .webWidget(
        WebWidgetComponent(
          url: "https://example.com", viewportWidth: 320, viewportHeight: 180,
          destinationWidth: 0.5, destinationHeight: 0.5)))
    registry.synchronize(
      composite: CompositeProgramDefinition(steps: [step]), outputWidth: 1280, outputHeight: 720)
    assertEqual(board.demand("widget"), .init(isVisible: true, scale: 2))

    let generation = UUID()
    board.register("widget", generation: generation)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm, width: 640, height: 360, mipmapped: false)
    let texture = try RetainedOverlayTexture(
      colorTexture: try unwrap(device.makeTexture(descriptor: descriptor)))
    assertTrue(board.publish(texture, name: "widget", generation: generation))
    let retained = try unwrap(registry.retainedTexture(forStepNamed: "widget"))
    assertTrue(retained.colorTexture === texture.colorTexture)
    assertEqual(retained.destinationRect, SIMD4<UInt32>(0, 0, 640, 360))

    registry.synchronize(
      composite: CompositeProgramDefinition(), outputWidth: 1280, outputHeight: 720)
    assertEqual(board.demand("widget").isVisible, false)
    assertNil(registry.retainedTexture(forStepNamed: "widget"))
  }

  @Test("LUB-1072: Producer prepares overlays for a Program with only a Web Widget")
  func producerPreparesOverlaysForWebWidgetOnlyProgram() async throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let attempts = ClockOverlayInitializationAttemptCounter()
    let producer = ProgramOverlayProducer(registryFactory: {
      attempts.increment()
      return try ProgramOverlayRegistry(
        device: device, currentTimeProvider: SystemClockCurrentTimeProvider())
    })
    defer { producer.stop() }
    let configuration = clockRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(
          id: "widget",
          component: .webWidget(
            WebWidgetComponent(
              url: "https://example.com", viewportWidth: 32, viewportHeight: 32,
              destinationWidth: 0.5, destinationHeight: 0.5)))
      ]))

    producer.update(configuration: configuration)
    producer.update(configuration: configuration)
    producer.waitForPendingUpdates()
    expectEqual(attempts.value, 1)
    expectTrue(producer.textures.snapshot().isEmpty)
  }

  @Test("LUB-1054: Producer initialization failure is never retried by frame rendering")
  func producerInitializationFailureIsNeverRetriedByFrameRendering() throws {
    _ = try unwrap(MTLCreateSystemDefaultDevice())
    let attempts = ClockOverlayInitializationAttemptCounter()
    let producer = ProgramOverlayProducer(registryFactory: {
      attempts.increment()
      throw ClockOverlayRendererSpyError.requestedFailure
    })
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    var configuration = clockRuntimeConfiguration(
      component: TextOverlayComponent(foregroundRed: .nan))
    configuration.overlayTextures = producer.textures
    producer.update(configuration: configuration)
    producer.update(configuration: configuration)
    waitUntil(timeout: 2) { attempts.value == 1 }
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    _ = try renderer.render(configuration: configuration, sessionID: 1, frameID: 1)
    _ = try renderer.render(configuration: configuration, sessionID: 1, frameID: 2)
    assertEqual(attempts.value, 1)
    configuration = clockRuntimeConfiguration(component: TextOverlayComponent(showsSeconds: false))
    producer.update(configuration: configuration)
    waitUntil(timeout: 2) { attempts.value == 2 }
    producer.stop()
    producer.update(configuration: configuration)
    waitUntil(timeout: 2) { attempts.value == 3 }
  }

  @Test("LUB-1054: Producer retries unchanged configuration after setup failure")
  func producerRetriesUnchangedConfigurationAfterSetupFailure() async throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let attempts = ClockOverlayInitializationAttemptCounter()
    let uptime = ManualUptime()
    let producer = ProgramOverlayProducer(
      registryFactory: {
        attempts.increment()
        if attempts.value == 1 { throw ClockOverlayRendererSpyError.requestedFailure }
        return try ProgramOverlayRegistry(
          device: device, currentTimeProvider: SystemClockCurrentTimeProvider())
      }, uptime: { uptime.seconds })
    defer { producer.stop() }
    let configuration = clockRuntimeConfiguration(component: TextOverlayComponent())
    producer.update(configuration: configuration)
    producer.waitForPendingUpdates()
    expectEqual(attempts.value, 1)
    uptime.advance(by: 0.9)
    producer.update(configuration: configuration)
    producer.waitForPendingUpdates()
    expectEqual(attempts.value, 1)
    uptime.advance(by: 0.1)
    producer.update(configuration: configuration)
    try await waitForClock(timeout: 3) { !producer.textures.snapshot().isEmpty }
    expectEqual(attempts.value, 2)
  }

  @Test("LUB-1054: Canvas frame timestamps never determine displayed clock time")
  func canvasFrameTimestampsNeverDetermineDisplayedClockTime() async throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let timeProvider = CountingClockCurrentTimeProvider(
      date: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let registry = try ProgramOverlayRegistry(
      device: device, currentTimeProvider: timeProvider)
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let producer = ProgramOverlayProducer(registryFactory: { registry })
    var configuration = prepared(
      clockRuntimeConfiguration(component: TextOverlayComponent()), using: producer)

    try await waitForClock(timeout: 10) { producer.textures.snapshot()["clock"] != nil }
    let initial = try unwrap(producer.textures.snapshot()["clock"])
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    _ = try renderer.render(configuration: configuration, sessionID: 1, frameID: 1)

    for (index, frameTimestamp) in [0, 1, 60, 3_600, 86_400].enumerated() {
      configuration.timeSeconds = Float(frameTimestamp)
      _ = try renderer.render(
        configuration: configuration,
        sessionID: 1,
        frameID: UInt64(index + 2)
      )
      assertTrue(
        producer.textures.snapshot()["clock"]?.colorTexture === initial.colorTexture)
    }

    timeProvider.date = Date(timeIntervalSince1970: 1_700_000_001)
    // Timer ticks may occur during pipeline creation and frame rendering. Verify the
    // retained output, rather than assuming an exact number of wall-clock samples.
    // Only a change to the injected clock time should replace the clock texture.
    try await waitForClock(timeout: 10) {
      guard let refreshed = producer.textures.snapshot()["clock"] else { return false }
      return refreshed.colorTexture !== initial.colorTexture
    }
  }

  @Test("LUB-1052: A shared overlay moves on the first frame of a new Program")
  func overlayPlacementAtProgramSwitch() async throws {
    let producer = ProgramOverlayProducer()
    defer { producer.stop() }
    let first = prepared(
      clockRuntimeConfiguration(component: .init(destinationWidth: 0.5)), using: producer)
    try await waitForClock(timeout: 10) { producer.textures.snapshot()["clock"] != nil }
    let renderer = ActiveProgramRenderer(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator())
    renderer.beginSession(1)
    defer { renderer.endSession(1) }
    let before = try renderer.render(configuration: first, sessionID: 1, frameID: 1)
    expectTrue(maximumLuma(in: before.pixelBuffer, columns: 0..<32) > 0)
    expectEqual(maximumLuma(in: before.pixelBuffer, columns: 32..<64), 0)

    // The new Program is visible to the clock before the producer has
    // processed its placement. Reuse the completed raster on the new side.
    var next = clockRuntimeConfiguration(
      component: .init(destinationX: 1, destinationWidth: -0.5))
    next.videoLayerProgramName = "Second"
    next.overlayTextures = producer.textures
    let after = try renderer.render(configuration: next, sessionID: 1, frameID: 2)
    expectEqual(maximumLuma(in: after.pixelBuffer, columns: 0..<32), 0)
    expectTrue(maximumLuma(in: after.pixelBuffer, columns: 32..<64) > 0)
    expectEqual(
      producer.textures.snapshot()["clock"]?.destinationRect, SIMD4<UInt32>(0, 0, 32, 64))
  }

  @Test("LUB-1054: Preview and output consumers activate the same clock path")
  func previewAndOutputConsumersActivateTheSameClockPath() throws {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let producer = ProgramOverlayProducer()
    runtime.updateProgram(
      prepared(
        ProgramRuntimeConfiguration(
          composite: CompositeProgramDefinition(steps: [
            CompositeProgramStep(
              id: "clock",
              component: .textOverlay(
                TextOverlayComponent(
                  destinationX: 0.1,
                  destinationY: 0.1,
                  destinationWidth: 0.5,
                  destinationHeight: 0.2,
                  foregroundRed: 1,
                  foregroundGreen: 1,
                  foregroundBlue: 1,
                  foregroundAlpha: 0.5,
                )))
          ]),
          audioChannels: [],
          canvasWidth: 320,
          canvasHeight: 180,
          outputWidth: 320,
          outputHeight: 180,
          frameRate: 30,
          timeSeconds: 0,
          videoPTSMasterCameraID: nil,
          cameraIDsByInputKey: [:],
          cameraInputColorOverrides: [:],
          backgroundRemovalInputKeys: []
        ), using: producer))

    runtime.startPreview()
    let previewFrame = try waitForVisibleClockFrame(from: runtime, afterFrameID: 0)
    runtime.stopPreview()

    runtime.beginOutput()
    _ = try waitForVisibleClockFrame(from: runtime, afterFrameID: previewFrame.frameID)
    runtime.endOutput()
  }

  @Test("LUB-1054: Active program applies clock addition appearance update and removal")
  func activeProgramAppliesClockAdditionAppearanceUpdateAndRemoval() throws {
    let runtime = ProgramRuntime(
      captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
    )
    let producer = ProgramOverlayProducer()
    runtime.updateProgram(
      prepared(clockRuntimeConfiguration(composite: CompositeProgramDefinition()), using: producer))
    runtime.startPreview()
    defer { runtime.stopPreview() }

    let redClock = TextOverlayComponent(
      destinationX: 0,
      destinationY: 0,
      destinationWidth: 1,
      destinationHeight: 1,
      foregroundRed: 1,
      foregroundGreen: 0,
      foregroundBlue: 0,
      foregroundAlpha: 1,
    )
    runtime.updateProgram(prepared(clockRuntimeConfiguration(component: redClock), using: producer))
    let redFrame = try waitForFrame(from: runtime, afterFrameID: 0) { frame in
      let value = self.maximumLuma(in: frame.pixelBuffer)
      return value > 30 && value < 100
    }

    var greenClock = redClock
    greenClock.foregroundRed = 0
    greenClock.foregroundGreen = 1
    runtime.updateProgram(
      prepared(clockRuntimeConfiguration(component: greenClock), using: producer))
    let greenFrame = try waitForFrame(from: runtime, afterFrameID: redFrame.frameID) { frame in
      self.maximumLuma(in: frame.pixelBuffer) > 150
    }

    runtime.updateProgram(
      prepared(clockRuntimeConfiguration(composite: CompositeProgramDefinition()), using: producer))
    _ = try waitForFrame(from: runtime, afterFrameID: greenFrame.frameID) { frame in
      self.maximumLuma(in: frame.pixelBuffer) == 0
    }
  }

  @Test("LUB-1054: Consumer deinit does not stop external overlay production")
  func consumerDeinitDoesNotStopExternalOverlayProduction() {
    weak var releasedRuntime: ProgramRuntime?
    let producer = ProgramOverlayProducer()

    autoreleasepool {
      let runtime = ProgramRuntime(
        captureSessionCoordinator: WorkspaceCaptureSessionCoordinator()
      )
      releasedRuntime = runtime
      runtime.updateProgram(
        prepared(clockRuntimeConfiguration(component: TextOverlayComponent()), using: producer))
      runtime.startPreview()
    }

    waitUntil(timeout: 2) { releasedRuntime == nil }
    waitUntil(timeout: 3) { producer.textures.snapshot()["clock"] != nil }
    assertNotNil(producer.textures.snapshot()["clock"])
  }

  @Test("LUB-1054: Bundled noto sans family and license are available")
  func bundledNotoSansFamilyAndLicenseAreAvailable() throws {
    let upright = NotoSansFontResources.uprightVariableFontURL
    let italic = NotoSansFontResources.italicVariableFontURL
    let license = NotoSansFontResources.openFontLicenseURL

    expectTrue(CTFontManagerCreateFontDescriptorsFromURL(upright as CFURL) != nil)
    expectTrue(CTFontManagerCreateFontDescriptorsFromURL(italic as CFURL) != nil)
    let licenseData = try Data(contentsOf: license)
    assertTrue(
      String(decoding: licenseData, as: UTF8.self).contains(
        "SIL OPEN FONT LICENSE Version 1.1"
      )
    )
  }

  @Test("LUB-1054: Formatter uses injected time zone and bounded presentation")
  func formatterUsesInjectedTimeZoneAndBoundedPresentation() {
    let formatter = ClockTextFormatter(timeZoneProvider: {
      TimeZone(secondsFromGMT: 9 * 60 * 60)!
    })
    let date = Date(timeIntervalSince1970: 1_700_000_000)

    assertEqual(
      formatter.string(
        from: date,
        component: TextOverlayComponent(showsSeconds: true, uses24HourTime: true)
      ),
      "07:13:20"
    )
    assertEqual(
      formatter.string(
        from: date,
        component: TextOverlayComponent(showsSeconds: false, uses24HourTime: false)
      ),
      "7:13 AM"
    )
    assertEqual(
      formatter.string(
        from: date,
        component: TextOverlayComponent(
          showsSeconds: false,
          uses24HourTime: true,
          showsDate: true,
          usesSystemTimeZone: false,
          utcOffsetMinutes: 0
        )
      ),
      "2023/11/14\n22:13"
    )
  }

  @Test("LUB-1054: Activation renders immediately") func activationRendersImmediately() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device)
    let published = expectation(description: "initial retained overlay published")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      overlayDidChange: { _ in published.fulfill() }
    )

    runtime.activate()
    wait(for: [published], timeout: 2)

    assertEqual(renderer.requests.map(\.text), ["22:13:20"])
    assertNotNil(runtime.retainedOverlay())

    runtime.deactivate()
  }

  @Test("LUB-1054: Failed refresh keeps texture and later notification retries")
  func failedRefreshKeepsTextureAndLaterNotificationRetries() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let calls = expectation(description: "render attempts")
    calls.expectedFulfillmentCount = 3
    let publications = expectation(description: "successful publications")
    publications.expectedFulfillmentCount = 2
    let renderer = ClockOverlayRendererSpy(device: device, failingCalls: [2]) {
      calls.fulfill()
    }
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      overlayDidChange: { _ in publications.fulfill() }
    )

    runtime.activate()
    waitUntil(timeout: 2) { renderer.requests.count == 1 }
    waitUntil(timeout: 2) { runtime.retainedOverlay() != nil }
    let firstTexture = try unwrap(runtime.retainedOverlay())

    var changed = TextOverlayComponent()
    changed.foregroundAlpha = 0.9
    runtime.update(component: changed)
    waitUntil(timeout: 2) { renderer.requests.count == 2 }
    assertTrue(runtime.retainedOverlay() === firstTexture)

    runtime.requestRender()
    wait(for: [calls, publications], timeout: 2)

    assertEqual(renderer.requests.count, 3)
    assertFalse(runtime.retainedOverlay() === firstTexture)
    runtime.deactivate()
  }

  @Test("LUB-1054: Failed refresh is not retried by equivalent frame synchronization")
  func failedRefreshIsNotRetriedByEquivalentFrameSynchronization() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, failingCalls: [2])
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.failed-frame-sync")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue
    )

    runtime.activate()
    rendererQueue.sync {}

    let changed = TextOverlayComponent(foregroundAlpha: 0.9)
    runtime.update(component: changed)
    rendererQueue.sync {}
    assertEqual(renderer.requests.count, 2)

    // Program synchronization calls update on every canvas frame. Identical
    // state must not bypass the low-frequency retry policy.
    for _ in 0..<10 {
      runtime.update(component: changed)
    }
    rendererQueue.sync {}
    assertEqual(renderer.requests.count, 2)

    runtime.requestRender()
    rendererQueue.sync {}
    assertEqual(renderer.requests.count, 3)
    runtime.deactivate()
  }

  @Test("LUB-1054: Destination update retries failed refresh without waiting for notification")
  func destinationUpdateRetriesFailedRefreshWithoutWaitingForNotification() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, failingCalls: [2])
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.destination-retry")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue
    )

    runtime.activate()
    rendererQueue.sync {}
    let firstTexture = try unwrap(runtime.retainedOverlay())

    var changed = TextOverlayComponent()
    changed.foregroundAlpha = 0.9
    runtime.update(component: changed)
    rendererQueue.sync {}
    assertEqual(renderer.requests.count, 2)
    assertTrue(runtime.retainedOverlay() === firstTexture)

    changed.destinationX = 0.4
    runtime.update(component: changed)
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 3)
    assertFalse(runtime.retainedOverlay() === firstTexture)
    runtime.deactivate()
  }

  @Test("LUB-1054: Destination update during failed render keeps one retry pending")
  func destinationUpdateDuringFailedRenderKeepsOneRetryPending() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(
      device: device,
      failingCalls: [1],
      blocksFirstCall: true
    )
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.in-flight-destination-retry")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue
    )

    runtime.activate()
    assertTrue(renderer.waitForFirstCall(timeout: 2))

    runtime.update(component: TextOverlayComponent(destinationX: 0.4))
    renderer.unblockFirstCall()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 2)
    assertNotNil(runtime.retainedOverlay())
    runtime.deactivate()
  }

  @Test("LUB-1054: Destination only updates reuse retained texture")
  func destinationOnlyUpdatesReuseRetainedTexture() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device)
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.destination-only")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue
    )

    runtime.activate()
    rendererQueue.sync {}
    let initialTexture = try unwrap(runtime.retainedOverlay())
    assertEqual(renderer.requests.count, 1)

    runtime.update(
      component: TextOverlayComponent(
        destinationX: 0.4,
        destinationY: 0.6,
        destinationWidth: 0.32,
        destinationHeight: 0.12
      ))
    runtime.requestRender()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 1)
    assertTrue(runtime.retainedOverlay() === initialTexture)

    runtime.update(component: TextOverlayComponent(foregroundAlpha: 0.5))
    rendererQueue.sync {}
    assertEqual(renderer.requests.count, 2)
    assertFalse(runtime.retainedOverlay() === initialTexture)
    runtime.deactivate()
  }

  @Test("LUB-1054: Malformed colors are normalized without frame rate refreshes")
  func malformedColorsAreNormalizedWithoutFrameRateRefreshes() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device)
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.malformed-colors")
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(
        foregroundRed: .nan,
        foregroundGreen: -1,
        foregroundBlue: 2,
        foregroundAlpha: .infinity
      ),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue
    )

    runtime.activate()
    rendererQueue.sync {}
    runtime.requestRender()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 1)
    let request = try unwrap(renderer.requests.first)
    assertEqual(request.component.foregroundRed, TextOverlayComponent().foregroundRed)
    assertEqual(request.component.foregroundGreen, 0)
    assertEqual(request.component.foregroundBlue, 1)
    assertEqual(request.component.foregroundAlpha, TextOverlayComponent().foregroundAlpha)
    runtime.deactivate()
  }

  @Test("LUB-1054: Requests coalesce to latest configuration while render is in flight")
  func requestsCoalesceToLatestConfigurationWhileRenderIsInFlight() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, blocksFirstCall: true)
    let rendererQueue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.coalescing")
    let publicationCount = ClockOverlayPublicationCounter()
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(foregroundAlpha: 0.8),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue,
      overlayDidChange: { _ in publicationCount.increment() }
    )

    runtime.activate()
    assertTrue(renderer.waitForFirstCall(timeout: 2))

    runtime.update(component: TextOverlayComponent(foregroundAlpha: 0.6))
    runtime.update(component: TextOverlayComponent(foregroundAlpha: 0.4))
    runtime.requestRender()
    renderer.unblockFirstCall()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 2)
    assertEqual(renderer.requests.last?.component.foregroundAlpha, 0.4)
    assertEqual(publicationCount.value, 1)
    runtime.deactivate()
  }

  @Test("LUB-1054: Repeated notifications do not discard equivalent in flight render")
  func repeatedNotificationsDoNotDiscardEquivalentInFlightRender() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, blocksFirstCall: true)
    let rendererQueue = DispatchQueue(
      label: "TextOverlayRuntimeIntegrationTestSuite.notification-coalescing")
    let publicationCount = ClockOverlayPublicationCounter()
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue,
      overlayDidChange: { _ in publicationCount.increment() }
    )

    runtime.activate()
    assertTrue(renderer.waitForFirstCall(timeout: 2))

    for _ in 0..<3 {
      runtime.requestRender()
    }
    renderer.unblockFirstCall()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 1)
    assertEqual(publicationCount.value, 1)
    assertNotNil(runtime.retainedOverlay())
    runtime.deactivate()
  }

  @Test("LUB-1054: Deactivation during render suppresses publication")
  func deactivationDuringRenderSuppressesPublication() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, blocksFirstCall: true)
    let rendererQueue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.deactivation")
    let publicationCount = ClockOverlayPublicationCounter()
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(),
      renderer: renderer,
      rendererQueue: rendererQueue,
      overlayDidChange: { _ in publicationCount.increment() }
    )

    runtime.activate()
    assertTrue(renderer.waitForFirstCall(timeout: 2))
    runtime.deactivate()
    renderer.unblockFirstCall()
    rendererQueue.sync {}

    assertEqual(publicationCount.value, 0)
    assertNil(runtime.retainedOverlay())
  }

  @Test("LUB-1054: Reactivation during render publishes only the reactivated generation")
  func reactivationDuringRenderPublishesOnlyTheReactivatedGeneration() throws {
    let device = try unwrap(MTLCreateSystemDefaultDevice())
    let renderer = ClockOverlayRendererSpy(device: device, blocksFirstCall: true)
    let rendererQueue = DispatchQueue(label: "TextOverlayRuntimeIntegrationTestSuite.reactivation")
    let publicationCount = ClockOverlayPublicationCounter()
    let runtime = TextOverlayRuntime(
      component: TextOverlayComponent(foregroundAlpha: 0.8),
      currentTimeProvider: FixedClockCurrentTimeProvider(
        date: Date(timeIntervalSince1970: 1_700_000_000)
      ),
      formatter: ClockTextFormatter(timeZoneProvider: { TimeZone(secondsFromGMT: 0)! }),
      renderer: renderer,
      rendererQueue: rendererQueue,
      overlayDidChange: { _ in publicationCount.increment() }
    )

    runtime.activate()
    assertTrue(renderer.waitForFirstCall(timeout: 2))
    runtime.deactivate()
    runtime.update(component: TextOverlayComponent(foregroundAlpha: 0.4))
    runtime.activate()

    renderer.unblockFirstCall()
    rendererQueue.sync {}

    assertEqual(renderer.requests.count, 2)
    assertEqual(renderer.requests.last?.component.foregroundAlpha, 0.4)
    assertEqual(publicationCount.value, 1)
    assertNotNil(runtime.retainedOverlay())

    runtime.deactivate()
  }

  private func waitForClock(
    timeout: TimeInterval,
    condition: () -> Bool
  ) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    try require(condition(), "Clock condition did not become true within \(timeout) seconds")
  }

  private func waitUntil(
    timeout: TimeInterval,
    condition: @escaping () -> Bool
  ) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    assertTrue(condition())
  }

  private func prepared(
    _ configuration: ProgramRuntimeConfiguration, using producer: ProgramOverlayProducer
  ) -> ProgramRuntimeConfiguration {
    producer.update(configuration: configuration)
    var configuration = configuration
    configuration.overlayTextures = producer.textures
    return configuration
  }

  private func clockRuntimeConfiguration(
    component: TextOverlayComponent
  ) -> ProgramRuntimeConfiguration {
    clockRuntimeConfiguration(
      composite: CompositeProgramDefinition(steps: [
        CompositeProgramStep(id: "clock", component: .textOverlay(component))
      ])
    )
  }

  private func clockRuntimeConfiguration(
    composite: CompositeProgramDefinition
  ) -> ProgramRuntimeConfiguration {
    ProgramRuntimeConfiguration(
      composite: composite,
      audioChannels: [],
      canvasWidth: 64,
      canvasHeight: 64,
      outputWidth: 64,
      outputHeight: 64,
      frameRate: 60,
      timeSeconds: 0,
      videoPTSMasterCameraID: nil,
      cameraIDsByInputKey: [:],
      cameraInputColorOverrides: [:],
      backgroundRemovalInputKeys: []
    )
  }

  private func waitForFrame(
    from runtime: ProgramRuntime,
    afterFrameID: UInt64,
    matching predicate: @escaping (ProgramFrame) -> Bool
  ) throws -> ProgramFrame {
    let published = expectation(description: "Matching Program frame")
    let lock = NSLock()
    var matchedFrame: ProgramFrame?
    let subscription = runtime.subscribeFrames(replayLatestFrame: false) { frame in
      let shouldFulfill = lock.withLock { () -> Bool in
        guard matchedFrame == nil, frame.frameID > afterFrameID, predicate(frame) else {
          return false
        }
        matchedFrame = frame
        return true
      }
      if shouldFulfill { published.fulfill() }
    }
    wait(for: [published], timeout: 3)
    subscription.cancel()
    return try unwrap(lock.withLock { matchedFrame })
  }

  private func waitForVisibleClockFrame(
    from runtime: ProgramRuntime,
    afterFrameID: UInt64
  ) throws -> ProgramFrame {
    let published = expectation(description: "Clock visible in Program frame")
    let lock = NSLock()
    var matchedFrame: ProgramFrame?
    let subscription = runtime.subscribeFrames(replayLatestFrame: false) { frame in
      let shouldFulfill = lock.withLock { () -> Bool in
        guard matchedFrame == nil, frame.frameID > afterFrameID,
          self.maximumLuma(in: frame.pixelBuffer) > 100,
          self.luma(in: frame.pixelBuffer, x: 8, y: 4) == 0
        else { return false }
        matchedFrame = frame
        return true
      }
      if shouldFulfill { published.fulfill() }
    }
    wait(for: [published], timeout: 3)
    subscription.cancel()
    return try unwrap(lock.withLock { matchedFrame })
  }

  private func maximumLuma(in pixelBuffer: CVPixelBuffer, columns: Range<Int>? = nil) -> UInt8 {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return 0 }
    let bytes = base.assumingMemoryBound(to: UInt8.self)
    let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    var maximum: UInt8 = 0
    for y in 0..<CVPixelBufferGetHeight(pixelBuffer) {
      for x in columns ?? 0..<CVPixelBufferGetWidth(pixelBuffer) {
        maximum = max(maximum, bytes[y * stride + x])
      }
    }
    return fullRangeLuma(maximum, in: pixelBuffer)
  }

  /// Program frames are video range; maps a stored luma code to the 0...255 scale.
  private func fullRangeLuma(_ value: UInt8, in pixelBuffer: CVPixelBuffer) -> UInt8 {
    guard
      CVPixelBufferGetPixelFormatType(pixelBuffer)
        == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    else { return value }
    let scaled = ((Double(value) - 16) * 255 / 219).rounded()
    return UInt8(min(max(scaled, 0), 255))
  }

  private func luma(in pixelBuffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let baseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
      return 0
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let value =
      baseAddress
      .advanced(by: y * bytesPerRow + x)
      .assumingMemoryBound(to: UInt8.self)
      .pointee
    return fullRangeLuma(value, in: pixelBuffer)
  }

  private func readR8Texture(_ texture: MTLTexture, using device: MTLDevice) throws -> [UInt8] {
    assertEqual(texture.pixelFormat, .r8Unorm)
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .r8Unorm,
      width: texture.width,
      height: texture.height,
      mipmapped: false
    )
    descriptor.storageMode = .shared
    let stagingTexture = try unwrap(device.makeTexture(descriptor: descriptor))
    let commandQueue = try unwrap(device.makeCommandQueue())
    let commandBuffer = try unwrap(commandQueue.makeCommandBuffer())
    let encoder = try unwrap(commandBuffer.makeBlitCommandEncoder())
    encoder.copy(
      from: texture,
      sourceSlice: 0,
      sourceLevel: 0,
      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
      sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
      to: stagingTexture,
      destinationSlice: 0,
      destinationLevel: 0,
      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
    )
    encoder.endEncoding()
    commandBuffer.commit()
    commandBuffer.waitUntilCompleted()
    assertEqual(commandBuffer.status, .completed)

    var bytes = [UInt8](repeating: 0, count: texture.width * texture.height)
    stagingTexture.getBytes(
      &bytes,
      bytesPerRow: texture.width,
      from: MTLRegionMake2D(0, 0, texture.width, texture.height),
      mipmapLevel: 0
    )
    return bytes
  }

  private func makeTexture(
    device: MTLDevice,
    pixelFormat: MTLPixelFormat,
    width: Int,
    height: Int,
    usage: MTLTextureUsage
  ) throws -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: pixelFormat,
      width: width,
      height: height,
      mipmapped: false
    )
    descriptor.usage = usage
    return try unwrap(device.makeTexture(descriptor: descriptor))
  }
}

private final class TestExpectation: @unchecked Sendable {
  let description: String
  var expectedFulfillmentCount = 1
  private let semaphore = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var fulfillmentCount = 0
  init(description: String) { self.description = description }
  var fulfilled: Bool { lock.withLock { fulfillmentCount >= expectedFulfillmentCount } }
  func fulfill() {
    lock.withLock { fulfillmentCount += 1 }
    semaphore.signal()
  }
  func wait(until deadline: DispatchTime) -> Bool {
    for _ in 0..<expectedFulfillmentCount where semaphore.wait(timeout: deadline) != .success {
      return false
    }
    return true
  }
}

private struct TestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}

private func expectation(description: String) -> TestExpectation {
  TestExpectation(description: description)
}
private func wait(for expectations: [TestExpectation], timeout: TimeInterval) {
  let deadline = Date().addingTimeInterval(timeout)
  for expectation in expectations {
    while !expectation.wait(until: .now()) && Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.001))
    }
    if !expectation.fulfilled {
      Issue.record(TestFailure("Timed out waiting for \(expectation.description)"))
    }
  }
}
private func assertEqual<Value: Equatable>(_ actual: Value, _ expected: Value) {
  if actual != expected { Issue.record(TestFailure("Expected \(expected), got \(actual)")) }
}
private func assertTrue(_ value: Bool) { if !value { Issue.record(TestFailure("Expected true")) } }
private func assertFalse(_ value: Bool) { if value { Issue.record(TestFailure("Expected false")) } }
private func assertNil<Value>(_ value: Value?) {
  if value != nil { Issue.record(TestFailure("Expected nil")) }
}
private func assertNotNil<Value>(_ value: Value?) {
  if value == nil { Issue.record(TestFailure("Expected non-nil value")) }
}
private func assertGreaterThan<Value: Comparable>(_ actual: Value, _ expected: Value) {
  if actual <= expected { Issue.record(TestFailure("Expected greater value")) }
}
private func fail(_ message: String = "Test failed") { Issue.record(TestFailure(message)) }
private func unwrap<Value>(_ value: Value?) throws -> Value { try require(value) }
private func assertNoThrow<Value>(_ expression: @autoclosure () throws -> Value) {
  do { _ = try expression() } catch { Issue.record(error) }
}
private func assertThrowsError<Value>(
  _ expression: @autoclosure () throws -> Value, _ handler: (Error) -> Void = { _ in }
) {
  do {
    _ = try expression()
    Issue.record(TestFailure("Expected an error"))
  } catch { handler(error) }
}

private struct FixedClockCurrentTimeProvider: ClockCurrentTimeProviding {
  var date: Date

  func now() -> Date {
    date
  }
}

private final class CountingClockCurrentTimeProvider: ClockCurrentTimeProviding, @unchecked Sendable
{
  private let lock = NSLock()
  private var storedDate: Date
  private var count = 0

  init(date: Date) {
    storedDate = date
  }

  var date: Date {
    get { lock.withLock { storedDate } }
    set { lock.withLock { storedDate = newValue } }
  }

  var invocationCount: Int {
    lock.withLock { count }
  }

  func now() -> Date {
    lock.withLock {
      count += 1
      return storedDate
    }
  }
}

private enum ClockOverlayRendererSpyError: Error {
  case requestedFailure
}

private final class ClockOverlayInitializationAttemptCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() {
    lock.withLock { count += 1 }
  }
}

private final class ClockOverlayPublicationCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0

  var value: Int {
    lock.withLock { count }
  }

  func increment() {
    lock.withLock { count += 1 }
  }
}

private final class ClockOverlayRendererSpy: TextOverlayRendering, @unchecked Sendable {
  private let lock = NSLock()
  private let device: MTLDevice
  private let failingCalls: Set<Int>
  private let failure: MetalTextOverlayRendererError?
  private let blocksFirstCall: Bool
  private let onRender: @Sendable () -> Void
  private let firstCallStarted = DispatchSemaphore(value: 0)
  private let firstCallRelease = DispatchSemaphore(value: 0)
  private var storedRequests: [TextOverlayRenderRequest] = []

  init(
    device: MTLDevice,
    failingCalls: Set<Int> = [],
    failure: MetalTextOverlayRendererError? = nil,
    blocksFirstCall: Bool = false,
    onRender: @escaping @Sendable () -> Void = {}
  ) {
    self.device = device
    self.failingCalls = failingCalls
    self.failure = failure
    self.blocksFirstCall = blocksFirstCall
    self.onRender = onRender
  }

  var requests: [TextOverlayRenderRequest] {
    lock.withLock { storedRequests }
  }

  func waitForFirstCall(timeout: TimeInterval) -> Bool {
    firstCallStarted.wait(timeout: .now() + timeout) == .success
  }

  func unblockFirstCall() {
    firstCallRelease.signal()
  }

  func renderTextOverlay(_ request: TextOverlayRenderRequest) throws -> RetainedOverlayTexture {
    let call = lock.withLock { () -> Int in
      storedRequests.append(request)
      return storedRequests.count
    }
    onRender()
    if call == 1, blocksFirstCall {
      firstCallStarted.signal()
      firstCallRelease.wait()
    }
    if failingCalls.contains(call) {
      if let failure { throw failure }
      throw ClockOverlayRendererSpyError.requestedFailure
    }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .b5g6r5Unorm,
      width: 16,
      height: 16,
      mipmapped: false
    )
    descriptor.usage = [.shaderRead, .shaderWrite]
    return try RetainedOverlayTexture(
      colorTexture: unwrap(device.makeTexture(descriptor: descriptor)))
  }
}

private func richTextData(_ value: String) throws -> Data {
  try LDTXRichTextDocument(
    NSAttributedString(
      string: value,
      attributes: [.font: NSFont(name: "Helvetica", size: 48)!, .foregroundColor: NSColor.white])
  ).rtfd
}

private final class DrainCompletionCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}

/// Fires the runtime's one-second schedule by hand, as if a second had passed, so tests observe
/// what the runtime does and does not do without waiting for wall-clock time.
// @unchecked Sendable: `entries` and `nextID` are read and written only inside `lock`.
private final class ManualTextOverlayScheduler: TextOverlayScheduling, @unchecked Sendable {
  private struct Entry {
    let id: Int
    let repeats: Bool
    let handler: @Sendable () -> Void
  }

  private let lock = NSLock()
  private var entries: [Entry] = []
  private var nextID = 0

  /// The schedules that are neither cancelled nor, for a one-shot schedule, fired.
  var armedCount: Int { lock.withLock { entries.count } }

  func schedule(
    repeats: Bool, handler: @escaping @Sendable () -> Void
  ) -> @Sendable () -> Void {
    let id = lock.withLock { () -> Int in
      nextID += 1
      entries.append(Entry(id: nextID, repeats: repeats, handler: handler))
      return nextID
    }
    return { [weak self] in
      guard let self else { return }
      self.lock.withLock { self.entries.removeAll { $0.id == id } }
    }
  }

  /// Fires every armed schedule once.
  func fire() {
    let due = lock.withLock { () -> [Entry] in
      let due = entries
      entries.removeAll { !$0.repeats }
      return due
    }
    for entry in due { entry.handler() }
  }
}

/// A system uptime that moves only when a test advances it.
// @unchecked Sendable: `value` is read and written only inside `lock`.
private final class ManualUptime: @unchecked Sendable {
  private let lock = NSLock()
  private var value: TimeInterval = 1_000

  var seconds: TimeInterval { lock.withLock { value } }

  func advance(by seconds: TimeInterval) {
    lock.withLock { value += seconds }
  }
}
