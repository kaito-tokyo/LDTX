// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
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

  private static func box(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float, fill: UInt32, border: UInt32 = 0,
    radius: Float = 0, borderWidth: Float = 0, opacity: Float = 1,
    m: (Float, Float, Float, Float, Float, Float) = identity,
    clip: (Float, Float, Float, Float)? = nil
  ) -> LDTXWebWidgetItem {
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindBox.rawValue)
    item.m = m
    item.x = x
    item.y = y
    item.w = w
    item.h = h
    item.opacity = opacity
    item.radius = radius
    item.borderWidth = borderWidth
    item.fill = fill
    item.border = border
    item.source = LDTX_WEB_WIDGET_NO_STRING
    item.fontFamily = LDTX_WEB_WIDGET_NO_STRING
    if let clip {
      item.hasClip = 1
      item.clip = clip
    }
    return item
  }

  private static let strings = [
    "rgb(255, 0, 0)", "rgb(0, 0, 255)", "rgb(0, 255, 0)", "rgb(255, 255, 255)", "Hello",
    "\"No Such Family\", Helvetica, sans-serif",
  ]
  private static let red: UInt32 = 0
  private static let blue: UInt32 = 1
  private static let green: UInt32 = 2
  private static let white: UInt32 = 3

  private func render(
    _ items: [LDTXWebWidgetItem], glyphs: [LDTXWebWidgetGlyph] = [], canvasColor: String? = nil,
    width: Int = 64, height: Int = 64, scale: Float = 1
  ) throws -> Image {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let list = WebWidgetDisplayList(
      items: items, glyphs: glyphs, strings: Self.strings, canvasColor: canvasColor)
    let output = try #require(try renderer.render(list, width: width, height: height, scale: scale))
    return try read(output, device: device)
  }

  private func read(_ output: ClockOverlayTexture, device: MTLDevice) throws -> Image {
    let width = output.colorTexture.width
    let height = output.colorTexture.height
    let colorBuffer = try #require(
      device.makeBuffer(length: width * height * 2, options: .storageModeShared))
    let alphaBuffer = try #require(
      device.makeBuffer(length: width * height, options: .storageModeShared))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let blit = try #require(commands.makeBlitCommandEncoder())
    blit.copy(
      from: output.colorTexture, sourceSlice: 0, sourceLevel: 0,
      sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
      to: colorBuffer, destinationOffset: 0, destinationBytesPerRow: width * 2,
      destinationBytesPerImage: width * height * 2)
    blit.copy(
      from: try #require(output.alphaTexture), sourceSlice: 0, sourceLevel: 0,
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
      [Self.box(0, 0, 8, 8, fill: Self.red)], canvasColor: "rgb(0, 0, 255)", width: 16,
      height: 16, scale: 2)
    #expect(image.width == 32)
    #expect(image.height == 32)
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
    text.border = LDTX_WEB_WIDGET_NO_STRING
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
    #expect(inside > 40)
    #expect(outside == 0)
  }

  @Test("LUB-1072: Web Widget output textures are reused only when unreferenced")
  func outputTexturesAreReusedOnlyWhenUnreferenced() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 4, 4, fill: Self.red)], strings: Self.strings)
    var held: [ClockOverlayTexture] = []
    for _ in 0..<MetalWebWidgetRenderer.outputPoolSize {
      held.append(try #require(try renderer.render(list, width: 8, height: 8, scale: 1)))
    }
    #expect(Set(held.map { ObjectIdentifier($0) }).count == MetalWebWidgetRenderer.outputPoolSize)
    #expect(try renderer.render(list, width: 8, height: 8, scale: 1) == nil)
    let released = ObjectIdentifier(held.removeFirst())
    let reused = try #require(try renderer.render(list, width: 8, height: 8, scale: 1))
    #expect(ObjectIdentifier(reused) == released)
  }

  @Test("LUB-1072: Web Widget text raster scale is a power of two")
  func textRasterScaleIsPowerOfTwo() {
    #expect(WebWidgetTextRasterizer.scaleExponent(m: (1, 0, 0, 1), targetScale: 1) == 0)
    #expect(WebWidgetTextRasterizer.scaleExponent(m: (1.5, 0, 0, 1.5), targetScale: 1) == 1)
    #expect(WebWidgetTextRasterizer.scaleExponent(m: (0.3, 0, 0, 0.3), targetScale: 1) == -1)
    #expect(WebWidgetTextRasterizer.scaleExponent(m: (100, 0, 0, 100), targetScale: 1) == 3)
    #expect(
      WebWidgetTextRasterizer.families("'Open Sans', \"A B\" , serif") == [
        "Open Sans", "A B", "serif",
      ])
    #expect(WebWidgetTextRasterizer.cssWeight(400) == 0)
    #expect(WebWidgetTextRasterizer.cssWeight(700) == 0.4)
    #expect(abs(WebWidgetTextRasterizer.cssWeight(650) - 0.35) < 1e-6)
  }
}
