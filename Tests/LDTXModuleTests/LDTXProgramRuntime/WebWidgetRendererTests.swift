// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import ImageIO
@testable import LDTXProgramRuntime
import LDTXWebWidget
import LDTXWebWidgetWire
import Metal
import Testing

/// Draws fixed display lists and compares pixels of the RGB565 + R8 output.
@Suite(.tags(.hard))
struct WebWidgetRendererIntegrationTestSuite {
  private struct Pixel {
    var red: Float
    var green: Float
    var blue: Float
    var alpha: Float
  }

  private struct Image {
    var width: Int
    var height: Int
    var color: [UInt16]
    var alpha: [UInt8]

    func pixel(_ x: Int, _ y: Int) -> Pixel {
      let value = color[y * width + x]
      return Pixel(
        red: Float(value >> 11) / 31, green: Float((value >> 5) & 0x3f) / 63,
        blue: Float(value & 0x1f) / 31, alpha: Float(alpha[y * width + x]) / 255)
    }
  }

  private static let identity: (Float, Float, Float, Float, Float, Float) = (1, 0, 0, 1, 0, 0)
  private typealias Radii = (Float, Float, Float, Float, Float, Float, Float, Float)
  /// Circular corners of radius `r`.
  private static func circular(_ r: Float) -> Radii { (r, r, r, r, r, r, r, r) }

  private static func box(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float, fill: UInt32, border: UInt32 = 0,
    radius: Float = 0, radii: Radii? = nil, borderWidth: Float = 0, opacity: Float = 1,
    m: (Float, Float, Float, Float, Float, Float) = identity,
    clip: (Float, Float, Float, Float)? = nil, clipRadii: Radii? = nil
  ) -> LDTXWebWidgetItem {
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindBox.rawValue)
    item.m = m
    item.x = x
    item.y = y
    item.w = w
    item.h = h
    item.opacity = opacity
    item.radii = radii ?? circular(radius)
    item.borderWidth = borderWidth
    item.fill = fill
    item.border = border
    item.source = LDTX_WEB_WIDGET_NO_STRING
    item.fontFamily = LDTX_WEB_WIDGET_NO_STRING
    if let clip {
      item.hasClip = 1
      item.clip = clip
      item.clipRadii = clipRadii ?? circular(0)
    }
    return item
  }

  private static let strings = [
    "rgb(255, 0, 0)", "rgb(0, 0, 255)", "rgb(0, 255, 0)", "rgb(255, 255, 255)", "Hello",
    "\"No Such Family\", Helvetica, sans-serif", "Chalkduster", "rgb(20, 40, 120)",
    "rgb(255, 220, 0)", "rgba(220, 20, 60, 0.6)", "rgba(255, 220, 0, 0.7)",
  ]
  /// A CSS `rgb()` or `rgba()` color as the wire sends it, red in the lowest byte.
  private static func rgba(_ css: String) -> UInt32 {
    let values = css.drop { $0 != "(" }.dropFirst().dropLast().split(separator: ",").map {
      Float($0.trimmingCharacters(in: .whitespaces))!
    }
    let alpha = UInt32(((values.count > 3 ? values[3] : 1) * 255).rounded(.toNearestOrAwayFromZero))
    return values.prefix(3).enumerated().reduce(alpha << 24) {
      $0 | UInt32($1.element) << (8 * $1.offset)
    }
  }
  private static let red = rgba(strings[0])
  private static let blue = rgba(strings[1])
  private static let green = rgba(strings[2])
  private static let white = rgba(strings[3])

  /// An item of kind paint at (x, y) that draws `shape` over a box of w × h.
  private static func painted(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float, _ shape: WebWidgetPaint.Shape,
    m: (Float, Float, Float, Float, Float, Float) = identity, opacity: Float = 1,
    clip: (Float, Float, Float, Float)? = nil
  ) -> (LDTXWebWidgetItem, WebWidgetPaint) {
    var item = box(x, y, w, h, fill: 0, opacity: opacity, m: m, clip: clip)
    item.kind = UInt8(LDTXWebWidgetItemKindPaint.rawValue)
    return (item, WebWidgetPaint(shape, width: w, height: h))
  }

  /// `entries` as items and the paints they draw, each paint at its item's source.
  private static func list(_ entries: [(LDTXWebWidgetItem, WebWidgetPaint)]) -> WebWidgetDisplayList
  {
    var items: [LDTXWebWidgetItem] = []
    for (index, (item, _)) in entries.enumerated() {
      var item = item
      item.source = UInt32(index)
      items.append(item)
    }
    return WebWidgetDisplayList(items: items, strings: strings, paints: entries.map(\.1))
  }

  private func render(
    paints entries: [(LDTXWebWidgetItem, WebWidgetPaint)], width: Int = 64, height: Int = 64,
    scale: Float = 1
  ) throws -> Image {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let output = try require(
      try renderer.render(Self.list(entries), width: width, height: height, scale: scale))
    return try read(output, device: device)
  }

  private func render(
    _ items: [LDTXWebWidgetItem], glyphs: [LDTXWebWidgetGlyph] = [], canvasColor: UInt32 = 0,
    width: Int = 64, height: Int = 64, scale: Float = 1
  ) throws -> Image {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let list = WebWidgetDisplayList(
      items: items, glyphs: glyphs, strings: Self.strings, canvasColor: canvasColor)
    let output = try require(try renderer.render(list, width: width, height: height, scale: scale))
    return try read(output, device: device)
  }

  private func read(_ output: RetainedOverlayTexture, device: MTLDevice) throws -> Image {
    let width = output.colorTexture.width
    let height = output.colorTexture.height
    let colorBuffer = try require(
      device.makeBuffer(length: width * height * 2, options: .storageModeShared))
    let alphaBuffer = try require(
      device.makeBuffer(length: width * height, options: .storageModeShared))
    let queue = try require(device.makeCommandQueue())
    let commands = try require(queue.makeCommandBuffer())
    let blit = try require(commands.makeBlitCommandEncoder())
    blit.copy(
      from: output.colorTexture, sourceSlice: 0, sourceLevel: 0,
      sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
      to: colorBuffer, destinationOffset: 0, destinationBytesPerRow: width * 2,
      destinationBytesPerImage: width * height * 2)
    blit.copy(
      from: try require(output.alphaTexture), sourceSlice: 0, sourceLevel: 0,
      sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
      to: alphaBuffer, destinationOffset: 0, destinationBytesPerRow: width,
      destinationBytesPerImage: width * height)
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    return Image(
      width: width, height: height,
      color: Array(
        UnsafeBufferPointer(
          start: colorBuffer.contents().assumingMemoryBound(to: UInt16.self), count: width * height)
      ),
      alpha: Array(
        UnsafeBufferPointer(
          start: alphaBuffer.contents().assumingMemoryBound(to: UInt8.self), count: width * height))
    )
  }

  private func expect(
    _ pixel: Pixel, red: Float, green: Float, blue: Float, alpha: Float,
    tolerance: Float = 0.04, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(abs(pixel.alpha - alpha) <= tolerance, "alpha \(pixel)", sourceLocation: sourceLocation)
    guard alpha > 0.1 else { return }
    #expect(abs(pixel.red - red) <= tolerance, "red \(pixel)", sourceLocation: sourceLocation)
    #expect(abs(pixel.green - green) <= tolerance, "green \(pixel)", sourceLocation: sourceLocation)
    #expect(abs(pixel.blue - blue) <= tolerance, "blue \(pixel)", sourceLocation: sourceLocation)
  }

  @Test("LUB-1072: Web Widget boxes fill their rectangle in paint order")
  func boxesFillInPaintOrder() throws {
    let image = try render([
      Self.box(8, 8, 32, 32, fill: Self.red), Self.box(24, 24, 32, 32, fill: Self.blue),
    ])
    expect(image.pixel(12, 12), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(30, 30), red: 0, green: 0, blue: 1, alpha: 1)
    expect(image.pixel(4, 4), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(60, 4), red: 0, green: 0, blue: 0, alpha: 0)
  }

  @Test("LUB-1072: Web Widget boxes draw rounded corners and borders")
  func boxesDrawRadiusAndBorder() throws {
    let image = try render([
      Self.box(0, 0, 32, 32, fill: Self.red, radius: 16),
      Self.box(32, 32, 32, 32, fill: Self.blue, border: Self.green, borderWidth: 4),
    ])
    expect(image.pixel(1, 1), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(16, 16), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(30, 30), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(34, 48), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(48, 34), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(48, 48), red: 0, green: 0, blue: 1, alpha: 1)
  }

  @Test("Web Widget boxes draw each corner's elliptical radii")
  func boxesDrawPerCornerRadii() throws {
    let image = try render(
      [
        // Square top left, a 32 × 16 ellipse at the top right, circles of 8 at the bottom.
        Self.box(0, 0, 64, 64, fill: Self.red, radii: (0, 0, 32, 16, 8, 8, 8, 8)),
        // Radii larger than the box are scaled down together to 12, which makes it a circle, and
        // its border a ring from radius 8 to 12.
        Self.box(0, 64, 24, 24, fill: Self.blue, border: Self.green, radius: 100, borderWidth: 4),
      ], height: 88)
    expect(image.pixel(0, 0), red: 1, green: 0, blue: 0, alpha: 1)
    // Inside the ellipse's box but outside it, then inside it.
    expect(image.pixel(60, 2), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(36, 4), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(62, 14), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(63, 63), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(60, 60), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(0, 64), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(22, 76), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(12, 76), red: 0, green: 0, blue: 1, alpha: 1)
  }

  @Test("Web Widget clips cut items by their rounded corners")
  func clipsCutRoundedCorners() throws {
    let image = try render([
      Self.box(
        0, 0, 64, 64, fill: Self.red, clip: (0, 0, 64, 64), clipRadii: (32, 32, 0, 0, 0, 0, 0, 0))
    ])
    expect(image.pixel(2, 2), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(32, 32), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(62, 1), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(1, 62), red: 1, green: 0, blue: 0, alpha: 1)
  }

  @Test("Web Widget paints borders whose sides differ in width and color")
  func paintsSideBorders() throws {
    let image = try render(paints: [
      Self.painted(
        0, 0, 64, 64,
        .sideBorder(
          radii: Array(repeating: 0, count: 8), widths: [4, 8, 12, 16],
          colors: [Self.red, Self.green, Self.blue, Self.white], background: 0))
    ])
    expect(image.pixel(32, 1), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(60, 32), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(32, 58), red: 0, green: 0, blue: 1, alpha: 1)
    expect(image.pixel(4, 32), red: 1, green: 1, blue: 1, alpha: 1)
    expect(image.pixel(32, 32), red: 0, green: 0, blue: 0, alpha: 0)
    // The top and left sides meet on the diagonal from (0, 0) to (16, 4).
    expect(image.pixel(14, 1), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(1, 2), red: 1, green: 1, blue: 1, alpha: 1)
  }

  @Test("Web Widget paints dashed borders with a piece at every corner")
  func paintsDashedBorders() throws {
    let image = try render(paints: [
      Self.painted(
        0, 0, 64, 64,
        .dashedBorder(
          radii: Array(repeating: 0, count: 8), width: 4, color: Self.red, background: Self.blue,
          dotted: false))
    ])
    for (x, y) in [(1, 1), (62, 1), (62, 62), (1, 62)] {
      expect(image.pixel(x, y), red: 1, green: 0, blue: 0, alpha: 1)
    }
    // Corners cover 8 pixels of each side. The 48 between hold two 12-pixel dashes 12 apart,
    // centered: from 14 to 26 and from 38 to 50.
    expect(image.pixel(11, 1), red: 0, green: 0, blue: 1, alpha: 1)
    expect(image.pixel(20, 1), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(32, 1), red: 0, green: 0, blue: 1, alpha: 1)
    expect(image.pixel(32, 32), red: 0, green: 0, blue: 1, alpha: 1)
  }

  @Test("Web Widget paints linear, radial and conic gradients")
  func paintsGradients() throws {
    let stops = [
      WebWidgetPaint.Stop(color: Self.red, offset: 0),
      WebWidgetPaint.Stop(color: Self.blue, offset: 1),
    ]
    let image = try render(
      paints: [
        Self.painted(
          0, 0, 64, 16,
          .gradient(shape: LDTXWebWidgetGradientLinear, geometry: [0, 0, 64, 0], stops: stops)),
        Self.painted(
          0, 16, 32, 32,
          .gradient(shape: LDTXWebWidgetGradientRadial, geometry: [16, 16, 16, 16], stops: stops)),
        Self.painted(
          32, 16, 32, 32,
          .gradient(shape: LDTXWebWidgetGradientConic, geometry: [16, 16, 0, 0], stops: stops)),
      ], height: 48)
    expect(image.pixel(0, 8), red: 1, green: 0, blue: 0, alpha: 1, tolerance: 0.06)
    expect(image.pixel(63, 8), red: 0, green: 0, blue: 1, alpha: 1, tolerance: 0.06)
    expect(image.pixel(32, 8), red: 0.5, green: 0, blue: 0.5, alpha: 1, tolerance: 0.06)
    // Red at the radial gradient's center, blue past its radius.
    expect(image.pixel(16, 32), red: 1, green: 0, blue: 0, alpha: 1, tolerance: 0.1)
    expect(image.pixel(1, 17), red: 0, green: 0, blue: 1, alpha: 1)
    // A conic gradient turns clockwise from the top: red just right of it, blue just left.
    expect(image.pixel(49, 17), red: 1, green: 0, blue: 0, alpha: 1, tolerance: 0.1)
    expect(image.pixel(46, 17), red: 0, green: 0, blue: 1, alpha: 1, tolerance: 0.1)
    // A quarter turn, to the right.
    expect(image.pixel(63, 32), red: 0.75, green: 0, blue: 0.25, alpha: 1, tolerance: 0.1)
  }

  @Test("Web Widget paints outer and inset shadows outside and inside their box")
  func paintsShadows() throws {
    let square = [Float](repeating: 0, count: 8)
    let image = try render(paints: [
      Self.painted(
        8, 8, 16, 16,
        .shadow(radii: square, color: Self.blue, background: 0, blur: 0, dx: 8, dy: 0, spread: 0)),
      Self.painted(
        8, 32, 16, 16,
        .shadow(
          radii: square, color: Self.blue, background: Self.red, blur: 8, dx: 0, dy: 0, spread: 0)),
      Self.painted(
        40, 8, 16, 16,
        .insetShadow(radii: square, color: Self.green, blur: 0, dx: 4, dy: 4, spread: 0)),
    ])
    expect(image.pixel(28, 16), red: 0, green: 0, blue: 1, alpha: 1)
    // Not inside its box.
    expect(image.pixel(20, 16), red: 0, green: 0, blue: 0, alpha: 0)
    // A blurred shadow fades out from its box, under the box's background.
    expect(image.pixel(16, 40), red: 1, green: 0, blue: 0, alpha: 1)
    let near = image.pixel(25, 40).alpha
    let far = image.pixel(30, 40).alpha
    expectTrue(near > far && far > 0 && near < 1, "\(near) \(far)")
    // An inset shadow moved right and down lines the top and left.
    expect(image.pixel(42, 16), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(48, 10), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(50, 18), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(58, 16), red: 0, green: 0, blue: 0, alpha: 0)
  }

  /// A 40px Helvetica line of `text` whose top is `y` above its painting's.
  private static func helvetica(_ text: String, y: Float = 0) -> WebWidgetPaint.Text {
    WebWidgetPaint.Text(
      text: text, font: .init(family: "Helvetica", size: 40, weight: 400, italic: false),
      lengths: text.utf16.map { _ in 1 }, offsets: nil, y: y, width: 64, height: 46)
  }

  /// The pixels of `image` in `rect` that are not transparent.
  private static func inked(_ image: Image, _ rect: (Int, Int, Int, Int)) -> [Pixel] {
    var pixels: [Pixel] = []
    for y in rect.1..<rect.1 + rect.3 {
      for x in rect.0..<rect.0 + rect.2 where image.pixel(x, y).alpha > 0 {
        pixels.append(image.pixel(x, y))
      }
    }
    return pixels
  }

  @Test("Web Widget paints underlines that skip ink, stroked text and text shadows")
  func paintsTextVariants() throws {
    // An underline below the baseline of a g, which its descender crosses.
    let image = try render(
      paints: [
        Self.painted(
          0, 40, 64, 3, .inkSkippingLine(color: Self.red, text: Self.helvetica("g", y: -40)))
      ], width: 64, height: 64)
    expect(image.pixel(60, 41), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(11, 41), red: 0, green: 0, blue: 0, alpha: 0)

    let stroked = try render(
      paints: [
        Self.painted(0, 0, 64, 46, .text(Self.helvetica("O"), color: Self.red, stroke: 2, blur: 0))
      ], width: 64, height: 64)
    let outline = Self.inked(stroked, (0, 0, 64, 64))
    expectTrue(outline.count > 100)
    expectTrue(outline.allSatisfy { $0.red == 1 && $0.green == 0 && $0.blue == 0 })
    // The stroke only: the middle of the O is empty.
    expect(stroked.pixel(15, 23), red: 0, green: 0, blue: 0, alpha: 0)

    let shadow = try render(
      paints: [
        Self.painted(0, 0, 64, 46, .text(Self.helvetica("I"), color: Self.blue, stroke: 0, blur: 8))
      ], width: 64, height: 64)
    let blurred = Self.inked(shadow, (0, 0, 64, 64))
    expectTrue(blurred.allSatisfy { $0.red == 0 && $0.green == 0 && $0.blue == 1 })
    expectTrue(blurred.contains { $0.alpha > 0 && $0.alpha < 0.5 })
    expectTrue(blurred.count > 300)
  }

  @Test("Web Widget paints follow their item's transform, opacity and clip")
  func paintsFollowTheirItem() throws {
    let fill = WebWidgetPaint.Shape.polygon(
      color: Self.red, points: [SIMD2(0, 0), SIMD2(16, 0), SIMD2(16, 16), SIMD2(0, 16)])
    let image = try render(
      paints: [
        Self.painted(0, 0, 16, 16, fill, m: (2, 0, 0, 2, 4, 4)),
        Self.painted(0, 0, 16, 16, fill, m: (1, 0, 0, 1, 40, 8), opacity: 0.5),
        Self.painted(40, 40, 16, 16, fill, clip: (40, 40, 8, 64)),
      ], scale: 1)
    expect(image.pixel(5, 5), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(35, 35), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(37, 37), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(48, 16), red: 1, green: 0, blue: 0, alpha: 0.5)
    expect(image.pixel(44, 44), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(52, 44), red: 0, green: 0, blue: 0, alpha: 0)
  }

  @Test("Web Widget paints each painting once and keeps it under its byte budget")
  func paintsAreCached() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let painter = WebWidgetPainter(
      device: device, limits: .init(maximumCacheByteCount: 64 * 64 * 4 * 2))
    func paint(_ color: UInt32) -> WebWidgetPaint {
      WebWidgetPaint(.blurredFill(color: color, deviation: 0), width: 64, height: 64)
    }
    let first = try require(painter.painted(paint(Self.red), scale: 1))
    expectTrue(painter.painted(paint(Self.red), scale: 1)?.texture === first.texture)
    expectTrue(painter.painted(paint(Self.red), scale: 2)?.texture !== first.texture)
    _ = painter.painted(paint(Self.blue), scale: 1)
    _ = painter.painted(paint(Self.green), scale: 1)
    expectTrue(painter.cachedByteCount <= 64 * 64 * 4 * 2)
    expectTrue(painter.painted(paint(Self.red), scale: 1)?.texture !== first.texture)
    expectEqual(WebWidgetPainter.paintScale(for: 1), 1)
    expectEqual(WebWidgetPainter.paintScale(for: 2), 2)
    expectTrue(abs(WebWidgetPainter.paintScale(for: 1.1) - exp2(Float(0.25))) < 1e-5)
  }

  @Test("LUB-1072: Web Widget items follow their transform, opacity and clip")
  func itemsFollowTransformOpacityAndClip() throws {
    let image = try render([
      // Scaled by 2 and moved right by 32: covers x 40..56, y 8..24.
      Self.box(4, 4, 8, 8, fill: Self.red, m: (2, 0, 0, 2, 32, 0)),
      Self.box(0, 32, 32, 16, fill: Self.blue, opacity: 0.5),
      Self.box(0, 48, 64, 16, fill: Self.green, clip: (0, 0, 32, 64)),
    ])
    expect(image.pixel(48, 16), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(36, 16), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(8, 8), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(16, 40), red: 0, green: 0, blue: 1, alpha: 0.5)
    expect(image.pixel(16, 56), red: 0, green: 1, blue: 0, alpha: 1)
    expect(image.pixel(48, 56), red: 0, green: 0, blue: 0, alpha: 0)
  }

  @Test("LUB-1072: Web Widget canvas color fills the background and scale enlarges the output")
  func canvasColorAndScale() throws {
    let image = try render(
      [Self.box(0, 0, 8, 8, fill: Self.red)], canvasColor: Self.rgba("rgb(0, 0, 255)"), width: 16,
      height: 16, scale: 2)
    expectEqual(image.width, 32)
    expectEqual(image.height, 32)
    expect(image.pixel(8, 8), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(24, 24), red: 0, green: 0, blue: 1, alpha: 1)
  }

  @Test("LUB-1072: Web Widget text lines draw inside their line box and clip")
  func textDrawsInsideLineBox() throws {
    var text = LDTXWebWidgetItem()
    text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    text.m = Self.identity
    text.x = 4
    text.y = 16
    text.w = 56
    text.h = 32
    text.opacity = 1
    text.fontSize = 24
    text.fontWeight = 700
    text.fill = Self.white
    text.source = 4
    text.fontFamily = 5
    text.glyphStart = 0
    text.glyphCount = 5
    text.hasClip = 1
    text.clip = (0, 0, 32, 64)
    let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = 4 + Float(index) * 11
      glyph.length = 1
      return glyph
    }
    let image = try render([text], glyphs: glyphs)
    var inside = 0
    var outside = 0
    for y in 0..<64 {
      for x in 0..<64 where image.pixel(x, y).alpha > 0.5 {
        if x < 32, (8..<56).contains(y) { inside += 1 } else { outside += 1 }
        expect(image.pixel(x, y), red: 1, green: 1, blue: 1, alpha: image.pixel(x, y).alpha)
      }
    }
    expectTrue(inside > 40)
    expectEqual(outside, 0)
  }

  @Test("LUB-1072: Web Widget draws one cached line at each of its positions")
  func cachedLineDrawsAtEachPosition() throws {
    var line = LDTXWebWidgetItem()
    line.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    line.m = Self.identity
    line.x = 4
    line.w = 56
    line.h = 24
    line.opacity = 1
    line.fontSize = 20
    line.fontWeight = 400
    line.fill = Self.white
    line.source = 4
    line.fontFamily = 5
    line.glyphStart = 0
    line.glyphCount = 5
    var lower = line
    line.y = 2
    lower.y = 34
    let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = 4 + Float(index) * 11
      glyph.length = 1
      return glyph
    }
    let image = try render([line, lower], glyphs: glyphs)
    // Both lines share one texture, and each is drawn in its own line box.
    func ink(_ rows: Range<Int>) -> Int {
      rows.reduce(0) { sum, y in sum + (0..<64).filter { image.pixel($0, y).alpha > 0.5 }.count }
    }
    expectTrue(ink(0..<32) > 40)
    expectEqual(ink(0..<32), ink(32..<64))
  }

  @Test("LUB-1072: Web Widget lines drawn from cached glyph rasters match drawing every glyph")
  func glyphRastersMatchDrawingEveryGlyph() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let strings = [
      "rgb(0, 0, 0)", "rgba(220, 20, 60, 0.6)", "system-ui", "\"Hiragino Sans\"", "Chalkduster",
      "Times", "Illuminate 123 文字", "東京都の天気は晴れ", "The quick brown fox",
    ]
    func bytes(_ texture: MTLTexture?) throws -> [UInt8] {
      guard let texture else { return [] }
      let shared = try require(
        device.makeTexture(
          descriptor: {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
              pixelFormat: texture.pixelFormat, width: texture.width, height: texture.height,
              mipmapped: false)
            descriptor.textureType = texture.textureType
            descriptor.arrayLength = texture.arrayLength
            descriptor.storageMode = .shared
            return descriptor
          }()))
      let commands = try require(device.makeCommandQueue()?.makeCommandBuffer())
      let blit = try require(commands.makeBlitCommandEncoder())
      blit.copy(from: texture, to: shared)
      blit.endEncoding()
      commands.commit()
      commands.waitUntilCompleted()
      let bytesPerPixel = texture.pixelFormat == .r8Unorm ? 1 : 4
      let sliceBytes = texture.width * texture.height * bytesPerPixel
      var all: [UInt8] = []
      for slice in 0..<texture.arrayLength {
        var pixels = [UInt8](repeating: 0, count: sliceBytes)
        shared.getBytes(
          &pixels, bytesPerRow: texture.width * bytesPerPixel, bytesPerImage: sliceBytes,
          from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0,
          slice: slice)
        all += pixels
      }
      return all
    }
    // One rasterizer keeps its glyph rasters across phases; the other draws every glyph. Both
    // draw line textures, which are compared here.
    let cached = WebWidgetTextRasterizer(device: device, usesAtlas: false)
    let fonts:
      [(
        family: UInt32, size: Float, weight: UInt16, italic: UInt8, fill: UInt32,
        source: UInt32
      )] = [
        (2, 18, 400, 0, 0, 6), (2, 7, 400, 0, 1, 8), (3, 24, 400, 1, 0, 7), (4, 18, 700, 0, 0, 8),
        (5, 20, 400, 1, 1, 8),
      ]
    for font in fonts {
      for phase in stride(from: 0, to: 64, by: 7) {
        var item = LDTXWebWidgetItem()
        item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
        item.m = (1, 0, 0, 1, Float(phase) / 128, Float(phase % 3) / 128)
        item.x = 3.3
        item.w = 300
        item.h = font.size * 1.4
        item.opacity = 1
        item.fontSize = font.size
        item.fontWeight = font.weight
        item.italic = font.italic
        item.typeset = 1
        item.fill = Self.rgba(strings[Int(font.fill)])
        item.fontFamily = font.family
        item.source = font.source
        let units = strings[Int(font.source)].utf16.count
        item.glyphCount = UInt32(units)
        let glyphs = (0..<units).map { _ -> LDTXWebWidgetGlyph in
          var glyph = LDTXWebWidgetGlyph()
          glyph.length = 1
          return glyph
        }
        let list = WebWidgetDisplayList(items: [], glyphs: glyphs, strings: strings)
        let plain = WebWidgetTextRasterizer(device: device, cachesGlyphs: false)
        let expected = try require(plain.line(for: item, in: list, targetScale: 2))
        let actual = try require(cached.line(for: item, in: list, targetScale: 2))
        expectEqual(actual.rect, expected.rect, "\(font) phase \(phase)")
        try expectEqual(bytes(actual.coverage), bytes(expected.coverage), "\(font) phase \(phase)")
      }
    }
    // Fifty lines of 7 to 19 glyphs, four impressions for bold: phases share glyph rasters.
    try expectTrue(#require(cached.glyphRasters).count < 200)
  }

  @Test("LUB-1072: Web Widget lines drawn from the glyph atlas match lines drawn from textures")
  func glyphAtlasMatchesLineTextures() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let strings = [
      "rgb(0, 0, 0)", "rgb(255, 255, 255)", "rgba(220, 20, 60, 0.6)", "system-ui",
      "\"Hiragino Sans\"", "Chalkduster", "Times", "Illuminate 123 文字", "東京都の天気は晴れ",
      "AVAWAY ffi fl Tj", "Hi 😀 ok", "rgb(40, 90, 200)",
    ]
    func canvas(_ renderer: MetalWebWidgetRenderer) throws -> [UInt8] {
      let canvas = try require(renderer.canvas)
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
      descriptor.storageMode = .shared
      let shared = try require(device.makeTexture(descriptor: descriptor))
      let commands = try require(device.makeCommandQueue()?.makeCommandBuffer())
      let blit = try require(commands.makeBlitCommandEncoder())
      blit.copy(from: canvas, to: shared)
      blit.endEncoding()
      commands.commit()
      commands.waitUntilCompleted()
      var pixels = [UInt8](repeating: 0, count: canvas.width * canvas.height * 4)
      shared.getBytes(
        &pixels, bytesPerRow: canvas.width * 4,
        from: MTLRegionMake2D(0, 0, canvas.width, canvas.height), mipmapLevel: 0)
      return pixels
    }
    // Family, size, weight, italic, fill, text, opacity. Synthetic bold overlaps four
    // impressions of every glyph; the emoji line keeps its texture.
    let lines: [(UInt32, Float, UInt16, UInt8, UInt32, UInt32, Float)] = [
      (3, 18, 400, 0, 0, 7, 1), (4, 24, 400, 1, 2, 8, 1), (5, 18, 700, 0, 1, 9, 1),
      (5, 32, 700, 1, 2, 9, 0.5), (6, 12, 400, 0, 1, 10, 1),
    ]
    for scale in [1, 2] as [Float] {
      let atlas = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
      let textures = try MetalWebWidgetRenderer(
        device: device, usesGlyphAtlas: false, keepsCanvas: true)
      for frame in 0..<4 {
        var glyphs: [LDTXWebWidgetGlyph] = []
        var items = [Self.box(0, 0, 320, 240, fill: Self.rgba(strings[11]))]
        for (index, line) in lines.enumerated() {
          let units = strings[Int(line.5)].utf16.count
          var item = LDTXWebWidgetItem()
          item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
          // Offsets on the 1/64 target pixel grid, where a line texture lands on whole pixels.
          item.m = (
            1, 0, 0, 1, Float((frame * 23 + index * 7) % 64) / 64 / scale + Float(frame),
            Float((frame * 11 + index * 5) % 64) / 64 / scale
          )
          item.x = 4
          item.y = Float(index) * 44 + 2
          // Wider than every line, which a line texture would clip and the atlas would not.
          item.w = 600
          item.h = line.1 * 1.3
          item.opacity = line.6
          item.fontSize = line.1
          item.fontWeight = line.2
          item.italic = line.3
          item.typeset = 1
          item.fill = Self.rgba(strings[Int(line.4)])
          item.fontFamily = line.0
          item.source = line.5
          if index == 0 {
            item.hasClip = 1
            item.clip = (10, 0, 80, 240)
          }
          item.glyphStart = UInt32(glyphs.count)
          item.glyphCount = UInt32(units)
          for _ in 0..<units {
            var glyph = LDTXWebWidgetGlyph()
            glyph.length = 1
            glyphs.append(glyph)
          }
          items.append(item)
          if index == 2 {
            // An overlapping line in the same font.
            item.m.4 += 3 + 21 / 64 / scale
            item.m.5 += 4 + 7 / 64 / scale
            items.append(item)
          }
        }
        let list = WebWidgetDisplayList(items: items, glyphs: glyphs, strings: strings)
        _ = try atlas.render(list, width: 320, height: 240, scale: scale)
        _ = try textures.render(list, width: 320, height: 240, scale: scale)
        let drawn = try canvas(atlas)
        let expected = try canvas(textures)
        let differing = drawn.indices.filter { drawn[$0] != expected[$0] }
        let width = Int(320 * scale)
        expectTrue(
          differing.isEmpty,
          "scale \(scale) frame \(frame): \(differing.count) bytes differ, first at x \(differing.first.map { $0 / 4 % width } ?? 0) y \(differing.first.map { $0 / 4 / width } ?? 0) channel \(differing.first.map { $0 % 4 } ?? 0): \(differing.first.map { drawn[$0] } ?? 0) from the atlas, \(differing.first.map { expected[$0] } ?? 0) from textures"
        )
      }
      try expectTrue(#require(atlas.text.atlas).count > 0)
    }
  }

  @Test("LUB-1072: Web Widget text cache evicts the least recently used line")
  func textCacheEvictsLeastRecentlyUsed() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let strings = ["rgb(255, 255, 255)", "Helvetica", "AAAA", "BBBB", "CCCC", "DDDD"]
    func line(_ source: UInt32) -> LDTXWebWidgetItem {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      item.m = Self.identity
      item.w = 60
      item.h = 20
      item.opacity = 1
      item.fontSize = 16
      item.fontWeight = 400
      item.typeset = 1
      item.fill = Self.rgba(strings[0])
      item.fontFamily = 1
      item.source = source
      return item
    }
    let list = WebWidgetDisplayList(items: [], strings: strings)
    let probe = WebWidgetTextRasterizer(device: device, usesAtlas: false)
    _ = probe.line(for: line(2), in: list, targetScale: 1)
    let lineBytes = probe.cachedByteCount
    expectTrue(lineBytes > 0)
    // Room for three of the four lines, which rasterize to the same size.
    let text = WebWidgetTextRasterizer(device: device, byteLimit: lineBytes * 3, usesAtlas: false)
    func texture(_ source: UInt32) throws -> MTLTexture {
      let line = try require(text.line(for: line(source), in: list, targetScale: 1))
      return try require(line.coverage ?? line.color)
    }
    let a = try texture(2)
    let b = try texture(3)
    _ = try texture(4)
    // Using A again leaves B the least recently used, so D evicts B.
    try expectTrue(texture(2) === a)
    _ = try texture(5)
    expectEqual(text.cachedLineCount, 3)
    expectTrue(text.cachedByteCount <= lineBytes * 3)
    try expectTrue(texture(2) === a)
    try expectTrue(texture(3) !== b)
  }

  @Test("LUB-1072: Web Widget composites text over the canvas in Core Graphics' 8-bit steps")
  func textCompositesAsCoreGraphics() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    // Bold Chalkduster is synthesized, so its coverage has four impressions; Helvetica is not.
    // An alpha of 0.7 is 178.5 / 255, which Core Graphics rounds up.
    for (family, weight, fill) in [(6, 700, 8), (5, 400, 9), (6, 700, 10)]
      as [(UInt32, UInt16, UInt32)]
    {
      let renderer = try MetalWebWidgetRenderer(
        device: device, usesGlyphAtlas: false, keepsCanvas: true)
      var text = LDTXWebWidgetItem()
      text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      text.m = Self.identity
      text.x = 4
      text.y = 8
      text.w = 56
      text.h = 24
      text.opacity = 1
      text.fontSize = 18
      text.fontWeight = weight
      text.fill = Self.rgba(Self.strings[Int(fill)])
      text.source = 4
      text.fontFamily = family
      text.glyphStart = 0
      text.glyphCount = 5
      let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
        var glyph = LDTXWebWidgetGlyph()
        glyph.x = 4 + Float(index) * 11
        glyph.length = 1
        return glyph
      }
      let list = WebWidgetDisplayList(
        items: [Self.box(0, 0, 64, 40, fill: Self.rgba(Self.strings[7])), text], glyphs: glyphs,
        strings: Self.strings)
      _ = try require(try renderer.render(list, width: 64, height: 40, scale: 2))
      let canvas = try readCanvas(try require(renderer.canvas), device: device)

      // The same line's coverage composited over the box on the CPU.
      let line = try require(renderer.text.line(for: text, in: list, targetScale: 2))
      let coverage = try require(line.coverage)
      let slices = (0..<coverage.arrayLength).map { slice in
        var bytes = [UInt8](repeating: 0, count: coverage.width * coverage.height)
        coverage.getBytes(
          &bytes, bytesPerRow: coverage.width, bytesPerImage: coverage.width * coverage.height,
          from: MTLRegionMake2D(0, 0, coverage.width, coverage.height), mipmapLevel: 0,
          slice: slice)
        return bytes
      }
      let color = WebWidgetColor(rgba: text.fill)
      let source = [color.red, color.green, color.blue].map {
        Int(($0 / color.alpha * 255).rounded())
      }
      let alpha = Int((color.alpha * 255).rounded(.toNearestOrAwayFromZero))
      if fill == 10 { expectEqual(alpha, 179) }
      let originX = Int((line.rect.x * 2).rounded())
      let originY = Int((line.rect.y * 2).rounded())
      var expected = [UInt8](repeating: 0, count: 128 * 80 * 4)
      var drawn = 0
      for y in 0..<80 {
        for x in 0..<128 {
          let tx = x - originX
          let ty = y - originY
          let inside = tx >= 0 && ty >= 0 && tx < coverage.width && ty < coverage.height
          let texel = ty * coverage.width + tx
          let impressions = inside ? slices.map { Int($0[texel]) } : [0]
          if impressions.contains(where: { $0 > 0 }) { drawn += 1 }
          for (channel, start) in [20, 40, 120, 255].enumerated() {
            expected[(y * 128 + x) * 4 + channel] = UInt8(
              impressions.reduce(start) {
                WebWidgetFontSynthesisIntegrationTestSuite.compositeText(
                  $0, source: channel < 3 ? source[channel] : 255, alpha: alpha, coverage: $1,
                  black: source == [0, 0, 0])
              })
          }
        }
      }
      expectTrue(drawn > 100)
      // Synthetic bold draws four impressions over the middle of its strokes, and neighboring
      // glyphs overlap at their antialiased edges.
      expectTrue(coverage.arrayLength >= (weight == 700 ? 4 : 2))
      expectEqual(canvas, expected, "\(Self.strings[Int(family)])")
    }
  }

  /// The premultiplied RGBA8 pixels of a private canvas texture.
  private func readCanvas(_ canvas: MTLTexture, device: MTLDevice) throws -> [UInt8] {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
    descriptor.storageMode = .shared
    let shared = try require(device.makeTexture(descriptor: descriptor))
    let queue = try require(device.makeCommandQueue())
    let commands = try require(queue.makeCommandBuffer())
    let blit = try require(commands.makeBlitCommandEncoder())
    blit.copy(from: canvas, to: shared)
    blit.endEncoding()
    commands.commit()
    commands.waitUntilCompleted()
    var bytes = [UInt8](repeating: 0, count: canvas.width * canvas.height * 4)
    shared.getBytes(
      &bytes, bytesPerRow: canvas.width * 4,
      from: MTLRegionMake2D(0, 0, canvas.width, canvas.height), mipmapLevel: 0)
    return bytes
  }

  @Test("LUB-1072: Web Widget output textures are reused only when unreferenced")
  func outputTexturesAreReusedOnlyWhenUnreferenced() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    // Each frame draws another list, as an unchanged one returns the last output.
    func list(_ frame: Int) -> WebWidgetDisplayList {
      WebWidgetDisplayList(
        items: [Self.box(Float(frame), 0, 4, 4, fill: Self.red)], strings: Self.strings)
    }
    var held: [RetainedOverlayTexture] = []
    for frame in 0..<MetalWebWidgetRenderer.outputPoolSize {
      held.append(try require(try renderer.render(list(frame), width: 8, height: 8, scale: 1)))
    }
    expectEqual(Set(held.map { ObjectIdentifier($0) }).count, MetalWebWidgetRenderer.outputPoolSize)
    try expectTrue(renderer.render(list(3), width: 8, height: 8, scale: 1) == nil)
    let released = ObjectIdentifier(held.removeFirst())
    let reused = try require(try renderer.render(list(4), width: 8, height: 8, scale: 1))
    expectEqual(ObjectIdentifier(reused), released)
  }

  @Test("LUB-1072: Web Widget returns the last output for an unchanged list")
  func unchangedListsReturnTheLastOutput() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    func list(_ x: Float) -> WebWidgetDisplayList {
      WebWidgetDisplayList(items: [Self.box(x, 0, 4, 4, fill: Self.red)], strings: Self.strings)
    }
    let first = try require(try renderer.render(list(0), width: 8, height: 8, scale: 1))
    let same = try require(try renderer.render(list(0), width: 8, height: 8, scale: 1))
    expectTrue(same === first)
    let resized = try require(try renderer.render(list(0), width: 8, height: 8, scale: 2))
    expectTrue(resized !== first)
    let moved = try require(try renderer.render(list(1), width: 8, height: 8, scale: 2))
    expectTrue(moved !== resized)
    try expectEqual(read(moved, device: device).pixel(0, 0).alpha, 0)

    // A frame with an image still loading is drawn again, as the image may have loaded since.
    var noFetches = WebWidgetImageCache.Limits()
    noFetches.maximumConcurrentFetches = 0
    let unloaded = try MetalWebWidgetRenderer(device: device, imageLimits: noFetches)
    let source = "data:image/png;base64,"
    let image = WebWidgetDisplayList(
      items: [Self.image(0, 0, 4, 4, source: UInt32(Self.strings.count))],
      strings: Self.strings + [source])
    let pending = try require(try unloaded.render(image, width: 8, height: 8, scale: 1))
    let again = try require(try unloaded.render(image, width: 8, height: 8, scale: 1))
    expectTrue(again !== pending)
  }

  @Test("LUB-1072: Web Widget draws only what changed and matches drawing everything")
  func damagedFramesMatchFullFrames() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    func text(_ source: UInt32, _ strings: [String], x: Float, y: Float, size: Float)
      -> (LDTXWebWidgetItem, Int)
    {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      item.m = (1, 0, 0, 1, 0.25, 0)
      item.x = x
      item.y = y
      item.w = 200
      item.h = size * 1.3
      item.opacity = 1
      item.fontSize = size
      item.fontWeight = 400
      item.typeset = 1
      item.fill = Self.rgba(strings[0])
      item.fontFamily = 1
      item.source = source
      return (item, strings[Int(source)].utf16.count)
    }
    // A clock that ticks, a box that moves, and lines that stay, some under the moving box.
    func list(_ frame: Int, extraLine: Bool = false) -> WebWidgetDisplayList {
      var strings = ["rgb(0, 0, 0)", "system-ui", "rgb(250, 250, 250)", "rgba(40, 90, 200, 0.5)"]
      strings.append("12:00:0\(frame % 10)")
      for index in 0..<8 { strings.append("Chat line \(index): the quick brown fox") }
      var items = [Self.box(0, 0, 320, 240, fill: Self.rgba(strings[2]))]
      var glyphs: [LDTXWebWidgetGlyph] = []
      func append(_ entry: (LDTXWebWidgetItem, Int)) {
        var item = entry.0
        item.glyphStart = UInt32(glyphs.count)
        item.glyphCount = UInt32(entry.1)
        for _ in 0..<entry.1 {
          var glyph = LDTXWebWidgetGlyph()
          glyph.length = 1
          glyphs.append(glyph)
        }
        items.append(item)
      }
      append(text(4, strings, x: 240, y: 4, size: 14))
      for index in 0..<(extraLine ? 8 : 7) {
        append(text(UInt32(5 + index), strings, x: 4, y: 40 + Float(index) * 22, size: 16))
      }
      items.append(
        Self.box(20 + Float(frame) * 3, 60, 30, 20, fill: Self.rgba(strings[3]), radius: 6))
      return WebWidgetDisplayList(items: items, glyphs: glyphs, strings: strings)
    }
    // Each frame reuses an output that holds an older frame: the last one, or the one three
    // frames before while the caller holds the last two outputs, as a compositor and a snapshot
    // may. The part drawn spans every change since.
    for (scale, holds) in [(1, 0), (2, 0), (1, 2)] as [(Float, Int)] {
      let damaged = try MetalWebWidgetRenderer(device: device)
      let full = try MetalWebWidgetRenderer(device: device, rendersDamage: false)
      var held: [RetainedOverlayTexture] = []
      for frame in 0..<8 {
        let next = list(frame, extraLine: frame == 5)
        let output = try require(try damaged.render(next, width: 320, height: 240, scale: scale))
        let drawn = try read(output, device: device)
        held.append(output)
        if held.count > holds { held.removeFirst() }
        let expected = try read(
          try require(try full.render(next, width: 320, height: 240, scale: scale)),
          device: device)
        // Frames whose output holds no frame yet, or a frame with another line count, are drawn
        // in full.
        let whole = holds == 0 ? [0, 5, 6] : [0, 1, 2, 5]
        expectEqual(
          (damaged.lastDamage == nil), whole.contains(frame), "holds \(holds) frame \(frame)")
        expectEqual(drawn.color, expected.color, "scale \(scale) frame \(frame) color")
        expectEqual(drawn.alpha, expected.alpha, "scale \(scale) frame \(frame) alpha")
      }
    }
  }

  @Test("Web Widget frames whose changes span nothing or everything match drawing everything")
  func damageWithoutFiniteExtentMatchesFullFrames() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let still = Self.box(4, 4, 8, 8, fill: Self.red)
    var offscale = Self.box(16, 4, 8, 8, fill: Self.blue)
    offscale.m = (.infinity, 0, 0, 1, 0, 0)
    // Each list differs from the one before. The second changes only a string no item uses, so
    // no item changed; the third and fourth move an item to and from a transform that is not
    // finite; the last two have no items at all.
    let lists = [
      WebWidgetDisplayList(items: [still], strings: Self.strings),
      WebWidgetDisplayList(items: [still], strings: Self.strings + ["unused"]),
      WebWidgetDisplayList(items: [still, offscale], strings: Self.strings),
      WebWidgetDisplayList(
        items: [still, Self.box(16, 4, 8, 8, fill: Self.blue)], strings: Self.strings),
      WebWidgetDisplayList(items: [], strings: Self.strings),
      WebWidgetDisplayList(items: [], strings: Self.strings + ["unused"]),
    ]
    let damaged = try MetalWebWidgetRenderer(device: device)
    let full = try MetalWebWidgetRenderer(device: device, rendersDamage: false)
    for (index, list) in lists.enumerated() {
      let drawn = try read(
        try require(try damaged.render(list, width: 32, height: 16, scale: 1)), device: device)
      let expected = try read(
        try require(try full.render(list, width: 32, height: 16, scale: 1)), device: device)
      expectEqual(drawn.color, expected.color, "list \(index) color")
      expectEqual(drawn.alpha, expected.alpha, "list \(index) alpha")
    }
  }

  /// A `data:` URL of a PNG filled with one opaque sRGB color.
  private static func pngDataURL(
    width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat
  ) throws -> String {
    let context = try require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try require(context.makeImage())
    let data = NSMutableData()
    let destination = try require(
      CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    expectTrue(CGImageDestinationFinalize(destination))
    return "data:image/png;base64," + (data as Data).base64EncodedString()
  }

  private static func image(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float, source: UInt32, radius: Float = 0,
    opacity: Float = 1, m: (Float, Float, Float, Float, Float, Float) = identity
  ) -> LDTXWebWidgetItem {
    var item = box(
      x, y, w, h, fill: 0, radius: radius, opacity: opacity, m: m)
    item.kind = UInt8(LDTXWebWidgetItemKindImage.rawValue)
    item.source = source
    return item
  }

  private func waitForImage(
    _ renderer: MetalWebWidgetRenderer, _ source: String, timeout: Duration = .seconds(5)
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while renderer.images.texture(for: source) == nil, !renderer.images.hasFailed(source),
      ContinuousClock.now < deadline
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    expectTrue(renderer.images.texture(for: source) != nil)
  }

  @Test("LUB-1072: Web Widget images draw once loaded, with rounded corners, transform and opacity")
  func imagesDrawOnceLoaded() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let red = try Self.pngDataURL(width: 8, height: 8, red: 1, green: 0, blue: 0)
    let green = try Self.pngDataURL(width: 4, height: 4, red: 0, green: 1, blue: 0)
    let strings = Self.strings + [red, green]
    let redIndex = UInt32(Self.strings.count)
    let greenIndex = redIndex + 1
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 64, 16, fill: Self.blue),
        Self.image(0, 0, 32, 32, source: redIndex, radius: 16),
        // Scaled by 2 and moved: covers x 32..64, y 32..64 at half opacity.
        Self.image(0, 0, 16, 16, source: greenIndex, opacity: 0.5, m: (2, 0, 0, 2, 32, 32)),
      ], strings: strings)

    // Images that have not loaded are skipped; the frame is still drawn. A renderer that cannot
    // start fetches keeps them unloaded: a data: URL can finish loading before `texture(for:)`
    // returns, so the first frame of a normal renderer may already draw it.
    var noFetches = WebWidgetImageCache.Limits()
    noFetches.maximumConcurrentFetches = 0
    let unloaded = try MetalWebWidgetRenderer(device: device, imageLimits: noFetches)
    let first = try read(
      try require(try unloaded.render(list, width: 64, height: 64, scale: 1)), device: device)
    expect(first.pixel(16, 20), red: 0, green: 0, blue: 0, alpha: 0)
    expect(first.pixel(16, 8), red: 0, green: 0, blue: 1, alpha: 1)

    try await waitForImage(renderer, red)
    try await waitForImage(renderer, green)
    let image = try read(
      try require(try renderer.render(list, width: 64, height: 64, scale: 1)), device: device)
    expect(image.pixel(16, 16), red: 1, green: 0, blue: 0, alpha: 1)
    expect(image.pixel(16, 28), red: 1, green: 0, blue: 0, alpha: 1)
    // Outside the circle the box underneath shows, and below it nothing.
    expect(image.pixel(1, 1), red: 0, green: 0, blue: 1, alpha: 1)
    expect(image.pixel(1, 30), red: 0, green: 0, blue: 0, alpha: 0)
    expect(image.pixel(48, 48), red: 0, green: 1, blue: 0, alpha: 0.5)
    expect(image.pixel(28, 48), red: 0, green: 0, blue: 0, alpha: 0)
  }

  @Test("LUB-1072: Web Widget images over a limit or undecodable are never drawn")
  func imagesOverLimitsAreSkipped() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    var limits = WebWidgetImageCache.Limits()
    limits.maximumDimension = 8
    let cache = WebWidgetImageCache(device: device, limits: limits)
    let wide = try Self.pngDataURL(width: 16, height: 4, red: 1, green: 0, blue: 0)
    let small = try Self.pngDataURL(width: 8, height: 8, red: 1, green: 0, blue: 0)
    let garbage = "data:image/png;base64," + Data("not an image".utf8).base64EncodedString()
    let sources = [wide, garbage, "file:///etc/hosts", "ftp://example.com/a.png"]
    for source in sources + [small] { _ = cache.texture(for: source) }
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline,
      !(sources.allSatisfy(cache.hasFailed) && cache.texture(for: small) != nil)
    {
      try await Task.sleep(for: .milliseconds(10))
    }
    for source in sources { expectTrue(cache.hasFailed(source)) }
    expectTrue(cache.texture(for: small) != nil)

    var tight = WebWidgetImageCache.Limits()
    tight.maximumByteCount = 16
    let byteLimited = WebWidgetImageCache(device: device, limits: tight)
    guard case .failure(.tooLarge) = byteLimited.decode(Data(count: 17)) else {
      Issue.record("Expected an oversized image to be rejected")
      return
    }
  }

  @Test("LUB-1072: A Web Widget image cache can go away while its downloads start")
  func imageCacheReleasedDuringDownloads() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let source = try Self.pngDataURL(width: 8, height: 8, red: 1, green: 0, blue: 0)
    // Each cache is released right after starting a download, before the download has
    // created its URL session task. Starting a task on an invalidated session aborts the process.
    // The result is not checked: a data: URL can finish loading before `texture(for:)` returns.
    for index in 0..<200 {
      let cache = WebWidgetImageCache(device: device)
      _ = cache.texture(for: source + String(repeating: "=", count: index % 3))
    }
    try await Task.sleep(for: .milliseconds(500))
  }

  @Test("LUB-1072: Web Widget image cache evicts the least recently used images")
  func imageCacheEvictsLeastRecentlyUsed() async throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    var limits = WebWidgetImageCache.Limits()
    // Two 8 × 8 images fit; a third evicts the least recently used.
    limits.maximumCacheByteCount = 8 * 8 * 4 * 2
    let cache = WebWidgetImageCache(device: device, limits: limits)
    let sources = try [0.0, 0.5, 1.0].map {
      try Self.pngDataURL(width: 8, height: 8, red: $0, green: 0, blue: 0)
    }
    func load(_ source: String) async throws {
      // Returns as soon as the texture appears; the deadline only bounds a stalled test process.
      let deadline = ContinuousClock.now + .seconds(30)
      while cache.texture(for: source) == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    try await load(sources[0])
    try await load(sources[1])
    _ = cache.texture(for: sources[0])
    try await load(sources[2])
    expectEqual(cache.cachedByteCount, 8 * 8 * 4 * 2)
    // Reading without fetching: `texture(for:)` would start fetching the evicted image again,
    // and that fetch can finish before it returns.
    expectTrue(cache.cachedTexture(for: sources[0]) != nil)
    expectTrue(cache.cachedTexture(for: sources[2]) != nil)
    expectTrue(cache.cachedTexture(for: sources[1]) == nil)
  }

  @Test("LUB-1072: Web Widget text raster scale is a power of two")
  func textRasterScaleIsPowerOfTwo() {
    expectEqual(WebWidgetTextRasterizer.scaleExponent(m: (1, 0, 0, 1), targetScale: 1), 0)
    expectEqual(WebWidgetTextRasterizer.scaleExponent(m: (1.5, 0, 0, 1.5), targetScale: 1), 1)
    expectEqual(WebWidgetTextRasterizer.scaleExponent(m: (0.3, 0, 0, 0.3), targetScale: 1), -1)
    expectEqual(WebWidgetTextRasterizer.scaleExponent(m: (100, 0, 0, 100), targetScale: 1), 3)
    expectEqual(
      WebWidgetTextRasterizer.families("'Open Sans', \"A B\" , serif"),
      [
        "Open Sans", "A B", "serif",
      ])
    expectEqual(WebWidgetTextRasterizer.cssWeight(400), 0)
    expectEqual(WebWidgetTextRasterizer.cssWeight(700), 0.4)
    expectTrue(abs(WebWidgetTextRasterizer.cssWeight(650) - 0.35) < 1e-6)
  }
}
