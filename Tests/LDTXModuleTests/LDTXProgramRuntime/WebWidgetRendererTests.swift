// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import CoreText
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
    item.sideColors = (
      LDTX_WEB_WIDGET_NO_STRING, LDTX_WEB_WIDGET_NO_STRING, LDTX_WEB_WIDGET_NO_STRING
    )
    if let clip {
      item.hasClip = 1
      item.clip = clip
    }
    return item
  }

  private static let strings = [
    "rgb(255, 0, 0)", "rgb(0, 0, 255)", "rgb(0, 255, 0)", "rgb(255, 255, 255)", "Hello",
    "\"No Such Family\", Helvetica, sans-serif", "Chalkduster", "rgb(20, 40, 120)",
    "rgb(255, 220, 0)", "rgba(220, 20, 60, 0.6)", "rgba(255, 220, 0, 0.7)",
    "rgba(0, 160, 0, 0.5)", "rgb(0, 0, 255) 0;rgb(255, 220, 0) 1",
    "rgba(220, 20, 60, 0.8) 0;rgba(0, 0, 255, 0.2) 1", "rgba(0, 0, 0, 0.5)",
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

  @Test("LUB-1072: Web Widget strokes a stroked text line's glyphs")
  func strokedTextIsStroked() throws {
    var text = LDTXWebWidgetItem()
    text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    text.m = Self.identity
    (text.x, text.y, text.w, text.h) = (8, 8, 48, 48)
    text.opacity = 1
    text.fontSize = 40
    text.fontWeight = 700
    text.fill = Self.white
    text.source = 4
    text.fontFamily = 5
    text.border = LDTX_WEB_WIDGET_NO_STRING
    text.glyphStart = 0
    text.glyphCount = 1
    text.typeset = 1
    var glyph = LDTXWebWidgetGlyph()
    glyph.x = 8
    glyph.length = 1
    func ink(_ item: LDTXWebWidgetItem) throws -> (count: Int, opaque: Int) {
      let image = try render([item], glyphs: [glyph])
      var count = 0
      var opaque = 0
      for y in 0..<64 {
        for x in 0..<64 {
          let alpha = image.pixel(x, y).alpha
          if alpha > 0.1 { count += 1 }
          if alpha > 0.9 { opaque += 1 }
        }
      }
      return (count, opaque)
    }
    // A stroke 4 pixels wide reaches 2 pixels past the outline of the "H" filled solid, and
    // more of its ink is partial than the fill's (H153).
    var stroked = text
    stroked.shadow.1 = 4
    let filled = try ink(text)
    let outline = try ink(stroked)
    #expect(outline.count > filled.count)
    #expect(outline.opaque < filled.opaque + outline.count - filled.count)
    var unsmoothed = text
    unsmoothed.unsmoothed = 1
    #expect(try ink(unsmoothed).count > 0)
  }

  @Test("LUB-1072: Web Widget blurs a text shadow's glyphs and draws them only under a translation")
  func textShadowsAreBlurred() throws {
    func line(blur: Float, rotated: Bool = false) -> LDTXWebWidgetItem {
      var text = LDTXWebWidgetItem()
      text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      text.m = rotated ? (0.8, 0.6, -0.6, 0.8, 0, 0) : Self.identity
      (text.x, text.y, text.w, text.h) = (8, 16, 56, 32)
      text.opacity = 1
      text.fontSize = 24
      text.fontWeight = 700
      text.fill = Self.white
      text.source = 4
      text.fontFamily = 5
      text.border = LDTX_WEB_WIDGET_NO_STRING
      text.glyphStart = 0
      text.glyphCount = 5
      text.shadow.0 = blur
      return text
    }
    let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = 8 + Float(index) * 11
      glyph.length = 1
      return glyph
    }
    func measure(_ item: LDTXWebWidgetItem) throws -> (soft: Int, drawn: Int) {
      let image = try render([item], glyphs: glyphs, width: 80, height: 64)
      var soft = 0
      var drawn = 0
      for y in 0..<image.height {
        for x in 0..<image.width {
          let alpha = image.pixel(x, y).alpha
          if alpha > 0.01 { drawn += 1 }
          if alpha > 0.05, alpha < 0.95 { soft += 1 }
        }
      }
      return (soft, drawn)
    }
    let sharp = try measure(line(blur: 0))
    let blurred = try measure(line(blur: 3))
    // Blurred, the glyphs spread past their ink and are soft nearly everywhere.
    #expect(blurred.drawn > sharp.drawn * 3 / 2)
    #expect(blurred.soft > sharp.soft * 2)
    #expect(try measure(line(blur: 3, rotated: true)).drawn == 0)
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
    line.border = LDTX_WEB_WIDGET_NO_STRING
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
    #expect(ink(0..<32) > 40)
    #expect(ink(0..<32) == ink(32..<64))
  }

  @Test("LUB-1072: Web Widget lines drawn from cached glyph rasters match drawing every glyph")
  func glyphRastersMatchDrawingEveryGlyph() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let strings = [
      "rgb(0, 0, 0)", "rgba(220, 20, 60, 0.6)", "system-ui", "\"Hiragino Sans\"", "Chalkduster",
      "Times", "Illuminate 123 文字", "東京都の天気は晴れ", "The quick brown fox",
    ]
    func bytes(_ texture: MTLTexture?) throws -> [UInt8] {
      guard let texture else { return [] }
      let shared = try #require(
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
      let commands = try #require(device.makeCommandQueue()?.makeCommandBuffer())
      let blit = try #require(commands.makeBlitCommandEncoder())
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
        item.fill = font.fill
        item.fontFamily = font.family
        item.source = font.source
        item.border = LDTX_WEB_WIDGET_NO_STRING
        let units = strings[Int(font.source)].utf16.count
        item.glyphCount = UInt32(units)
        let glyphs = (0..<units).map { _ -> LDTXWebWidgetGlyph in
          var glyph = LDTXWebWidgetGlyph()
          glyph.length = 1
          return glyph
        }
        let list = WebWidgetDisplayList(items: [], glyphs: glyphs, strings: strings)
        let plain = WebWidgetTextRasterizer(device: device, cachesGlyphs: false)
        let expected = try #require(plain.line(for: item, in: list, targetScale: 2))
        let actual = try #require(cached.line(for: item, in: list, targetScale: 2))
        #expect(actual.rect == expected.rect, "\(font) phase \(phase)")
        #expect(try bytes(actual.coverage) == bytes(expected.coverage), "\(font) phase \(phase)")
      }
    }
    // Fifty lines of 7 to 19 glyphs, four impressions for bold: phases share glyph rasters.
    #expect(try #require(cached.glyphRasters).count < 200)
  }

  @Test("LUB-1072: Web Widget lines drawn from the glyph atlas match lines drawn from textures")
  func glyphAtlasMatchesLineTextures() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let strings = [
      "rgb(0, 0, 0)", "rgb(255, 255, 255)", "rgba(220, 20, 60, 0.6)", "system-ui",
      "\"Hiragino Sans\"", "Chalkduster", "Times", "Illuminate 123 文字", "東京都の天気は晴れ",
      "AVAWAY ffi fl Tj", "Hi 😀 ok", "rgb(40, 90, 200)",
    ]
    func canvas(_ renderer: MetalWebWidgetRenderer) throws -> [UInt8] {
      let canvas = try #require(renderer.canvas)
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
      descriptor.storageMode = .shared
      let shared = try #require(device.makeTexture(descriptor: descriptor))
      let commands = try #require(device.makeCommandQueue()?.makeCommandBuffer())
      let blit = try #require(commands.makeBlitCommandEncoder())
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
    // impressions of every glyph. The emoji lines draw their emoji from the color atlas.
    let lines: [(UInt32, Float, UInt16, UInt8, UInt32, UInt32, Float)] = [
      (3, 18, 400, 0, 0, 7, 1), (4, 24, 400, 1, 2, 8, 1), (5, 18, 700, 0, 1, 9, 1),
      (5, 32, 700, 1, 2, 9, 0.5), (6, 12, 400, 0, 1, 10, 1), (3, 14, 400, 0, 0, 10, 1),
    ]
    func item(_ line: (UInt32, Float, UInt16, UInt8, UInt32, UInt32, Float), index: Int)
      -> LDTXWebWidgetItem
    {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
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
      item.fill = line.4
      item.fontFamily = line.0
      item.source = line.5
      item.border = LDTX_WEB_WIDGET_NO_STRING
      item.glyphCount = UInt32(strings[Int(line.5)].utf16.count)
      return item
    }
    for scale in [1, 2] as [Float] {
      let atlas = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
      let textures = try MetalWebWidgetRenderer(
        device: device, usesGlyphAtlas: false, keepsCanvas: true)
      for frame in 0..<4 {
        var glyphs: [LDTXWebWidgetGlyph] = []
        var items = [Self.box(0, 0, 320, 240, fill: 11)]
        for (index, line) in lines.enumerated() {
          let units = strings[Int(line.5)].utf16.count
          var item = item(line, index: index)
          // Offsets on the 1/64 target pixel grid, where a line texture lands on whole pixels.
          item.m = (
            1, 0, 0, 1, Float((frame * 23 + index * 7) % 64) / 64 / scale + Float(frame),
            Float((frame * 11 + index * 5) % 64) / 64 / scale
          )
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
        #expect(
          differing.isEmpty,
          "scale \(scale) frame \(frame): \(differing.count) bytes differ, first at x \(differing.first.map { $0 / 4 % width } ?? 0) y \(differing.first.map { $0 / 4 / width } ?? 0) channel \(differing.first.map { $0 % 4 } ?? 0): \(differing.first.map { drawn[$0] } ?? 0) from the atlas, \(differing.first.map { expected[$0] } ?? 0) from textures"
        )
      }
      #expect(try #require(atlas.text.atlas).count > 0)
      #expect(atlas.text.colorAtlas?.texture != nil)
    }
  }

  @Test("LUB-1072: Web Widget text cache evicts the least recently used line")
  func textCacheEvictsLeastRecentlyUsed() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    // One letter in four colors, which rasterize to the same size.
    let strings = [
      "A", "Helvetica", "rgb(255, 255, 255)", "rgb(254, 255, 255)", "rgb(253, 255, 255)",
      "rgb(252, 255, 255)",
    ]
    func line(_ fill: UInt32) -> LDTXWebWidgetItem {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      item.m = Self.identity
      item.w = 60
      item.h = 20
      item.opacity = 1
      item.fontSize = 16
      item.fontWeight = 400
      item.typeset = 1
      item.fill = fill
      item.fontFamily = 1
      item.source = 0
      item.border = LDTX_WEB_WIDGET_NO_STRING
      item.glyphCount = 1
      return item
    }
    var glyph = LDTXWebWidgetGlyph()
    glyph.length = 1
    let list = WebWidgetDisplayList(
      items: [], glyphs: [glyph], strings: strings)
    let probe = WebWidgetTextRasterizer(device: device, usesAtlas: false)
    _ = probe.line(for: line(2), in: list, targetScale: 1)
    let lineBytes = probe.cachedByteCount
    #expect(lineBytes > 0)
    // Room for three of the four lines.
    let text = WebWidgetTextRasterizer(device: device, byteLimit: lineBytes * 3, usesAtlas: false)
    func texture(_ fill: UInt32) throws -> MTLTexture {
      let line = try #require(text.line(for: line(fill), in: list, targetScale: 1))
      return try #require(line.coverage)
    }
    let a = try texture(2)
    let b = try texture(3)
    _ = try texture(4)
    // Using A again leaves B the least recently used, so D evicts B.
    #expect(try texture(2) === a)
    _ = try texture(5)
    #expect(text.cachedLineCount == 3)
    #expect(text.cachedByteCount <= lineBytes * 3)
    #expect(try texture(2) === a)
    #expect(try texture(3) !== b)
  }

  @Test("LUB-1072: Web Widget crops a line's color layer to its color glyphs")
  func colorLayerIsCropped() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let strings = ["rgb(0, 0, 0)", "system-ui", "Hello world 😀 again"]
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    // Scaled, so the line is drawn into its own texture.
    item.m = (1.3, 0, 0, 1.3, 0, 0)
    item.x = 5
    item.y = 7
    item.w = 300
    item.h = 18
    item.opacity = 1
    item.fontSize = 14
    item.fontWeight = 400
    item.typeset = 1
    item.fill = 0
    item.fontFamily = 1
    item.source = 2
    item.border = LDTX_WEB_WIDGET_NO_STRING
    item.glyphCount = UInt32(strings[2].utf16.count)
    var glyph = LDTXWebWidgetGlyph()
    glyph.length = 1
    let list = WebWidgetDisplayList(
      items: [], glyphs: Array(repeating: glyph, count: Int(item.glyphCount)), strings: strings)
    let text = WebWidgetTextRasterizer(device: device)
    let line = try #require(text.line(for: item, in: list, targetScale: 2))
    let coverage = try #require(line.coverage)
    let color = try #require(line.color)
    // The emoji and a transparent pixel around it, within the line's rectangle.
    #expect(color.width < coverage.width / 4)
    let rect = line.rect
    let colorRect = line.colorRect
    #expect(colorRect.x > rect.x + 40 && colorRect.x + colorRect.z <= rect.x + rect.z)
    #expect(colorRect.y >= rect.y && colorRect.y + colorRect.w <= rect.y + rect.w)
    #expect(line.byteCount < coverage.width * coverage.height * 2)
  }

  @Test("LUB-1072: Web Widget draws text in boxes wider than a texture can be")
  func wideBoxesAreDrawn() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let strings = ["rgb(0, 0, 0)", "system-ui", "LIVE 12:34 😀"]
    // At 2x: a 2500px box drawn pixel for pixel through the atlas, and a 1280px box scaled by
    // 1.3, 3328 target pixels wide, drawn into its own texture.
    for (width, scale) in [(Float(2500), Float(1)), (1280, 1.3)] {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      item.m = (scale, 0, 0, scale, 0, 0)
      item.x = 600
      item.w = width
      item.h = 30
      item.opacity = 1
      item.fontSize = 24
      item.fontWeight = 400
      item.typeset = 1
      item.fill = 0
      item.fontFamily = 1
      item.source = 2
      item.border = LDTX_WEB_WIDGET_NO_STRING
      item.glyphCount = UInt32(strings[2].utf16.count)
      var glyph = LDTXWebWidgetGlyph()
      glyph.length = 1
      let list = WebWidgetDisplayList(
        items: [], glyphs: Array(repeating: glyph, count: Int(item.glyphCount)),
        strings: strings)
      let text = WebWidgetTextRasterizer(device: device)
      let line = try #require(text.line(for: item, in: list, targetScale: 2), "\(width)")
      if scale == 1 {
        #expect(!line.glyphs.isEmpty)
      } else {
        let coverage = try #require(line.coverage)
        #expect(coverage.width < 1_024)
        // The text starts at the box's left edge, scaled: the line is rasterized under its
        // transform, in canvas pixels (H71).
        #expect(line.untransformed)
        let left = item.x * scale
        #expect(line.coverageRect.x >= left - 24 && line.coverageRect.x < left + 4)
      }
    }
  }

  @Test("LUB-1072: Web Widget draws text too wide for a texture at a lower raster scale")
  func tooWideTextIsDrawnSofter() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    // Rotated by 2 degrees at 2x. About 3600px of text takes a 2x texture over 7000 pixels wide,
    // which fits; about 14000px would take one over 28000, so it is drawn at 1x.
    for (repeats, rasterScale) in [(10, Float(2)), (40, 1)] {
      let ticker = String(repeating: "Markets rally as stocks climb. ", count: repeats)
      let strings = ["rgb(0, 0, 0)", "system-ui", ticker]
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      let angle = Float.pi / 90
      item.m = (cos(angle), sin(angle), -sin(angle), cos(angle), 0, 0)
      item.w = 16_000
      item.h = 30
      item.opacity = 1
      item.fontSize = 24
      item.fontWeight = 400
      item.typeset = 1
      item.fill = 0
      item.fontFamily = 1
      item.source = 2
      item.border = LDTX_WEB_WIDGET_NO_STRING
      item.glyphCount = UInt32(ticker.utf16.count)
      var glyph = LDTXWebWidgetGlyph()
      glyph.length = 1
      let list = WebWidgetDisplayList(
        items: [], glyphs: Array(repeating: glyph, count: Int(item.glyphCount)),
        strings: strings)
      let text = WebWidgetTextRasterizer(device: device)
      let line = try #require(text.line(for: item, in: list, targetScale: 2), "\(repeats)")
      let coverage = try #require(line.coverage)
      #expect(coverage.width <= WebWidgetTextRasterizer.maximumDimension)
      #expect(coverage.width > 4_096)
      #expect(abs(Float(coverage.width) / line.coverageRect.z - rasterScale) < 1e-3, "\(repeats)")
      // Drawn again, from the cache.
      let again = try #require(text.line(for: item, in: list, targetScale: 2))
      #expect(again.coverage === coverage)
      #expect(text.cachedLineCount == 1)
    }
  }

  @Test("LUB-1072: Web Widget composites text over the canvas in Core Graphics' 8-bit steps")
  func textCompositesAsCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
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
      text.fill = fill
      text.source = 4
      text.fontFamily = family
      text.border = LDTX_WEB_WIDGET_NO_STRING
      text.glyphStart = 0
      text.glyphCount = 5
      let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
        var glyph = LDTXWebWidgetGlyph()
        glyph.x = 4 + Float(index) * 11
        glyph.length = 1
        return glyph
      }
      let list = WebWidgetDisplayList(
        items: [Self.box(0, 0, 64, 40, fill: 7), text], glyphs: glyphs, strings: Self.strings)
      _ = try #require(try renderer.render(list, width: 64, height: 40, scale: 2))
      let canvas = try readCanvas(try #require(renderer.canvas), device: device)

      // The same line's coverage composited over the box on the CPU.
      let line = try #require(renderer.text.line(for: text, in: list, targetScale: 2))
      let coverage = try #require(line.coverage)
      let slices = (0..<coverage.arrayLength).map { slice in
        var bytes = [UInt8](repeating: 0, count: coverage.width * coverage.height)
        coverage.getBytes(
          &bytes, bytesPerRow: coverage.width, bytesPerImage: coverage.width * coverage.height,
          from: MTLRegionMake2D(0, 0, coverage.width, coverage.height), mipmapLevel: 0,
          slice: slice)
        return bytes
      }
      let color = renderer.color(Self.strings[Int(fill)])
      let source = [color.red, color.green, color.blue].map {
        Int(($0 / color.alpha * 255).rounded())
      }
      let alpha = Int((color.alpha * 255).rounded(.toNearestOrAwayFromZero))
      if fill == 10 { #expect(alpha == 179) }
      let originX = Int((line.coverageRect.x * 2).rounded())
      let originY = Int((line.coverageRect.y * 2).rounded())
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
      #expect(drawn > 100)
      // Synthetic bold draws four impressions over the middle of its strokes, and neighboring
      // glyphs overlap at their antialiased edges.
      #expect(coverage.arrayLength >= (weight == 700 ? 4 : 2))
      #expect(canvas == expected, "\(Self.strings[Int(family)])")
    }
  }

  /// The premultiplied RGBA8 pixels of a private canvas texture.
  private func readCanvas(_ canvas: MTLTexture, device: MTLDevice) throws -> [UInt8] {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
    descriptor.storageMode = .shared
    let shared = try #require(device.makeTexture(descriptor: descriptor))
    let queue = try #require(device.makeCommandQueue())
    let commands = try #require(queue.makeCommandBuffer())
    let blit = try #require(commands.makeBlitCommandEncoder())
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
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    // Each frame draws another list, as an unchanged one returns the last output.
    func list(_ frame: Int) -> WebWidgetDisplayList {
      WebWidgetDisplayList(
        items: [Self.box(Float(frame), 0, 4, 4, fill: Self.red)], strings: Self.strings)
    }
    var held: [ClockOverlayTexture] = []
    for frame in 0..<MetalWebWidgetRenderer.outputPoolSize {
      held.append(try #require(try renderer.render(list(frame), width: 8, height: 8, scale: 1)))
    }
    #expect(Set(held.map { ObjectIdentifier($0) }).count == MetalWebWidgetRenderer.outputPoolSize)
    #expect(try renderer.render(list(3), width: 8, height: 8, scale: 1) == nil)
    let released = ObjectIdentifier(held.removeFirst())
    let reused = try #require(try renderer.render(list(4), width: 8, height: 8, scale: 1))
    #expect(ObjectIdentifier(reused) == released)
  }

  @Test("LUB-1072: Web Widget returns the last output for an unchanged list")
  func unchangedListsReturnTheLastOutput() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    func list(_ x: Float) -> WebWidgetDisplayList {
      WebWidgetDisplayList(items: [Self.box(x, 0, 4, 4, fill: Self.red)], strings: Self.strings)
    }
    let first = try #require(try renderer.render(list(0), width: 8, height: 8, scale: 1))
    let same = try #require(try renderer.render(list(0), width: 8, height: 8, scale: 1))
    #expect(same === first)
    let resized = try #require(try renderer.render(list(0), width: 8, height: 8, scale: 2))
    #expect(resized !== first)
    let moved = try #require(try renderer.render(list(1), width: 8, height: 8, scale: 2))
    #expect(moved !== resized)
    #expect(try read(moved, device: device).pixel(0, 0).alpha == 0)

    // A frame with an image still loading is drawn again, as the image may have loaded since.
    var noFetches = WebWidgetImageCache.Limits()
    noFetches.maximumConcurrentFetches = 0
    let unloaded = try MetalWebWidgetRenderer(device: device, imageLimits: noFetches)
    let source = "data:image/png;base64,"
    let image = WebWidgetDisplayList(
      items: [Self.image(0, 0, 4, 4, source: UInt32(Self.strings.count))],
      strings: Self.strings + [source])
    let pending = try #require(try unloaded.render(image, width: 8, height: 8, scale: 1))
    let again = try #require(try unloaded.render(image, width: 8, height: 8, scale: 1))
    #expect(again !== pending)
  }

  @Test("LUB-1072: Web Widget draws only what changed and matches drawing everything")
  func damagedFramesMatchFullFrames() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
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
      item.fill = 0
      item.fontFamily = 1
      item.source = source
      item.border = LDTX_WEB_WIDGET_NO_STRING
      return (item, strings[Int(source)].utf16.count)
    }
    // A clock that ticks, a box that moves, and lines that stay, some under the moving box.
    func list(_ frame: Int, extraLine: Bool = false) -> WebWidgetDisplayList {
      var strings = ["rgb(0, 0, 0)", "system-ui", "rgb(250, 250, 250)", "rgba(40, 90, 200, 0.5)"]
      strings.append("12:00:0\(frame % 10)")
      for index in 0..<8 { strings.append("Chat line \(index): the quick brown fox") }
      var items = [Self.box(0, 0, 320, 240, fill: 2)]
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
      items.append(Self.box(20 + Float(frame) * 3, 60, 30, 20, fill: 3, radius: 6))
      return WebWidgetDisplayList(items: items, glyphs: glyphs, strings: strings)
    }
    // Each frame reuses an output that holds an older frame: the last one, or the one three
    // frames before while the caller holds the last two outputs, as a compositor and a snapshot
    // may. The part drawn spans every change since.
    for (scale, holds) in [(1, 0), (2, 0), (1, 2)] as [(Float, Int)] {
      let damaged = try MetalWebWidgetRenderer(device: device)
      let full = try MetalWebWidgetRenderer(device: device, rendersDamage: false)
      var held: [ClockOverlayTexture] = []
      for frame in 0..<8 {
        let next = list(frame, extraLine: frame == 5)
        let output = try #require(try damaged.render(next, width: 320, height: 240, scale: scale))
        let drawn = try read(output, device: device)
        held.append(output)
        if held.count > holds { held.removeFirst() }
        let expected = try read(
          try #require(try full.render(next, width: 320, height: 240, scale: scale)),
          device: device)
        // Frames whose output holds no frame yet, or a frame with another line count, are drawn
        // in full.
        let whole = holds == 0 ? [0, 5, 6] : [0, 1, 2, 5]
        #expect(
          (damaged.lastDamage == nil) == whole.contains(frame), "holds \(holds) frame \(frame)")
        #expect(drawn.color == expected.color, "scale \(scale) frame \(frame) color")
        #expect(drawn.alpha == expected.alpha, "scale \(scale) frame \(frame) alpha")
      }
    }
  }

  /// A `data:` URL of a PNG filled with one opaque sRGB color.
  private static func pngDataURL(
    width: Int, height: Int, red: CGFloat, green: CGFloat, blue: CGFloat
  ) throws -> String {
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return "data:image/png;base64," + (data as Data).base64EncodedString()
  }

  private static func image(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float, source: UInt32, radius: Float = 0,
    opacity: Float = 1, m: (Float, Float, Float, Float, Float, Float) = identity
  ) -> LDTXWebWidgetItem {
    var item = box(
      x, y, w, h, fill: LDTX_WEB_WIDGET_NO_STRING, radius: radius, opacity: opacity, m: m)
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
    #expect(renderer.images.texture(for: source) != nil)
  }

  @Test("LUB-1072: Web Widget moves translated text by whole target pixels vertically")
  func textTranslationsSnapVertically() {
    // WebKit keeps a translated line's horizontal fraction as a subpixel phase but lands its
    // baseline on whole device pixels, so the vertical translation is rounded.
    var text = LDTXWebWidgetItem()
    text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    text.m = (1, 0, 0, 1, 10.25, 0.3)
    var rotated = text
    rotated.m = (0.8, 0.6, -0.6, 0.8, 10.25, 0.3)
    let box = Self.box(0, 0, 10, 10, fill: Self.white, m: (1, 0, 0, 1, 10.25, 0.3))
    let snapped = MetalWebWidgetRenderer.snappingTextTranslations(
      of: WebWidgetDisplayList(items: [text, rotated, box], strings: Self.strings), scale: 2)
    #expect(snapped.items[0].m.4 == 10.25)
    #expect(snapped.items[0].m.5 == 0.5)
    #expect(snapped.items[1].m.5 == 0.3)
    #expect(snapped.items[2].m.5 == 0.3)
  }

  @Test("LUB-1072: Web Widget rasterizes text under a scale or rotation under its transform")
  func scaledAndRotatedTextIsRasterizedUnderItsTransform() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let rasterizer = WebWidgetTextRasterizer(device: device, usesAtlas: false)
    var text = LDTXWebWidgetItem()
    text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    text.x = 4
    text.y = 16
    text.w = 56
    text.h = 32
    text.opacity = 1
    text.fontSize = 24
    text.fontWeight = 400
    text.fill = Self.white
    text.source = 4
    text.fontFamily = 5
    text.border = LDTX_WEB_WIDGET_NO_STRING
    text.glyphStart = 0
    text.glyphCount = 5
    let glyphs = (0..<5).map { index -> LDTXWebWidgetGlyph in
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = 4 + Float(index) * 11
      glyph.length = 1
      return glyph
    }
    let angle: Float = 30 * .pi / 180
    for m in [
      (Float(1.13), Float(0), Float(0), Float(0.87), Float(3.3), Float(2.1)),
      (cos(angle), sin(angle), -sin(angle), cos(angle), 40.3, -10.2),
    ] {
      text.m = m
      let list = WebWidgetDisplayList(items: [text], glyphs: glyphs, strings: Self.strings)
      let line = try #require(rasterizer.line(for: text, in: list, targetScale: 2))
      // The texture is in canvas pixels, on whole target pixels, and holds the item's box.
      #expect(line.untransformed)
      #expect(line.coverage != nil)
      let rect = line.rect
      #expect((rect.x * 2).rounded() == rect.x * 2 && (rect.y * 2).rounded() == rect.y * 2)
      for (u, v) in [(Float(0), Float(0)), (1, 0), (0, 1), (1, 1)] {
        let px = text.x + u * text.w
        let py = text.y + v * text.h
        let x = m.0 * px + m.2 * py + m.4
        let y = m.1 * px + m.3 * py + m.5
        #expect(x >= rect.x && x <= rect.x + rect.z && y >= rect.y && y <= rect.y + rect.w)
      }
    }
    // A translation alone keeps the line in the item's pixels, at its phase.
    text.m = (1, 0, 0, 1, 10.25, 0.3)
    let list = WebWidgetDisplayList(items: [text], glyphs: glyphs, strings: Self.strings)
    let line = try #require(rasterizer.line(for: text, in: list, targetScale: 2))
    #expect(!line.untransformed)
  }

  @Test("LUB-1072: Web Widget snaps square boxes without a transform to whole pixels")
  func squareBoxesSnapToPixels() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // At 2x the box spans 40.5 to 121.5 and 21.5 to 82, and its border 3 pixels; WebKit
    // rounds each edge to 41, 122, 22 and 82. A translated copy below is rounded the same way
    // before its translation (H58).
    let list = WebWidgetDisplayList(
      items: [
        Self.box(20.25, 10.75, 40.5, 30.25, fill: Self.red, border: Self.blue, borderWidth: 1.5),
        Self.box(20.25, 10.75, 40.5, 30.25, fill: Self.red, m: (1, 0, 0, 1, 0, 40)),
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 80, height: 100, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
      Array(canvas[(y * 160 + x) * 4..<(y * 160 + x) * 4 + 4])
    }
    let red: [UInt8] = [255, 0, 0, 255]
    let blue: [UInt8] = [0, 0, 255, 255]
    let clear: [UInt8] = [0, 0, 0, 0]
    // Outside every edge and diagonally outside every corner.
    for (x, y) in [
      (40, 50), (122, 50), (80, 21), (80, 82), (40, 21), (122, 21), (40, 82), (122, 82),
    ] {
      #expect(pixel(x, y) == clear, "(\(x), \(y))")
    }
    // The border's first and last pixels, and the fill inside it.
    for (x, y) in [
      (41, 50), (43, 50), (121, 50), (119, 50), (80, 22), (80, 81), (41, 22), (121, 81),
    ] {
      #expect(pixel(x, y) == blue, "(\(x), \(y))")
    }
    for (x, y) in [(44, 50), (118, 50), (80, 25), (80, 78), (44, 25)] {
      #expect(pixel(x, y) == red, "(\(x), \(y))")
    }
    // The translated box's left edge lies between pixels 40 and 41, as the box's does.
    #expect(pixel(40, 130) == clear)
    #expect(pixel(41, 130) == red)
  }

  @Test("LUB-1072: Web Widget fills rounded boxes with Core Graphics coverage as WebKit does")
  func roundedBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Two boxes share a radius and a mask; a pill clamps its radius to half its height; a box
    // on half pixels snaps to whole ones first. Each is filled as WebKit fills it: Core Graphics
    // fills the snapped rounded rectangle in a context scaled to target pixels.
    let boxes: [(Float, Float, Float, Float, Float)] = [
      (4, 4, 40, 30, 8), (50, 4, 70, 40, 8), (4, 50, 80, 16, 999), (90.25, 50.75, 30.5, 25.25, 6.5),
    ]
    let list = WebWidgetDisplayList(
      items: boxes.map { Self.box($0.0, $0.1, $0.2, $0.3, fill: Self.red, radius: $0.4) },
      strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    #expect(renderer.cornerMasks.count == 3)
    let width = 256
    let height = 160
    var expected = [UInt8](repeating: 0, count: width * height)
    expected.withUnsafeMutableBytes { buffer in
      let context = CGContext(
        data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)!
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 2, y: -2)
      for (x, y, w, h, radius) in boxes {
        let left = (CGFloat(x) * 2).rounded() / 2
        let top = (CGFloat(y) * 2).rounded() / 2
        let rect = CGRect(
          x: left, y: top, width: (CGFloat(x + w) * 2).rounded() / 2 - left,
          height: (CGFloat(y + h) * 2).rounded() / 2 - top)
        // WebKit scales the radii by how much snapping resized the box (H52).
        let corner = min(CGFloat(radius), CGFloat(w) / 2, CGFloat(h) / 2)
        context.addPath(
          CGPath(
            roundedRect: rect, cornerWidth: corner * rect.width / CGFloat(w),
            cornerHeight: corner * rect.height / CGFloat(h), transform: nil))
        // Each box is its own fill, as in WebKit; one path of all of them can rasterize a
        // level differently.
        context.fillPath()
      }
    }
    var mismatches = 0
    for index in 0..<width * height where canvas[index * 4 + 3] != expected[index] {
      mismatches += 1
    }
    #expect(mismatches == 0)
    #expect(canvas[(30 * width + 40) * 4 + 3] == 255)
  }

  @Test("LUB-1072: Web Widget fills opaque rounded borders with Core Graphics as WebKit does")
  func roundedBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    let none = LDTX_WEB_WIDGET_NO_STRING
    // A border wider than its radius, a thin one on a fractional box, and one over a background,
    // which WebKit shrinks by a target pixel under an opaque border. They lie on a white page, and
    // the background's color has no component at either end, so that an edge composited in
    // anything but Core Graphics' 8-bit steps would round differently.
    let boxes: [(Float, Float, Float, Float, Float, Float, UInt32)] = [
      (4, 4, 40, 30, 4, 6, none), (50.25, 4.75, 60.5, 30.25, 12.5, 1.5, none),
      (4, 40, 70, 30, 16, 2, 7),
    ]
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 128, 80, fill: Self.white)]
        + boxes.map {
          Self.box(
            $0.0, $0.1, $0.2, $0.3, fill: $0.6, border: Self.blue, radius: $0.4,
            borderWidth: $0.5)
        }, strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    // Radii that don't fit shrink by one factor, as in CSS.
    func roundedRect(_ rect: CGRect, _ radii: CGSize) -> CGPath {
      var factor: CGFloat = 1
      if radii.width > 0 { factor = min(factor, rect.width / 2 / radii.width) }
      if radii.height > 0 { factor = min(factor, rect.height / 2 / radii.height) }
      return CGPath(
        roundedRect: rect, cornerWidth: max(radii.width * factor, 0),
        cornerHeight: max(radii.height * factor, 0), transform: nil)
    }
    for (x, y, w, h, radius, border, fill) in boxes {
      let left = (CGFloat(x) * 2).rounded() / 2
      let top = (CGFloat(y) * 2).rounded() / 2
      let rect = CGRect(
        x: left, y: top, width: (CGFloat(x + w) * 2).rounded() / 2 - left,
        height: (CGFloat(y + h) * 2).rounded() / 2 - top)
      // WebKit scales the radii by how much snapping resized the box (H52).
      func stretch(_ radius: Float) -> CGSize {
        CGSize(
          width: CGFloat(radius) * rect.width / CGFloat(w),
          height: CGFloat(radius) * rect.height / CGFloat(h))
      }
      if fill == 7 {
        context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
        context.addPath(roundedRect(rect.insetBy(dx: 0.5, dy: 0.5), stretch(radius)))
        context.fillPath()
      }
      let inset = (CGFloat(border) * 2).rounded() / 2
      let outer = stretch(min(radius, w / 2, h / 2))
      context.addPath(roundedRect(rect, outer))
      // The inner radii are the outer radii less the border (H53).
      context.addPath(
        roundedRect(
          rect.insetBy(dx: inset, dy: inset),
          CGSize(width: max(outer.width - inset, 0), height: max(outer.height - inset, 0))))
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fillPath(using: .evenOdd)
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // Each fill is composited in Core Graphics' 8-bit steps (H51).
    #expect(largest == 0)
    #expect(renderer.cornerMasks.count == 6)
  }

  @Test("LUB-1072: Web Widget paints translucent rounded borders in a clipped layer as WebKit does")
  func translucentRoundedBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Over a background, WebKit paints the background and a translucent border into a
    // transparency layer clipped by the box's path; without one, it fills the ring alone.
    let boxes: [(Float, Float, Float, Float, Float, Float, UInt32)] = [
      (4, 4, 60, 30, 10, 2, 7), (70, 4, 50, 30, 10, 2, LDTX_WEB_WIDGET_NO_STRING),
      (4.25, 40.75, 100.5, 30.25, 999, 1.5, 10),
    ]
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 128, 80, fill: Self.white)]
        + boxes.map {
          Self.box(
            $0.0, $0.1, $0.2, $0.3, fill: $0.6, border: 9, radius: $0.4, borderWidth: $0.5)
        }, strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    let colors: [UInt32: CGColor] = [
      7: CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1),
      9: CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6),
      10: CGColor(srgbRed: 1, green: 220 / 255, blue: 0, alpha: 0.7),
    ]
    for (x, y, w, h, radius, border, fill) in boxes {
      let left = (CGFloat(x) * 2).rounded() / 2
      let top = (CGFloat(y) * 2).rounded() / 2
      let rect = CGRect(
        x: left, y: top, width: (CGFloat(x + w) * 2).rounded() / 2 - left,
        height: (CGFloat(y + h) * 2).rounded() / 2 - top)
      // Radii scaled by the snapped box (H52), and inner radii less the border (H53).
      let corner = CGFloat(min(radius, w / 2, h / 2))
      let outer = CGSize(
        width: corner * rect.width / CGFloat(w), height: corner * rect.height / CGFloat(h))
      let inset = (CGFloat(border) * 2).rounded() / 2
      let inner = CGSize(
        width: max(outer.width - inset, 0), height: max(outer.height - inset, 0))
      let outerPath = CGPath(
        roundedRect: rect, cornerWidth: outer.width, cornerHeight: outer.height, transform: nil)
      let ring = CGMutablePath()
      ring.addPath(outerPath)
      ring.addPath(
        CGPath(
          roundedRect: rect.insetBy(dx: inset, dy: inset), cornerWidth: inner.width,
          cornerHeight: inner.height, transform: nil))
      if let background = colors[fill] {
        context.saveGState()
        context.addPath(outerPath)
        context.clip()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(background)
        context.fill(rect)
        context.addPath(ring)
        context.setFillColor(colors[9]!)
        context.fillPath(using: .evenOdd)
        context.endTransparencyLayer()
        context.restoreGState()
      } else {
        context.addPath(ring)
        context.setFillColor(colors[9]!)
        context.fillPath(using: .evenOdd)
      }
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget composites boxes under opacity as Core Graphics layers")
  func boxesUnderOpacityMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit paints an element under opacity into a transparent layer and composites the layer
    // at that opacity, rounding in 8-bit steps.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let square = Self.box(4.25, 4.75, 50.5, 30.25, fill: 9, opacity: 0.7)
    let rounded = Self.box(
      60, 4, 60, 30, fill: 7, border: Self.blue, radius: 8, borderWidth: 2, opacity: 0.45)
    let list = WebWidgetDisplayList(items: [page, square, rounded], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    func layer(opacity: CGFloat, _ draw: () -> Void) {
      context.saveGState()
      context.setAlpha(opacity)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      draw()
      context.endTransparencyLayer()
      context.restoreGState()
    }
    // The square box snaps to 8.5, 9.5 through 109.5, 70 in target pixels, as 9, 10, 110, 70.
    layer(opacity: 0.7) {
      context.setFillColor(CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6))
      context.fill(CGRect(x: 4.5, y: 5, width: 50.5, height: 30))
    }
    // The rounded box's background shrinks by a target pixel under its opaque border (H50).
    layer(opacity: 0.45) {
      let rect = CGRect(x: 60, y: 4, width: 60, height: 30)
      context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
      context.addPath(
        CGPath(
          roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 8, cornerHeight: 8,
          transform: nil))
      context.fillPath()
      context.addPath(CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil))
      context.addPath(
        CGPath(
          roundedRect: rect.insetBy(dx: 2, dy: 2), cornerWidth: 6, cornerHeight: 6,
          transform: nil))
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fillPath(using: .evenOdd)
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  private static func group(count: UInt32, opacity: Float) -> LDTXWebWidgetItem {
    var item = box(0, 0, 0, 0, fill: LDTX_WEB_WIDGET_NO_STRING, opacity: opacity)
    item.kind = UInt8(LDTXWebWidgetItemKindGroup.rawValue)
    item.glyphCount = count
    return item
  }

  @Test("LUB-1072: Web Widget composites a group's items as one Core Graphics layer")
  func groupsMatchCoreGraphicsLayers() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit paints a translucent element's items into one transparent layer and composites
    // the layer at the element's opacity, so overlapping items don't show through each other.
    // An item under opacity of its own within the group is a layer within that layer (H109).
    let items = [
      Self.box(0, 0, 64, 48, fill: Self.white),
      Self.group(count: 3, opacity: 0.6),
      Self.box(4, 4, 30, 20, fill: Self.red),
      Self.box(14, 10, 30, 20, fill: Self.blue),
      Self.box(24, 16, 30, 20, fill: 11, opacity: 0.5),
      Self.box(40, 30, 20, 14, fill: Self.green),
    ]
    let list = WebWidgetDisplayList(items: items, strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 64, height: 48, scale: 1))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 64
    let height = 48
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    func fill(_ rect: CGRect, _ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat) {
      context.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha))
      context.fill(rect)
    }
    func layer(opacity: CGFloat, _ draw: () -> Void) {
      context.saveGState()
      context.setAlpha(opacity)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      draw()
      context.endTransparencyLayer()
      context.restoreGState()
    }
    fill(CGRect(x: 0, y: 0, width: 64, height: 48), 1, 1, 1, 1)
    layer(opacity: 0.6) {
      fill(CGRect(x: 4, y: 4, width: 30, height: 20), 1, 0, 0, 1)
      fill(CGRect(x: 14, y: 10, width: 30, height: 20), 0, 0, 1, 1)
      layer(opacity: 0.5) {
        fill(CGRect(x: 24, y: 16, width: 30, height: 20), 0, 160 / 255, 0, 0.5)
      }
    }
    fill(CGRect(x: 40, y: 30, width: 20, height: 14), 0, 1, 0, 1)
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget draws only what changed in a group and matches drawing everything")
  func damagedGroupsMatchFullGroups() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let damaged = try MetalWebWidgetRenderer(device: device)
    let full = try MetalWebWidgetRenderer(device: device, rendersDamage: false)
    // A box moves within a group, then the group fades, which draws the frame in full.
    for (frame, opacity) in [(0, 0.6), (1, 0.6), (2, 0.6), (2, 0.4)] as [(Int, Float)] {
      let items = [
        Self.box(0, 0, 64, 48, fill: Self.white),
        Self.group(count: 2, opacity: opacity),
        Self.box(4, 4, 30, 20, fill: Self.red),
        Self.box(10 + Float(frame) * 3, 10, 12, 12, fill: Self.blue),
        Self.box(40, 30, 20, 14, fill: Self.green),
      ]
      let list = WebWidgetDisplayList(items: items, strings: Self.strings)
      let drawn = try read(
        try #require(try damaged.render(list, width: 64, height: 48, scale: 1)), device: device)
      let expected = try read(
        try #require(try full.render(list, width: 64, height: 48, scale: 1)), device: device)
      #expect((damaged.lastDamage == nil) == (frame == 0 || opacity != 0.6))
      #expect(drawn.color == expected.color && drawn.alpha == expected.alpha)
    }
  }

  @Test("LUB-1072: Web Widget clips to rounded corners as Core Graphics does")
  func roundedClipsMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit clips an overflowing child to its parent's rounded padding box with Core Graphics,
    // whose coverage the clip masks are filled with: one radius, and a radius per corner (H110).
    let clips: [((Float, Float, Float, Float), (Float, Float, Float, Float))] = [
      ((4, 4, 50, 30), (8, 8, 8, 8)), ((70, 4, 50, 30), (10, 3, 14, 0)),
    ]
    var items = [Self.box(0, 0, 128, 40, fill: Self.white)]
    for (clip, radii) in clips {
      var item = Self.box(
        clip.0 - 3, clip.1 - 2, clip.2 + 10, clip.3 + 8, fill: Self.blue, clip: clip)
      item.clipRadii = radii
      items.append(item)
    }
    let list = WebWidgetDisplayList(items: items, strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 80
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 128, height: 40))
    for (clip, radii) in clips {
      context.saveGState()
      let rect = CGRect(
        x: CGFloat(clip.0), y: CGFloat(clip.1), width: CGFloat(clip.2), height: CGFloat(clip.3))
      if radii.0 == radii.1 && radii.1 == radii.2 && radii.2 == radii.3 {
        context.addPath(
          CGPath(
            roundedRect: rect, cornerWidth: CGFloat(radii.0), cornerHeight: CGFloat(radii.0),
            transform: nil))
      } else {
        context.addPath(
          WebWidgetCornerMasks.roundedRect(rect, radii: SIMD4(radii.0, radii.1, radii.2, radii.3)))
      }
      context.clip()
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fill(rect.insetBy(dx: -4, dy: -4))
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // The clip's coverage multiplies the fill's, as Core Graphics clips a fill (H111).
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget fills corners of different radii as Core Graphics does")
  func cornersOfDifferentRadiiMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit fills a box whose corners differ with its own Bézier corners (H112).
    var box = Self.box(4, 4, 60, 30, fill: Self.blue, radius: 12)
    box.radii = (0, 12, 4, 8)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 40, fill: Self.white), box], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let height = 80
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 72, height: 40))
    context.addPath(
      WebWidgetCornerMasks.roundedRect(
        CGRect(x: 4, y: 4, width: 60, height: 30), radii: SIMD4(0, 12, 4, 8)))
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fillPath()
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget repeats a tiled gradient's strip one CSS pixel deep")
  func tiledGradientsRepeatTheirStrip() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit paints a gradient under a border through a pattern whose tile along an axis is one
    // CSS pixel deep, so its rows repeat every two device pixels at scale 2 (H123).
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindGradient.rawValue)
    item.m = Self.identity
    item.x = 4
    item.y = 4
    item.w = 64
    item.h = 16
    item.opacity = 1
    item.source = 12
    item.gradient = (68, 12, 4, 12)
    item.tiled = 1
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 24, fill: Self.white), item], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 24, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let row = { (y: Int) in Array(canvas[(y * width + 8) * 4..<(y * width + 136) * 4]) }
    for y in 8..<38 { #expect(row(y) == row(y + 2)) }
    #expect(row(8) != row(9))
  }

  @Test("LUB-1072: Web Widget draws radial gradients as WebKit draws them with Core Graphics")
  func radialGradientsMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // An ellipse is a circle of its horizontal radius, scaled about its center (H124).
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindGradient.rawValue)
    item.m = Self.identity
    item.x = 4
    item.y = 4
    item.w = 64
    item.h = 32
    item.opacity = 1
    item.source = 12
    item.gradient = (24, 14, 40, 16)
    item.radial = 1
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 40, fill: Self.white), item], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let height = 80
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 72, height: 40))
    let gradient = try #require(
      CGGradient(
        colorsSpace: space,
        colors: [
          CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
          CGColor(srgbRed: 1, green: 220 / 255, blue: 0, alpha: 1),
        ] as CFArray, locations: [0, 1]))
    context.clip(to: CGRect(x: 4, y: 4, width: 64, height: 32))
    context.translateBy(x: 24, y: 14)
    context.scaleBy(x: 1, y: 16 / 40)
    context.translateBy(x: -24, y: -14)
    context.drawRadialGradient(
      gradient, startCenter: CGPoint(x: 24, y: 14), startRadius: 0,
      endCenter: CGPoint(x: 24, y: 14), endRadius: 40,
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget draws conic gradients as WebKit draws them with Core Graphics")
  func conicGradientsMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A quarter turn back about the center, drawn where it lies among the target's device pixels
    // (H125).
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindGradient.rawValue)
    item.m = Self.identity
    item.x = 4
    item.y = 4
    item.w = 64
    item.h = 32
    item.opacity = 1
    item.source = 12
    item.gradient = (24.03, 14.6, 0.5, 0)
    item.conic = 1
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 40, fill: Self.white), item], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let height = 80
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 144, height: 80))
    let gradient = try #require(
      CGGradient(
        colorsSpace: space,
        colors: [
          CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
          CGColor(srgbRed: 1, green: 220 / 255, blue: 0, alpha: 1),
        ] as CFArray, locations: [0, 1]))
    let center = CGPoint(x: 48.06, y: 29.2)
    context.clip(to: CGRect(x: 8, y: 8, width: 128, height: 64))
    context.translateBy(x: center.x, y: center.y)
    context.rotate(by: -.pi / 2)
    context.translateBy(x: -center.x, y: -center.y)
    CGContextDrawConicGradient(context, gradient, center, 0.5)
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget draws rotated gradients in the target's pixels")
  func rotatedGradientsMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Drawn through the item's map in device pixels, clipped to the box twice as WebKit clips a
    // background and then fills it (H133).
    let angle = Float(0.2)
    var item = LDTXWebWidgetItem()
    item.kind = UInt8(LDTXWebWidgetItemKindGradient.rawValue)
    item.m = (cos(angle), sin(angle), -sin(angle), cos(angle), 20.3, 6.1)
    item.x = 0
    item.y = 0
    item.w = 40
    item.h = 20
    item.opacity = 1
    item.source = 12
    item.gradient = (0, 10, 40, 10)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 40, fill: Self.white), item], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let height = 80
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 144, height: 80))
    let gradient = try #require(
      CGGradient(
        colorsSpace: space,
        colors: [
          CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
          CGColor(srgbRed: 1, green: 220 / 255, blue: 0, alpha: 1),
        ] as CFArray, locations: [0, 1]))
    context.scaleBy(x: 2, y: 2)
    context.concatenate(
      CGAffineTransform(
        a: CGFloat(cos(angle)), b: CGFloat(sin(angle)), c: CGFloat(-sin(angle)),
        d: CGFloat(cos(angle)), tx: 20.3, ty: 6.1))
    context.clip(to: CGRect(x: 0, y: 0, width: 40, height: 20))
    context.clip(to: CGRect(x: 0, y: 0, width: 40, height: 20))
    context.drawLinearGradient(
      gradient, start: CGPoint(x: 0, y: 10), end: CGPoint(x: 40, y: 10),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest <= 1)
  }

  @Test("LUB-1072: Web Widget draws linear gradients as Core Graphics does")
  func gradientsMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Opaque stops are a Core Graphics gradient; translucent ones interpolate premultiplied, as
    // WebKit's do (H113).
    func gradient(_ y: Float, stops: UInt32) -> LDTXWebWidgetItem {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindGradient.rawValue)
      item.m = Self.identity
      item.x = 4
      item.y = y
      item.w = 64
      item.h = 16
      item.opacity = 1
      item.source = stops
      item.gradient = (68, y, 4, y + 16)
      return item
    }
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 72, 48, fill: Self.white), gradient(4, stops: 12), gradient(26, stops: 13),
      ],
      strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 48, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 144
    let height = 96
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 72, height: 48))
    let opaque = try #require(
      CGGradient(
        colorsSpace: space,
        colors: [
          CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1),
          CGColor(srgbRed: 1, green: 220 / 255, blue: 0, alpha: 1),
        ] as CFArray, locations: [0, 1]))
    context.saveGState()
    context.clip(to: CGRect(x: 4, y: 4, width: 64, height: 16))
    context.drawLinearGradient(
      opaque, start: CGPoint(x: 68, y: 4), end: CGPoint(x: 4, y: 20),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
    var callbacks = CGFunctionCallbacks(
      version: 0,
      evaluate: { _, input, output in
        let t = Float(input[0])
        let from = SIMD4<Float>(220 / 255 * 0.8, 20 / 255 * 0.8, 60 / 255 * 0.8, 0.8)
        let to = SIMD4<Float>(0, 0, 0.2, 0.2)
        let color = from + (to - from) * t
        for k in 0..<3 { output[k] = CGFloat(color[k] / color.w) }
        output[3] = CGFloat(color.w)
      }, releaseInfo: nil)
    let function = try #require(
      CGFunction(
        info: nil, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
        range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks))
    context.clip(to: CGRect(x: 4, y: 26, width: 64, height: 16))
    context.drawShading(
      try #require(
        CGShading(
          axialSpace: space, start: CGPoint(x: 68, y: 26), end: CGPoint(x: 4, y: 42),
          function: function, extendStart: true, extendEnd: true)))
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = (opaque: 0, translucent: 0)
    for index in 0..<width * height * 4 {
      let difference = abs(Int(canvas[index]) - Int(expected[index]))
      if index / 4 / width < 48 {
        largest.opaque = max(largest.opaque, difference)
      } else {
        largest.translucent = max(largest.translucent, difference)
      }
    }
    #expect(largest.opaque == 0)
    #expect(largest.translucent == 0)
  }

  @Test("LUB-1072: Web Widget blurs shadows as WebKit's ShadowBlur does")
  func shadowsBlurAsShadowBlur() {
    // A Gaussian of half the radius, as three box blurs of an even or odd diameter (H114).
    #expect(
      WebWidgetShadows.lobes(blur: 6).map { [$0.left, $0.right] } == [[2, 2], [2, 2], [2, 2]])
    #expect(
      WebWidgetShadows.lobes(blur: 12).map { [$0.left, $0.right] } == [[5, 4], [4, 5], [5, 5]])
    // The edge of a run of opaque pixels, as WebKit's fixed-point sliding sums leave it.
    var alpha = (0..<100).map { $0 >= 12 && $0 < 72 ? UInt8(255) : 0 }
    WebWidgetShadows.blur(&alpha, width: 100, height: 1, blur: 6)
    #expect(Array(alpha[66...78]) == [252, 246, 234, 213, 183, 146, 107, 71, 40, 20, 8, 2, 0])
    // The vertical pass leaves the last row as the horizontal one blurred it, as WebKit's write
    // span is a stride short there, though the tail reaches it (H228).
    var rows = (0..<80).map { $0 / 4 >= 2 && $0 / 4 < 14 ? UInt8(255) : 0 }
    WebWidgetShadows.blur(&rows, width: 4, height: 20, blur: 6)
    #expect(rows[72..<76].allSatisfy { $0 > 0 })
    #expect(rows[76..<80].allSatisfy { $0 == 0 })
  }

  @Test("LUB-1072: Web Widget draws a shadow around its box but not inside it")
  func shadowsAreDrawnOutsideTheirBox() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    var shadow = LDTXWebWidgetItem()
    shadow.kind = UInt8(LDTXWebWidgetItemKindShadow.rawValue)
    shadow.m = Self.identity
    (shadow.x, shadow.y, shadow.w, shadow.h) = (8, 8, 40, 30)
    shadow.opacity = 1
    shadow.fill = 14
    shadow.border = Self.blue
    shadow.shadow = (2, 12, 12, 0)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 56, fill: Self.white), shadow], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 56, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func red(_ x: Int, _ y: Int) -> UInt8 { canvas[(y * 144 + x) * 4] }
    // The shadow covers CSS pixels 20 to 60 across and 20 to 50 down, blurred 2 pixels either
    // way. Inside the box, white; well inside the shadow, half black; at its blurred top edge,
    // lighter; beyond its reach, white.
    #expect(red(40, 40) == 255)
    #expect(abs(Int(red(110, 90)) - 127) <= 1)
    #expect(red(110, 39) > 128 && red(110, 39) < 255)
    #expect(red(130, 110) == 255)
  }

  @Test("LUB-1072: Web Widget blurs a box under a blur filter by a Gaussian in target pixels")
  func boxesUnderABlurFilterAreBlurred() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    var blurred = LDTXWebWidgetItem()
    blurred.kind = UInt8(LDTXWebWidgetItemKindBlur.rawValue)
    blurred.m = Self.identity
    (blurred.x, blurred.y, blurred.w, blurred.h) = (16, 16, 40, 20)
    blurred.opacity = 1
    blurred.fill = Self.blue
    blurred.border = LDTX_WEB_WIDGET_NO_STRING
    blurred.shadow.0 = 2
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 72, 56, fill: Self.white), blurred], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 56, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func red(_ x: Int, _ y: Int) -> UInt8 { canvas[(y * 144 + x) * 4] }
    // A Gaussian of 4 target pixels cut off at 8: the box's middle stays blue, its left edge at
    // target pixel 32 falls across it as WebKit's blur leaves it (H145), and nothing reaches
    // past 8 pixels.
    #expect(red(72, 52) == 0)
    #expect(
      [red(24, 52), red(28, 52), red(31, 52), red(32, 52), red(36, 52)] == [251, 209, 141, 114, 30])
    #expect(red(23, 52) == 255)
  }

  @Test("LUB-1072: Web Widget blurs an inset shadow inside its box")
  func insetShadowsAreBlurredInsideTheirBox() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    var shadow = LDTXWebWidgetItem()
    shadow.kind = UInt8(LDTXWebWidgetItemKindShadow.rawValue)
    shadow.m = Self.identity
    (shadow.x, shadow.y, shadow.w, shadow.h) = (8, 8, 56, 40)
    shadow.opacity = 1
    shadow.fill = Self.blue
    shadow.border = Self.white
    shadow.source = LDTX_WEB_WIDGET_NO_STRING
    shadow.fontFamily = LDTX_WEB_WIDGET_NO_STRING
    shadow.shadow = (6, 0, 0, 0)
    shadow.inner = 1
    let list = WebWidgetDisplayList(
      items: [Self.box(8, 8, 56, 40, fill: Self.white), shadow], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 72, height: 56, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [UInt8] {
      Array(canvas[(y * 144 + x) * 4..<(y * 144 + x) * 4 + 3])
    }
    // Blue fills the box's edge, fading into white over the blur, and stays outside the box
    // (H152).
    #expect(pixel(72, 15) == [0, 0, 0])
    #expect(pixel(72, 16)[2] == 255 && pixel(72, 16)[0] < 160)
    let fade = (16..<30).map { Int(pixel(72, $0)[0]) }
    #expect(fade == fade.sorted())
    #expect(pixel(72, 40) == [255, 255, 255])
    #expect(pixel(17, 40)[0] < pixel(40, 40)[0])
  }

  @Test("LUB-1072: Web Widget grows a rounded shadow's corners and template by its radii")
  func roundedShadowsGrowTheirCorners() {
    var item = LDTXWebWidgetItem()
    (item.x, item.y, item.w, item.h) = (0, 0, 50, 24)
    item.radii = (5, 0, 3.5, 8)
    // Rounded corners grow by the spread; a square one stays square (H118).
    item.shadow = (4, 0, 0, 2)
    #expect(WebWidgetShadows.shadowRadii(of: item) == SIMD4(7, 0, 5.5, 10))
    item.shadow = (4, 0, 0, -4)
    #expect(WebWidgetShadows.shadowRadii(of: item) == SIMD4(1, 0, 0, 4))
    // A slice is twice the edge plus the larger radius on its side, in whole pixels.
    let slices = WebWidgetShadows.slices(edge: 4, radii: SIMD4(7, 0, 5.5, 10))
    #expect(slices == SIMD4(18, 13, 15, 18))
  }

  @Test("LUB-1072: Web Widget paints a mitered border's corners as two half sides")
  func miteredBordersLeaveSeamsOnTheirDiagonals() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A yellow box with a 3px blue border, its sides meeting on its corners' diagonals (H120).
    var mitered = Self.box(4, 4, 40, 30, fill: 8, border: Self.blue, borderWidth: 3)
    mitered.mitered = 1
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 48, 40, fill: Self.white), mitered], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func red(_ x: Int, _ y: Int) -> UInt8 { canvas[(y * 96 + x) * 4] }
    // On a diagonal, two sides cover the pixel by half each over the background, leaving a
    // quarter of the yellow; beside it, solid blue.
    for k in 0..<6 {
      #expect(red(8 + k, 8 + k) == 63)
      #expect(red(87 - k, 8 + k) == 63)
    }
    #expect(red(9, 8) == 0 && red(8, 9) == 0)
  }

  @Test("LUB-1072: Web Widget paints a mitered border's sides in their own colors")
  func miteredBordersPaintEachSideInItsColor() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A white box with a 3px border, red on top, green on the right, blue at the bottom and
    // yellow on the left, as WebKit paints one: top and bottom first, then left and right (H140).
    var mitered = Self.box(4, 4, 40, 30, fill: Self.white, border: Self.red, borderWidth: 3)
    mitered.mitered = 1
    mitered.sideColors = (Self.green, Self.blue, 8)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 48, 40, fill: Self.white), mitered], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<3).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect(pixel(40, 9) == [255, 0, 0])
    #expect(pixel(85, 36) == [0, 255, 0])
    #expect(pixel(40, 66) == [0, 0, 255])
    #expect(pixel(9, 36) == [255, 220, 0])
    // On a diagonal, the horizontal side covers half, then the vertical side half over it.
    for (seam, expected) in [
      (pixel(10, 10), [255, 174, 64]), (pixel(85, 10), [128, 191, 64]),
      (pixel(10, 65), [191, 174, 128]), (pixel(85, 65), [64, 191, 128]),
    ] {
      #expect(zip(seam, expected).allSatisfy { abs($0 - $1) <= 1 }, "\(seam)")
    }
    // Off it, in the corner square, the side the pixel lies in.
    #expect(pixel(11, 9) == [255, 0, 0] && pixel(9, 11) == [255, 220, 0])
  }

  @Test("LUB-1072: Web Widget multiplies a box's fill with what lies under it")
  func multipliedBoxesMultiply() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A yellow box multiplied over white and over blue: yellow over white, black over blue
    // (H150).
    var multiplied = Self.box(0, 0, 48, 40, fill: 8)
    multiplied.blend = 1
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 48, 40, fill: Self.white), Self.box(24, 0, 24, 40, fill: Self.blue),
        multiplied,
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<3).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect(pixel(10, 40) == [255, 220, 0])
    #expect(pixel(80, 40) == [0, 0, 0])
  }

  @Test("LUB-1072: Web Widget screens a box's fill with what lies under it")
  func screenedBoxesScreen() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A yellow box screened over white and over blue: white over white, and yellow plus blue
    // less their product over blue (H177).
    var screened = Self.box(0, 0, 48, 40, fill: 8)
    screened.blend = 2
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 48, 40, fill: Self.white), Self.box(24, 0, 24, 40, fill: Self.blue),
        screened,
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<3).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect(pixel(10, 40) == [255, 255, 255])
    #expect(pixel(80, 40) == [255, 220, 255])
  }

  @Test("LUB-1072: Web Widget joins a mitered border's adjacent sides of one color")
  func miteredSidesOfOneColorJoin() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Red top and left sides, blue right and bottom ones, as an inset border sends them: the
    // red corner and the blue one are filled without a seam, as WebKit joins sides of one color
    // (H147), while the corners between red and blue keep theirs.
    var mitered = Self.box(4, 4, 40, 30, fill: Self.white, border: Self.red, borderWidth: 3)
    mitered.mitered = 1
    mitered.sideColors = (Self.blue, Self.blue, Self.red)
    let list = WebWidgetDisplayList(
      items: [Self.box(0, 0, 48, 40, fill: Self.white), mitered], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<3).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect(pixel(10, 10) == [255, 0, 0])
    #expect(pixel(85, 65) == [0, 0, 255])
    #expect(pixel(85, 10) != [255, 0, 0] && pixel(85, 10) != [0, 0, 255])
  }

  @Test("LUB-1072: Web Widget strokes a wavy underline within its clip")
  func wavesAreStrokedWithinTheirClip() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    var wave = LDTXWebWidgetItem()
    wave.kind = UInt8(LDTXWebWidgetItemKindWave.rawValue)
    wave.m = Self.identity
    (wave.x, wave.y, wave.w, wave.h) = (8, 20, 32, 2)
    wave.opacity = 1
    wave.fill = Self.red
    wave.border = LDTX_WEB_WIDGET_NO_STRING
    wave.source = LDTX_WEB_WIDGET_NO_STRING
    wave.fontFamily = LDTX_WEB_WIDGET_NO_STRING
    wave.shadow = (4, 2, 0, 0)
    let list = WebWidgetDisplayList(items: [wave], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func alpha(_ x: Int, _ y: Int) -> Int { Int(canvas[(y * 96 + x) * 4 + 3]) }
    // Red ink swings above and below the line, within the box grown by the control points'
    // distance, and nothing is drawn past its ends (H155).
    var rows = Set<Int>()
    for y in 0..<80 {
      for x in 0..<96 where alpha(x, y) > 0 {
        #expect((16..<80).contains(x), "(\(x), \(y))")
        #expect((36..<48).contains(y), "(\(x), \(y))")
        #expect(Int(canvas[(y * 96 + x) * 4 + 1]) == 0)
        rows.insert(y)
      }
    }
    #expect(rows.count >= 6)
  }

  @Test("LUB-1072: Web Widget cuts an underline around the ink of the text over it")
  func underlinesSkipInk() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    var text = LDTXWebWidgetItem()
    text.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
    text.m = Self.identity
    (text.x, text.y, text.w, text.h) = (4, 0, 80, 32)
    text.opacity = 1
    text.fontSize = 24
    text.fontWeight = 400
    text.fill = Self.red
    text.source = UInt32(Self.strings.count)
    text.fontFamily = 5
    text.border = LDTX_WEB_WIDGET_NO_STRING
    text.glyphStart = 0
    text.glyphCount = 3
    let glyphs = (0..<3).map { index -> LDTXWebWidgetGlyph in
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = 14 + Float(index) * 20
      glyph.length = 1
      return glyph
    }
    var underline = Self.box(4, 28, 72, 2, fill: Self.red)
    underline.skipsInk = 1
    let list = WebWidgetDisplayList(
      items: [underline, text], glyphs: glyphs, strings: Self.strings + ["g-g"])
    let parts = renderer.skippingInk(of: list, scale: 2).items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
    }
    // The underline is cut around each descender, dilated by its height, into parts whose
    // ends at gaps are marked to stay unsnapped (H156).
    #expect(parts.count == 3)
    #expect(parts.map(\.skipsInk) == [4, 6, 2])
    #expect(parts.first?.x == 4 && parts.last.map { $0.x + $0.w } == 76)
    #expect(parts.reduce(0) { $0 + $1.w } < 60)

    // A double underline's second line is cut where the first is, though it lies below the
    // descenders (H159).
    var second = Self.box(4, 34, 72, 2, fill: Self.red)
    second.skipsInk = 1
    let double = WebWidgetDisplayList(
      items: [underline, second, text], glyphs: glyphs, strings: Self.strings + ["g-g"])
    let lines = renderer.skippingInk(of: double, scale: 2).items.filter {
      $0.kind == UInt8(LDTXWebWidgetItemKindBox.rawValue)
    }
    #expect(lines.count == 6)
    #expect(lines[3...].map(\.x) == parts.map(\.x) && lines[3...].map(\.w) == parts.map(\.w))
    #expect(lines[3...].allSatisfy { $0.y == 34 })
  }

  @Test("LUB-1072: Web Widget keeps a gradient stop's alpha in 8 bits, as WebKit's color does")
  func gradientStopAlphaIsEightBit() throws {
    let stops = try #require(
      WebWidgetGradients.stops(
        "rgba(0, 160, 0, 0.5) 0;rgb(0, 0, 255) 1",
        color: { WebWidgetColor(css: $0) ?? .transparent }))
    // Half alpha is 128 of 255, which Core Graphics composites without dithering (H167).
    #expect(stops[0].color.w == Float(128) / 255)
    #expect(abs(stops[0].color.y - Float(160) / 255) < 1e-6)
    #expect(stops[1].color.w == 1)
  }

  @Test("LUB-1072: Web Widget starts a tabular marker its advance snapped to pixels before its end")
  func tabularMarkersStartBySnappedAdvance() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device)
    let strings = Self.strings + ["9. ", "Helvetica"]
    let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(string: "9. ", attributes: [.font: font]))
    let width = Float(CTLineGetTypographicBounds(line, nil, nil, nil))
    func marker(x: Float, tabular: Bool) -> LDTXWebWidgetItem {
      var item = LDTXWebWidgetItem()
      item.kind = UInt8(LDTXWebWidgetItemKindText.rawValue)
      item.m = Self.identity
      (item.x, item.y, item.w, item.h) = (x, 4, width, 18)
      item.opacity = 1
      item.fontSize = 14
      item.fontWeight = 400
      item.fill = Self.red
      item.source = UInt32(strings.count - 2)
      item.fontFamily = UInt32(strings.count - 1)
      item.border = LDTX_WEB_WIDGET_NO_STRING
      item.glyphStart = 0
      item.glyphCount = 3
      item.typeset = 1
      item.tabular = tabular ? 1 : 0
      return item
    }
    func alpha(_ item: LDTXWebWidgetItem) throws -> [UInt8] {
      var glyph = LDTXWebWidgetGlyph()
      glyph.x = item.x
      glyph.length = 1
      let list = WebWidgetDisplayList(
        items: [item], glyphs: Array(repeating: glyph, count: 3), strings: strings)
      let output = try #require(try renderer.render(list, width: 48, height: 24, scale: 2))
      return try read(output, device: device).alpha
    }
    // A marker ending at 40 starts its advance, about 15.57 pixels, snapped to 15.5 before
    // there, as WebKit places it by its box snapped to device pixels (H165).
    #expect(abs(width - 15.57) < 0.05)
    #expect(
      try alpha(marker(x: 40 - width, tabular: true)) == alpha(marker(x: 24.5, tabular: false)))
  }

  @Test("LUB-1072: Web Widget joins a rounded border's neighboring sides of one color")
  func roundedSidesOfOneColorJoin() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Red top and right sides, blue bottom and left ones: the corners where neighbors share a
    // color are split by their diagonals without antialiasing, so their diagonal pixels take
    // that color whole, while the corners between red and blue keep their blend (H161).
    var mitered = Self.box(
      4, 4, 40, 30, fill: Self.white, border: Self.red, radius: 8, borderWidth: 4)
    mitered.mitered = 1
    mitered.sideColors = (Self.red, Self.blue, Self.blue)
    let list = WebWidgetDisplayList(items: [mitered], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<4).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect((14..<18).map { pixel(95 - $0, $0) } == Array(repeating: [255, 0, 0, 255], count: 4))
    #expect((14..<18).map { pixel($0, 75 - $0) } == Array(repeating: [0, 0, 255, 255], count: 4))
    #expect(
      (14..<18).allSatisfy {
        pixel($0, $0) != [255, 0, 0, 255] && pixel($0, $0) != [0, 0, 255, 255]
      })
  }

  @Test("LUB-1072: Web Widget lays a dotted line's dashes out between gaps as WebKit does")
  func dashesAreLaidOutBetweenGaps() {
    // Dashes of 2 on a period of 4 from the line's start. A part from 5 to 14.5 starts a
    // period's dash 1 in and cuts it, leaving that end unsnapped, and keeps the grid's whole
    // dashes after it. A part from 18.5, past a dash's end, starts at the next period, as
    // WebKit's doubled offset carries it there (H160).
    let dashes = MetalWebWidgetRenderer.dashes(in: [(5, 9.5, 6), (18.5, 5.5, 2)], dash: 2)
    #expect(dashes.map(\.x) == [5, 8, 12, 20])
    #expect(dashes.map(\.w) == [1, 2, 2, 2])
    #expect(dashes.map(\.skipsInk) == [2, 0, 0, 0])
  }

  @Test("LUB-1072: Web Widget paints a rounded border's sides in their colors")
  func roundedSidesTakeTheirColors() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Red, green, blue and white sides around rounded corners: each side's middle takes its
    // color, and a corner's diagonal splits its pixels between two sides (H154).
    var mitered = Self.box(
      4, 4, 40, 30, fill: Self.white, border: Self.red, radius: 8, borderWidth: 4)
    mitered.mitered = 1
    mitered.sideColors = (Self.green, Self.blue, Self.white)
    let list = WebWidgetDisplayList(items: [mitered], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 48, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    func pixel(_ x: Int, _ y: Int) -> [Int] {
      (0..<4).map { Int(canvas[(y * 96 + x) * 4 + $0]) }
    }
    #expect(pixel(48, 10) == [255, 0, 0, 255])
    #expect(pixel(85, 38) == [0, 255, 0, 255])
    #expect(pixel(48, 65) == [0, 0, 255, 255])
    #expect(pixel(10, 38) == [255, 255, 255, 255])
    // The top left corner's diagonal pixels on the ring are covered by red, then white, each by
    // half, over the clear canvas.
    #expect((14..<18).map { pixel($0, $0) } == Array(repeating: [255, 191, 191, 255], count: 4))
  }

  @Test("LUB-1072: Web Widget folds a nested group's opacity into its items")
  func nestedGroupsFoldIntoTheirItems() {
    let items = [
      Self.group(count: 4, opacity: 0.5),
      Self.box(0, 0, 1, 1, fill: Self.red, opacity: 0.8),
      Self.group(count: 2, opacity: 0.5),
      Self.box(0, 0, 1, 1, fill: Self.red),
      Self.box(0, 0, 1, 1, fill: Self.red, opacity: 0.5),
      Self.group(count: 1, opacity: 0.25),
      Self.box(0, 0, 1, 1, fill: Self.red),
    ]
    let (folded, ends) = MetalWebWidgetRenderer.flatteningNestedGroups(items)
    #expect(folded.map(\.opacity) == [0.5, 0.8, 1, 0.5, 0.25, 0.25, 1])
    #expect(ends == [0: 5, 5: 7])
  }

  @Test("LUB-1072: Web Widget covers boxes under axis-aligned transforms by their area")
  func axisAlignedBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Core Graphics covers each target pixel of an axis-aligned rectangle by its area, corners
    // included, where a distance field misjudges them.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let moved = Self.box(4, 4, 50, 30, fill: 7, m: (1, 0, 0, 1, 10.25, 0.3))
    let scaled = Self.box(10, 4, 40, 20, fill: 7, m: (1.3, 0, 0, 1.17, 50.1, 30.2))
    let list = WebWidgetDisplayList(items: [page, moved, scaled], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    context.fill(CGRect(x: 14.25, y: 4.3, width: 50, height: 30))
    context.fill(CGRect(x: 1.3 * 10 + 50.1, y: 1.17 * 4 + 30.2, width: 1.3 * 40, height: 1.17 * 20))
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget fills translucent square boxes in Core Graphics' 8-bit steps")
  func translucentSquareBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Core Graphics rounds alpha 0.5 to 128, where blending in floats leaves a half (H88).
    let page = Self.box(0, 0, 64, 40, fill: Self.white)
    let half = Self.box(4, 4, 30, 20, fill: 11)
    let over = Self.box(20, 10, 30, 20, fill: 9)
    let list = WebWidgetDisplayList(items: [page, half, over], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 64, height: 40, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 128
    let height = 80
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 0, green: 160 / 255, blue: 0, alpha: 0.5))
    context.fill(CGRect(x: 4, y: 4, width: 30, height: 20))
    context.setFillColor(CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6))
    context.fill(CGRect(x: 20, y: 10, width: 30, height: 20))
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget fills rounded boxes under axis-aligned transforms as WebKit does")
  func transformedRoundedBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // WebKit fills the rounded path of the snapped local box under the item's transform, so its
    // edges and corners fall between target pixels.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let moved = Self.box(4, 4, 40, 20, fill: 7, radius: 7, m: (1, 0, 0, 1, 10.3, 0.35))
    let scaled = Self.box(4, 30, 40, 20, fill: 7, radius: 9, m: (1.3, 0, 0, 1.17, 50.15, 2.2))
    let list = WebWidgetDisplayList(items: [page, moved, scaled], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    for (rect, radius, transform) in [
      (
        CGRect(x: 4, y: 4, width: 40, height: 20), 7.0,
        CGAffineTransform(translationX: 10.3, y: 0.35)
      ),
      (
        CGRect(x: 4, y: 30, width: 40, height: 20), 9.0,
        CGAffineTransform(a: 1.3, b: 0, c: 0, d: 1.17, tx: 50.15, ty: 2.2)
      ),
    ] {
      context.saveGState()
      context.concatenate(transform)
      context.addPath(
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
      context.fillPath()
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget fills rounded borders under axis-aligned transforms as WebKit does")
  func transformedRoundedBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Under the item's transform, WebKit fills the background shrunk by a local target pixel
    // and the even-odd ring of the outer and inner rounded rectangles.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let moved = Self.box(
      4, 4, 40, 20, fill: 7, border: Self.blue, radius: 7, borderWidth: 2,
      m: (1, 0, 0, 1, 10.3, 0.35))
    let scaled = Self.box(
      4, 30, 40, 20, fill: 7, border: Self.blue, radius: 9, borderWidth: 1.5,
      m: (1.3, 0, 0, 1.17, 50.15, 2.2))
    let list = WebWidgetDisplayList(items: [page, moved, scaled], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
      CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
    for (rect, radius, border, transform) in [
      (
        CGRect(x: 4, y: 4, width: 40, height: 20), 7.0, 2.0,
        CGAffineTransform(translationX: 10.3, y: 0.35)
      ),
      (
        CGRect(x: 4, y: 30, width: 40, height: 20), 9.0, 1.5,
        CGAffineTransform(a: 1.3, b: 0, c: 0, d: 1.17, tx: 50.15, ty: 2.2)
      ),
    ] {
      context.saveGState()
      context.concatenate(transform)
      context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
      context.addPath(rounded(rect.insetBy(dx: 0.5, dy: 0.5), radius))
      context.fillPath()
      context.addPath(rounded(rect, radius))
      context.addPath(rounded(rect.insetBy(dx: border, dy: border), radius - border))
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fillPath(using: .evenOdd)
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    var differing = 0
    for index in 0..<width * height * 4 where canvas[index] != expected[index] {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
      differing += 1
    }
    // One pixel where the background and the ring both cover part of it is a level off, as H51's
    // 8-bit fill arithmetic is in rare cases.
    #expect(largest <= 1)
    #expect(differing <= 3)
  }

  @Test("LUB-1072: Web Widget fills square borders under axis-aligned transforms as WebKit does")
  func transformedSquareBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Under the item's transform, WebKit fills the background and then each border side as its
    // own rectangle, so the corners are filled twice.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let moved = Self.box(
      4, 4, 40, 20, fill: 7, border: Self.blue, borderWidth: 1.5, m: (1, 0, 0, 1, 10.25, 0.3))
    let scaled = Self.box(
      4, 30, 40, 20, fill: 7, border: Self.blue, borderWidth: 2,
      m: (1.3, 0, 0, 1.17, 50.15, 2.2))
    let list = WebWidgetDisplayList(items: [page, moved, scaled], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    for (rect, border, transform) in [
      (
        CGRect(x: 4, y: 4, width: 40, height: 20), 1.5,
        CGAffineTransform(translationX: 10.25, y: 0.3)
      ),
      (
        CGRect(x: 4, y: 30, width: 40, height: 20), 2.0,
        CGAffineTransform(a: 1.3, b: 0, c: 0, d: 1.17, tx: 50.15, ty: 2.2)
      ),
    ] {
      context.saveGState()
      context.concatenate(transform)
      context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
      context.fill(rect)
      context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
      context.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: border))
      context.fill(CGRect(x: rect.minX, y: rect.maxY - border, width: rect.width, height: border))
      context.fill(CGRect(x: rect.minX, y: rect.minY, width: border, height: rect.height))
      context.fill(CGRect(x: rect.maxX - border, y: rect.minY, width: border, height: rect.height))
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget fills translucent square borders under transforms as WebKit does")
  func transformedTranslucentSquareBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A translucent border isn't filled as four overlapping sides but once, as the even-odd
    // ring of the outer and inner rectangles.
    let page = Self.box(0, 0, 128, 80, fill: Self.white)
    let moved = Self.box(
      4, 4, 40, 20, fill: 7, border: 9, borderWidth: 1.5, m: (1, 0, 0, 1, 10.25, 0.3))
    let scaled = Self.box(
      4, 30, 40, 20, fill: 7, border: 9, borderWidth: 2, m: (1.3, 0, 0, 1.17, 50.15, 2.2))
    let list = WebWidgetDisplayList(items: [page, moved, scaled], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    for (rect, border, transform) in [
      (
        CGRect(x: 4, y: 4, width: 40, height: 20), 1.5,
        CGAffineTransform(translationX: 10.25, y: 0.3)
      ),
      (
        CGRect(x: 4, y: 30, width: 40, height: 20), 2.0,
        CGAffineTransform(a: 1.3, b: 0, c: 0, d: 1.17, tx: 50.15, ty: 2.2)
      ),
    ] {
      context.saveGState()
      context.concatenate(transform)
      context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
      context.fill(rect)
      context.addRect(rect)
      context.addRect(rect.insetBy(dx: border, dy: border))
      context.setFillColor(CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6))
      context.fillPath(using: .evenOdd)
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // Within a level: the ring's edge pixels take the difference of the two rectangles' coverage.
    #expect(largest <= 1)
  }

  @Test("LUB-1072: Web Widget draws images under axis-aligned transforms within a level of WebKit")
  func transformedImagesMatchCoreGraphics() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    let source = try Self.pngDataURL(
      width: 4, height: 4, red: 40 / 255, green: 120 / 255, blue: 200 / 255)
    try await waitForImage(renderer, source)
    let index = UInt32(Self.strings.count)
    // WebKit draws the image under the item's transform, its own edges antialiased, clipped by
    // its rounded path.
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.image(4, 4, 40, 20, source: index, m: (1, 0, 0, 1, 10.3, 0.35)),
        Self.image(4, 30, 40, 20, source: index, radius: 7, m: (1, 0, 0, 1, 50.15, 2.2)),
      ], strings: Self.strings + [source])
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let tile = try #require(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    tile.setFillColor(CGColor(srgbRed: 40 / 255, green: 120 / 255, blue: 200 / 255, alpha: 1))
    tile.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let image = try #require(tile.makeImage())
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    for (rect, radius, transform) in [
      (
        CGRect(x: 4, y: 4, width: 40, height: 20), 0.0,
        CGAffineTransform(translationX: 10.3, y: 0.35)
      ),
      (
        CGRect(x: 4, y: 30, width: 40, height: 20), 7.0,
        CGAffineTransform(translationX: 50.15, y: 2.2)
      ),
    ] {
      context.saveGState()
      context.concatenate(transform)
      if radius > 0 {
        context.addPath(
          CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
      }
      context.draw(image, in: rect)
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // Core Graphics covers an image's edge pixels by a rule not modeled yet, a level apart.
    #expect(largest <= 1)
  }

  @Test("LUB-1072: Web Widget draws images under a rotation within a level of Core Graphics")
  func rotatedImagesMatchCoreGraphics() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    let source = try Self.pngDataURL(
      width: 4, height: 4, red: 40 / 255, green: 120 / 255, blue: 200 / 255)
    try await waitForImage(renderer, source)
    let index = UInt32(Self.strings.count)
    // The renderer draws a rotated image with Core Graphics into a texture, so only the
    // texture's composite over the white box parts from drawing them in one context.
    let angle: Float = 10 * .pi / 180
    let (c, s) = (cos(angle), sin(angle))
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.image(10, 4, 50, 24, source: index, m: (c, s, -s, c, 5.3, -1.1)),
        Self.image(10, 40, 50, 24, source: index, radius: 9, m: (c, s, -s, c, 55.3, -1.1)),
      ], strings: Self.strings + [source])
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let tile = try #require(
      CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    tile.setFillColor(CGColor(srgbRed: 40 / 255, green: 120 / 255, blue: 200 / 255, alpha: 1))
    tile.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let image = try #require(tile.makeImage())
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    let rotation = CGAffineTransform(
      a: CGFloat(c), b: CGFloat(s), c: CGFloat(-s), d: CGFloat(c), tx: 0, ty: 0)
    for (rect, radius, shift) in [
      (CGRect(x: 10, y: 4, width: 50, height: 24), 0.0, CGPoint(x: 5.3, y: -1.1)),
      (CGRect(x: 10, y: 40, width: 50, height: 24), 9.0, CGPoint(x: 55.3, y: -1.1)),
    ] {
      context.saveGState()
      context.concatenate(
        rotation.concatenating(CGAffineTransform(translationX: shift.x, y: shift.y)))
      if radius > 0 {
        context.addPath(
          CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
      }
      context.draw(image, in: rect)
      context.restoreGState()
    }
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest <= 1)
  }

  @Test("LUB-1072: Web Widget fills rotated boxes as Core Graphics does")
  func rotatedBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A plain rotated box is filled by Core Graphics through its map, as WebKit fills it (H170).
    let angle: Float = 10 * .pi / 180
    let (c, s) = (cos(angle), sin(angle))
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.box(10, 10, 60, 30, fill: 7, m: (c, s, -s, c, 25.3, -3.1)),
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.concatenate(
      CGAffineTransform(
        a: CGFloat(c), b: CGFloat(s), c: CGFloat(-s), d: CGFloat(c), tx: 25.3, ty: -3.1))
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    context.fill(CGRect(x: 10, y: 10, width: 60, height: 30))
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest <= 0)
  }

  @Test("LUB-1072: Web Widget fills rotated square borders within three levels of Core Graphics")
  func rotatedSquareBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Core Graphics fills an opaque border as four side rectangles that overlap at the corners
    // and a translucent one as the even-odd ring, into a texture composited onto the page (H172).
    let angle: Float = 10 * .pi / 180
    let (c, s) = (cos(angle), sin(angle))
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.box(
          10, 4, 50, 24, fill: 7, border: Self.blue, borderWidth: 2, m: (c, s, -s, c, 5.3, -1.1)),
        Self.box(10, 40, 50, 24, fill: 7, border: 9, borderWidth: 2, m: (c, s, -s, c, 55.3, -1.1)),
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    let rotation = CGAffineTransform(
      a: CGFloat(c), b: CGFloat(s), c: CGFloat(-s), d: CGFloat(c), tx: 0, ty: 0)
    context.saveGState()
    context.concatenate(rotation.concatenating(CGAffineTransform(translationX: 5.3, y: -1.1)))
    let opaque = CGRect(x: 10, y: 4, width: 50, height: 24)
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    context.fill(opaque)
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: opaque.minX, y: opaque.minY, width: opaque.width, height: 2))
    context.fill(CGRect(x: opaque.minX, y: opaque.maxY - 2, width: opaque.width, height: 2))
    context.fill(CGRect(x: opaque.minX, y: opaque.minY, width: 2, height: opaque.height))
    context.fill(CGRect(x: opaque.maxX - 2, y: opaque.minY, width: 2, height: opaque.height))
    context.restoreGState()
    context.concatenate(rotation.concatenating(CGAffineTransform(translationX: 55.3, y: -1.1)))
    let translucent = CGRect(x: 10, y: 40, width: 50, height: 24)
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    context.fill(translucent)
    context.addRect(translucent)
    context.addRect(translucent.insetBy(dx: 2, dy: 2))
    context.setFillColor(CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6))
    context.fillPath(using: .evenOdd)
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // The texture's 8-bit premultiplied edges, composited onto the page, reach three levels.
    #expect(largest <= 3)
  }

  @Test("LUB-1072: Web Widget fills rotated rounded borders within two levels of Core Graphics")
  func rotatedRoundedBordersMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // Under an opaque border, the background is shrunk by a target pixel and the even-odd ring
    // filled over it; a translucent border is painted with the background into a layer clipped
    // to the rounded box.
    let angle: Float = 10 * .pi / 180
    let (c, s) = (cos(angle), sin(angle))
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.box(
          10, 4, 50, 24, fill: 7, border: Self.blue, radius: 9, borderWidth: 2,
          m: (c, s, -s, c, 5.3, -1.1)),
        Self.box(
          10, 40, 50, 24, fill: 7, border: 9, radius: 9, borderWidth: 2,
          m: (c, s, -s, c, 55.3, -1.1)),
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
      CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
    let rotation = CGAffineTransform(
      a: CGFloat(c), b: CGFloat(s), c: CGFloat(-s), d: CGFloat(c), tx: 0, ty: 0)
    let background = CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1)
    context.saveGState()
    context.concatenate(rotation.concatenating(CGAffineTransform(translationX: 5.3, y: -1.1)))
    let opaque = CGRect(x: 10, y: 4, width: 50, height: 24)
    context.setFillColor(background)
    context.addPath(rounded(opaque.insetBy(dx: 0.5, dy: 0.5), 9))
    context.fillPath()
    context.addPath(rounded(opaque, 9))
    context.addPath(rounded(opaque.insetBy(dx: 2, dy: 2), 7))
    context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    context.fillPath(using: .evenOdd)
    context.restoreGState()
    context.concatenate(rotation.concatenating(CGAffineTransform(translationX: 55.3, y: -1.1)))
    let translucent = CGRect(x: 10, y: 40, width: 50, height: 24)
    context.addPath(rounded(translucent, 9))
    context.clip()
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    context.setFillColor(background)
    context.fill(translucent)
    context.addPath(rounded(translucent, 9))
    context.addPath(rounded(translucent.insetBy(dx: 2, dy: 2), 7))
    context.setFillColor(CGColor(srgbRed: 220 / 255, green: 20 / 255, blue: 60 / 255, alpha: 0.6))
    context.fillPath(using: .evenOdd)
    context.endTransparencyLayer()
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    // Filled by Core Graphics into a texture composited onto the page, within two levels (H172).
    #expect(largest <= 2)
  }

  @Test("LUB-1072: Web Widget fills rotated rounded boxes as Core Graphics does")
  func rotatedRoundedBoxesMatchCoreGraphics() throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    // A plain rotated rounded box is filled by Core Graphics through its map, as WebKit fills
    // it (H171).
    let angle: Float = 10 * .pi / 180
    let (c, s) = (cos(angle), sin(angle))
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.box(10, 10, 60, 30, fill: 7, radius: 9, m: (c, s, -s, c, 25.3, -3.1)),
      ], strings: Self.strings)
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    context.concatenate(
      CGAffineTransform(
        a: CGFloat(c), b: CGFloat(s), c: CGFloat(-s), d: CGFloat(c), tx: 25.3, ty: -3.1))
    context.setFillColor(CGColor(srgbRed: 20 / 255, green: 40 / 255, blue: 120 / 255, alpha: 1))
    context.addPath(
      CGPath(
        roundedRect: CGRect(x: 10, y: 10, width: 60, height: 30), cornerWidth: 9, cornerHeight: 9,
        transform: nil))
    context.fillPath()
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest <= 0)
  }

  @Test("LUB-1072: Web Widget composites images under opacity as Core Graphics layers")
  func imagesUnderOpacityMatchCoreGraphics() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    let source = try Self.pngDataURL(
      width: 4, height: 4, red: 40 / 255, green: 120 / 255, blue: 200 / 255)
    try await waitForImage(renderer, source)
    let index = UInt32(Self.strings.count)
    // WebKit draws an image under opacity into a transparent layer, clipped by its path, and
    // composites the layer at that opacity, rounding in 8-bit steps.
    let list = WebWidgetDisplayList(
      items: [
        Self.box(0, 0, 128, 80, fill: Self.white),
        Self.image(4.25, 4.75, 50.5, 30.25, source: index, opacity: 0.7),
        Self.image(60, 4, 60, 30, source: index, radius: 8, opacity: 0.45),
      ], strings: Self.strings + [source])
    _ = try #require(try renderer.render(list, width: 128, height: 80, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)
    let width = 256
    let height = 160
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 2, y: -2)
    let color = CGColor(srgbRed: 40 / 255, green: 120 / 255, blue: 200 / 255, alpha: 1)
    func layer(opacity: CGFloat, _ path: CGPath) {
      context.saveGState()
      context.setAlpha(opacity)
      context.beginTransparencyLayer(auxiliaryInfo: nil)
      context.addPath(path)
      context.setFillColor(color)
      context.fillPath()
      context.endTransparencyLayer()
      context.restoreGState()
    }
    // The square image snaps to 9, 10 through 110, 70 in target pixels.
    layer(opacity: 0.7, CGPath(rect: CGRect(x: 4.5, y: 5, width: 50.5, height: 30), transform: nil))
    layer(
      opacity: 0.45,
      CGPath(
        roundedRect: CGRect(x: 60, y: 4, width: 60, height: 30), cornerWidth: 8, cornerHeight: 8,
        transform: nil))
    let expected = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var largest = 0
    for index in 0..<width * height * 4 {
      largest = max(largest, abs(Int(canvas[index]) - Int(expected[index])))
    }
    #expect(largest == 0)
  }

  @Test("LUB-1072: Web Widget resamples upright images to their device pixels as WebKit does")
  func uprightImagesAreResampled() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
    // A one-pixel checkerboard, which bilinear sampling aliases when drawn smaller.
    let size = 64
    let context = try #require(
      CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    for y in 0..<size {
      for x in 0..<size where (x + y) % 2 == 0 {
        context.fill(CGRect(x: x, y: y, width: 1, height: 1))
      }
    }
    let checker = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, checker, nil)
    #expect(CGImageDestinationFinalize(destination))
    let source = "data:image/png;base64," + (data as Data).base64EncodedString()
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    try await waitForImage(renderer, source)
    // 20 CSS pixels at 2x: 64 pixels drawn into 40.
    let list = WebWidgetDisplayList(
      items: [Self.image(3, 5, 20, 20, source: 0)], strings: [source])
    _ = try #require(try renderer.render(list, width: 32, height: 32, scale: 2))
    let canvas = try readCanvas(try #require(renderer.canvas), device: device)

    // The same image drawn by Core Graphics at high interpolation quality.
    let decoded = try #require(renderer.images.texture(for: source))
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    decoded.getBytes(
      &pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
    let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
    let reference = try #require(
      CGImage(
        width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
        shouldInterpolate: true, intent: .defaultIntent))
    let expected = try #require(
      CGContext(
        data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 160, space: space,
        bitmapInfo: info))
    expected.interpolationQuality = .high
    expected.draw(reference, in: CGRect(x: 0, y: 0, width: 40, height: 40))
    let bytes = try #require(expected.data).assumingMemoryBound(to: UInt8.self)
    var differing = 0
    for y in 0..<40 {
      for x in 0..<40 {
        for channel in 0..<4
        where canvas[((10 + y) * 64 + 6 + x) * 4 + channel] != bytes[(y * 40 + x) * 4 + channel] {
          differing += 1
        }
      }
    }
    #expect(differing == 0)
    // A filtered checkerboard is a flat gray, where bilinear sampling leaves a pattern.
    #expect(abs(Int(canvas[(30 * 64 + 26) * 4]) - 128) <= 2)
  }

  @Test("LUB-1072: Web Widget images draw once loaded, with rounded corners, transform and opacity")
  func imagesDrawOnceLoaded() async throws {
    let device = try #require(MTLCreateSystemDefaultDevice())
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
      try #require(try unloaded.render(list, width: 64, height: 64, scale: 1)), device: device)
    expect(first.pixel(16, 20), red: 0, green: 0, blue: 0, alpha: 0)
    expect(first.pixel(16, 8), red: 0, green: 0, blue: 1, alpha: 1)

    try await waitForImage(renderer, red)
    try await waitForImage(renderer, green)
    let image = try read(
      try #require(try renderer.render(list, width: 64, height: 64, scale: 1)), device: device)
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
    let device = try #require(MTLCreateSystemDefaultDevice())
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
    for source in sources { #expect(cache.hasFailed(source)) }
    #expect(cache.texture(for: small) != nil)

    // A side up to the limit is accepted while the image's pixels fit the pixel limit.
    var area = WebWidgetImageCache.Limits()
    area.maximumDimension = 16
    area.maximumPixelCount = 64
    let areaLimited = WebWidgetImageCache(device: device, limits: area)
    func png(_ width: Int, _ height: Int) throws -> Data {
      let url = try Self.pngDataURL(width: width, height: height, red: 1, green: 0, blue: 0)
      return try #require(Data(base64Encoded: String(url.split(separator: ",")[1])))
    }
    guard case .success(let banner) = areaLimited.decode(try png(16, 4)) else {
      Issue.record("Expected a 16 by 4 image to fit 64 pixels")
      return
    }
    #expect(banner.width == 16 && banner.height == 4)
    guard case .failure(.tooLarge) = areaLimited.decode(try png(16, 5)) else {
      Issue.record("Expected a 16 by 5 image to exceed 64 pixels")
      return
    }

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
    let device = try #require(MTLCreateSystemDefaultDevice())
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
    let device = try #require(MTLCreateSystemDefaultDevice())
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
    #expect(cache.cachedByteCount == 8 * 8 * 4 * 2)
    // Reading without fetching: `texture(for:)` would start fetching the evicted image again,
    // and that fetch can finish before it returns.
    #expect(cache.cachedTexture(for: sources[0]) != nil)
    #expect(cache.cachedTexture(for: sources[2]) != nil)
    #expect(cache.cachedTexture(for: sources[1]) == nil)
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
