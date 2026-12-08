// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreText
import Foundation
@testable import LDTXProgramRuntime
import LDTXWebWidgetWire
import Testing

/// The CSS Fonts 4 face matching that Web Widget text uses, on made-up faces.
@Suite(.tags(.easy))
struct WebWidgetFontMatchingUnitTestSuite {
  private typealias Face = WebWidgetTextRasterizer.Face

  private static var descriptor: CTFontDescriptor {
    CTFontDescriptorCreateWithNameAndSize("Helvetica" as CFString, 12)
  }

  private static func faces(_ weights: [Double], width: Int = 5, italic: Bool = false) -> [Face] {
    weights.map { Face(descriptor: descriptor, weight: $0, width: width, italic: italic) }
  }

  private static func weight(_ faces: [Face], _ desired: Double, italic: Bool = false) -> Double? {
    WebWidgetTextRasterizer.matchFace(faces, weight: desired, italic: italic)?.weight
  }

  @Test("LUB-1072: Web Widget face matching follows the CSS weight order")
  func weightOrder() {
    // 400 to 500: heavier up to 500, then lighter, then heavier above 500.
    #expect(Self.weight(Self.faces([300, 400, 700]), 400) == 400)
    #expect(Self.weight(Self.faces([300, 500, 700]), 400) == 500)
    #expect(Self.weight(Self.faces([300, 600]), 400) == 300)
    #expect(Self.weight(Self.faces([600, 700]), 450) == 600)
    // Below 400: lighter first, then heavier.
    #expect(Self.weight(Self.faces([200, 400]), 300) == 200)
    #expect(Self.weight(Self.faces([400, 500]), 300) == 400)
    // Above 500: heavier first, then lighter.
    #expect(Self.weight(Self.faces([400, 700, 900]), 600) == 700)
    #expect(Self.weight(Self.faces([400, 500]), 600) == 500)
    #expect(Self.weight([], 400) == nil)
  }

  @Test("LUB-1072: Web Widget face matching prefers normal width, then the requested style")
  func widthThenStyle() {
    let faces =
      Self.faces([400], width: 3) + Self.faces([700], width: 5)
      + Self.faces([400], width: 5, italic: true)
    // Normal width wins over a closer weight in another width.
    #expect(Self.weight(faces, 400) == 700)
    #expect(Self.weight(faces, 400, italic: true) == 400)
    // Without normal width, the nearest narrower width is used.
    let narrowAndWide = Self.faces([400], width: 4) + Self.faces([700], width: 6)
    #expect(Self.weight(narrowAndWide, 700) == 400)
  }

  @Test("LUB-1072: Web Widget maps CoreText weight traits to CSS weights by WebKit's keyframes")
  func coreTextWeights() {
    #expect(WebWidgetTextRasterizer.normalizeCTWeight(0) == 400)
    #expect(WebWidgetTextRasterizer.normalizeCTWeight(0.4) == 700)
    #expect(WebWidgetTextRasterizer.normalizeCTWeight(-1) == 30)
    #expect(WebWidgetTextRasterizer.normalizeCTWeight(1) == 1000)
    #expect(abs(WebWidgetTextRasterizer.normalizeCTWeight(0.115) - 455) < 1e-9)
  }
}

/// Font resolution against the fonts installed with macOS, compared with WebKit's choices.
@Suite(.tags(.medium))
struct WebWidgetFontResolutionIntegrationTestSuite {
  private static func resolve(_ family: String, weight: UInt16 = 400, italic: Bool = false)
    -> CTFont
  {
    WebWidgetTextRasterizer.resolveFont(family: family, size: 24, weight: weight, italic: italic)
  }

  private static func postScriptName(_ font: CTFont) -> String {
    CTFontCopyPostScriptName(font) as String
  }

  private static func familyName(_ font: CTFont) -> String {
    CTFontCopyFamilyName(font) as String
  }

  @Test("LUB-1072: Web Widget picks faces by OS/2 weight class as WebKit does")
  func facesByWeightClass() {
    // Hiragino Sans W3 has weight trait 0 but usWeightClass 300, so CSS 400 is W4.
    #expect(Self.postScriptName(Self.resolve("'Hiragino Sans'")) == "HiraginoSans-W4")
    #expect(Self.postScriptName(Self.resolve("'Hiragino Sans'", weight: 300)) == "HiraginoSans-W3")
    #expect(
      Self.postScriptName(Self.resolve("\"Helvetica Neue\"", weight: 600)) == "HelveticaNeue-Bold")
    #expect(
      Self.postScriptName(Self.resolve("Helvetica Neue", weight: 500)) == "HelveticaNeue-Medium")
    #expect(
      Self.postScriptName(Self.resolve("Helvetica Neue", italic: true)) == "HelveticaNeue-Italic")
  }

  @Test("LUB-1072: Web Widget sets the system font's weight axis to the CSS weight")
  func systemFontWeightAxis() {
    // WebKit's preparePlatformFont applies the CSS weight itself, not the named instance's (H211).
    for weight: UInt16 in [300, 400, 700] {
      let variation =
        CTFontCopyVariation(Self.resolve("system-ui", weight: weight)) as? [Int: Double]
      // Core Text leaves out an axis at its default, regular's 400.
      #expect(variation?[0x7767_6874] ?? 400 == Double(weight))
    }
  }

  @Test("LUB-1072: Web Widget generic families follow WebKit's defaults")
  func genericFamilies() {
    #expect(Self.familyName(Self.resolve("sans-serif")) == "Helvetica")
    #expect(Self.familyName(Self.resolve("serif")) == "Times")
    #expect(Self.familyName(Self.resolve("monospace")) == "Courier")
    #expect(Self.familyName(Self.resolve("system-ui")).hasPrefix("."))
    // ui-monospace is the system font's monospaced design, as WebKit makes it (H223).
    #expect(Self.familyName(Self.resolve("ui-monospace")) == ".AppleSystemUIFontMonospaced")
    // ui-serif and ui-rounded are its serif and rounded designs (H224).
    #expect(Self.familyName(Self.resolve("ui-serif")) == ".AppleSystemUIFontSerif")
    #expect(Self.familyName(Self.resolve("ui-rounded")) == ".AppleSystemUIFontRounded")
    #expect(
      CTFontGetSymbolicTraits(Self.resolve("ui-monospace", weight: 700)).contains(.traitBold))
    #expect(Self.familyName(Self.resolve("\"No Such Family\", sans-serif")) == "Helvetica")
    // With no installed family and no generic family, the standard family is used.
    #expect(Self.familyName(Self.resolve("\"No Such Family\"")) == "Times")
    #expect(Self.familyName(Self.resolve("")) == "Times")
  }

  @Test("LUB-1072: Web Widget family names match case-insensitively and by localized name")
  func familyNames() {
    #expect(Self.familyName(Self.resolve("helvetica neue")) == "Helvetica Neue")
    #expect(Self.familyName(Self.resolve("ヒラギノ角ゴシック")) == "Hiragino Sans")
  }
}

/// Synthetic bold and oblique as WebKit draws them, on fonts installed with macOS.
@Suite(.tags(.medium))
struct WebWidgetFontSynthesisIntegrationTestSuite {
  private typealias Rasterizer = WebWidgetTextRasterizer

  private static func synthesis(
    _ family: String, weight: UInt16 = 400, italic: Bool = false, size: CGFloat = 72
  ) -> (font: CTFont, synthesis: Rasterizer.Synthesis) {
    let resolved = Rasterizer.resolve(family: family, size: size, weight: weight, italic: italic)
    return (
      resolved.font,
      Rasterizer.Synthesis(
        weight: weight, italic: italic, systemCascade: resolved.systemCascade)
    )
  }

  @Test("LUB-1072: Web Widget synthesizes only faces a family lacks")
  func synthesizedFaces() {
    let chalkduster = Self.synthesis("Chalkduster", weight: 700)
    #expect(chalkduster.synthesis.bold(chalkduster.font))
    #expect(!chalkduster.synthesis.oblique(chalkduster.font))
    let chalkdusterSemibold = Self.synthesis("Chalkduster", weight: 600)
    #expect(chalkdusterSemibold.synthesis.bold(chalkdusterSemibold.font))
    let chalkdusterMedium = Self.synthesis("Chalkduster", weight: 500)
    #expect(!chalkdusterMedium.synthesis.bold(chalkdusterMedium.font))
    let helveticaNeue = Self.synthesis("Helvetica Neue", weight: 700, italic: true)
    #expect(!helveticaNeue.synthesis.bold(helveticaNeue.font))
    #expect(!helveticaNeue.synthesis.oblique(helveticaNeue.font))
    let hiragino = Self.synthesis("Hiragino Sans", italic: true)
    #expect(hiragino.synthesis.oblique(hiragino.font))
    // The system font has real bold and italic faces, but its fallbacks are synthesized like
    // any other font's: WebKit slants a Japanese fallback of italic system-ui.
    let system = Self.synthesis("system-ui", weight: 700, italic: true)
    #expect(!system.synthesis.bold(system.font))
    #expect(!system.synthesis.oblique(system.font))
    let japanese = CTFontCreateForString(
      system.font, "文字" as CFString, CFRange(location: 0, length: 2))
    #expect(system.synthesis.oblique(japanese))
    // Apple Color Emoji is never synthesized, nor is the variant the system font falls back to.
    let emojiFont = CTFontCreateWithName("Apple Color Emoji" as CFString, 72, nil)
    #expect(!system.synthesis.bold(emojiFont))
    #expect(!system.synthesis.oblique(emojiFont))
    let systemEmoji = CTFontCreateForString(
      system.font, "😀" as CFString, CFRange(location: 0, length: 2))
    #expect(!system.synthesis.bold(systemEmoji))
    #expect(!system.synthesis.oblique(systemEmoji))
  }

  @Test("LUB-1072: Web Widget never emboldens the system font's cascade list")
  func systemCascadeBold() {
    // WebKit expands system-ui into the fonts of the system font's cascade list and never
    // synthesizes bold for them: Apple Symbols, which covers Runic, stays as it is. A font
    // outside the list comes from the system fallback and is emboldened.
    let system = Self.synthesis("system-ui", weight: 700)
    let runic = CTFontCreateForString(
      system.font, "ᚠ" as CFString, CFRange(location: 0, length: 1))
    #expect(CTFontCopyPostScriptName(runic) as String == "AppleSymbols")
    #expect(!system.synthesis.bold(runic))
    let tifinagh = CTFontCreateForString(
      system.font, "ⵜ" as CFString, CFRange(location: 0, length: 1))
    #expect(!system.synthesis.systemCascade.contains(CTFontCopyPostScriptName(tifinagh) as String))
    #expect(system.synthesis.bold(tifinagh))
    // Oblique is still synthesized for the cascade list.
    let italic = Self.synthesis("system-ui", weight: 700, italic: true)
    #expect(italic.synthesis.oblique(runic))
    // Under any other family, the same fallback is emboldened.
    let chalkduster = Self.synthesis("Chalkduster", weight: 700)
    #expect(chalkduster.synthesis.systemCascade.isEmpty)
    #expect(chalkduster.synthesis.bold(runic))
  }

  /// The ink bounds of `text` drawn with `Rasterizer.draw` at x 20 on a baseline at y 40, or,
  /// with `impressions`, drawn unsynthesized at those multiples of the font size / 36.
  private static func ink(
    _ text: String, family: String, weight: UInt16 = 400, italic: Bool = false,
    impressions: [CGFloat]? = nil
  ) throws -> (minX: Int, maxX: Int, count: Int, topRowMinX: Int, total: Int) {
    let (font, synthesis) = Self.synthesis(family, weight: weight, italic: italic)
    let width = 400
    let height = 140
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: text,
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): font,
          NSAttributedString.Key(kCTForegroundColorAttributeName as String):
            CGColor(gray: 1, alpha: 1),
        ]))
    if let impressions {
      for impression in impressions {
        Rasterizer.draw(
          line, in: context, at: CGPoint(x: 20 + impression * CTFontGetSize(font) / 36, y: 40),
          synthesis: Rasterizer.Synthesis(weight: 400, italic: false))
      }
    } else {
      Rasterizer.draw(line, in: context, at: CGPoint(x: 20, y: 40), synthesis: synthesis)
    }
    let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    var minX = width
    var maxX = -1
    var count = 0
    var topRow: Int?
    var topRowMinX = width
    var total = 0
    // Rows run from the top of the image.
    for y in 0..<height {
      for x in 0..<width { total += Int(pixels[y * width + x]) }
      for x in 0..<width where pixels[y * width + x] > 127 {
        minX = min(minX, x)
        maxX = max(maxX, x)
        count += 1
        if topRow == nil { topRow = y }
        if topRow == y { topRowMinX = min(topRowMinX, x) }
      }
    }
    return (minX, maxX, count, topRowMinX, total)
  }

  @Test("LUB-1072: Web Widget synthetic bold spreads impressions over size / 36 to the right")
  func syntheticBoldDrawing() throws {
    let regular = try Self.ink("Il", family: "Chalkduster")
    let bold = try Self.ink("Il", family: "Chalkduster", weight: 700)
    // 72 / 36 = 2 pixels wider on the right, same left edge, more ink.
    #expect(bold.minX == regular.minX)
    #expect(bold.maxX == regular.maxX + 2)
    #expect(bold.count > regular.count)
    // As in the WebKit in macOS, the run is drawn at 0, 1/2 (twice) and 1 of the offset.
    let expected = try Self.ink(
      "Il", family: "Chalkduster", impressions: Rasterizer.syntheticBoldImpressions)
    #expect(bold.total == expected.total)
    // Thin strokes show the middle impressions: they darken the overlap that two impressions
    // leave lighter.
    let thin = try Self.ink("ᚠᚢᚦ", family: "Apple Symbols", weight: 700)
    let twoImpressions = try Self.ink("ᚠᚢᚦ", family: "Apple Symbols", impressions: [0, 1])
    #expect(thin.total > twoImpressions.total)
    // The same fallback of bold system-ui is drawn once, as WebKit does.
    let systemRegular = try Self.ink("ᚠᚢᚦ", family: "system-ui")
    let systemBold = try Self.ink("ᚠᚢᚦ", family: "system-ui", weight: 700)
    #expect(systemBold.total == systemRegular.total)
  }

  @Test("LUB-1072: Web Widget synthetic oblique skews glyphs by 14 degrees")
  func syntheticObliqueDrawing() throws {
    let upright = try Self.ink("l", family: "Hiragino Sans")
    let oblique = try Self.ink("l", family: "Hiragino Sans", italic: true)
    // The bottom stays on the baseline; the top of the stem leans right by about
    // tan(14°) × its height above the baseline.
    let shift = oblique.topRowMinX - upright.topRowMinX
    #expect(shift >= 10 && shift <= 16, "top shifted by \(shift)")
    #expect(abs(oblique.minX - upright.minX) <= 1)
  }

  /// One step of Core Graphics' text compositing in 8 bits, as `webWidgetCompositeText` does it:
  /// coverage `a` of a color with straight components `source` and alpha `alpha` over the
  /// premultiplied destination `d`. `black` is whether the color is opaque black.
  static func compositeText(
    _ d: Int, source: Int, alpha: Int, coverage a: Int, black: Bool = false
  ) -> Int {
    guard a > 0 else { return d }
    if alpha == 255, black { return (source * a + d * (255 - a)) / 255 }
    if alpha == 255 {
      func divide(_ n: Int) -> Int { n + (n >> 8) + 1 }
      return (divide(source * a) + divide(d * (255 - a))) >> 8
    }
    let premultiplied = (source * alpha + 127) / 255
    let e = (a * alpha + 127) / 255
    return (premultiplied * a + 127) / 255 + (d * (255 - e) + 127) / 255
  }

  @Test("LUB-1072: Web Widget composites text in Core Graphics' arithmetic for every 8-bit input")
  func textCompositingArithmetic() throws {
    // Core Graphics composites a glyph as it fills a color through a mask. An 8-bit gray image
    // holding every coverage on each row, filled over rows of every destination level, checks
    // `compositeText` exhaustively. Opaque colors other than black round up where an exact
    // division would leave 254 / 255, so c = 0 rounds differently in blue than in black.
    var mask = [UInt8](repeating: 0, count: 256 * 256)
    for row in 0..<256 {
      for column in 0..<256 { mask[row * 256 + column] = UInt8(column) }
    }
    let provider = try #require(CGDataProvider(data: Data(mask) as CFData))
    let image = try #require(
      CGImage(
        width: 256, height: 256, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    for color in [
      (0, 0, 0, 255), (255, 255, 255, 255), (0, 0, 255, 255), (220, 20, 60, 255),
      (128, 128, 128, 255), (10, 200, 90, 255), (220, 20, 60, 153), (255, 220, 0, 179),
      (0, 0, 0, 77),
    ] {
      let context = try #require(
        CGContext(
          data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 256 * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue))
      let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
      for row in 0..<256 {
        for column in 0..<256 {
          let index = (row * 256 + column) * 4
          (pixels[index], pixels[index + 1], pixels[index + 2]) = (
            UInt8(row), UInt8(row), UInt8(row)
          )
          pixels[index + 3] = 255
        }
      }
      context.clip(to: CGRect(x: 0, y: 0, width: 256, height: 256), mask: image)
      context.setFillColor(
        CGColor(
          srgbRed: CGFloat(color.0) / 255, green: CGFloat(color.1) / 255,
          blue: CGFloat(color.2) / 255, alpha: CGFloat(color.3) / 255))
      context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
      let source = [color.0, color.1, color.2]
      var mismatches = 0
      for row in 0..<256 {
        for coverage in 0..<256 {
          for channel in 0..<3 {
            let expected = Self.compositeText(
              row, source: source[channel], alpha: color.3, coverage: coverage,
              black: source == [0, 0, 0])
            if expected != Int(pixels[(row * 256 + coverage) * 4 + channel]) { mismatches += 1 }
          }
        }
      }
      #expect(mismatches == 0, "\(color): \(mismatches)")
    }
  }

  /// Draws `text` at 2x on a baseline at (10.3, 20) both ways and counts the channels that
  /// differ: as WebKit draws it, into an opaque RGBA page of `background`, and as LDTX does,
  /// into coverage slices filled with the opaque `color`, composited over `background` with
  /// `compositeText` one slice at a time.
  private static func compositingMismatches(
    _ text: String, family: String, size: CGFloat, weight: UInt16,
    color: (Int, Int, Int, Int), background: (Int, Int, Int)
  ) throws -> (mismatches: Int, ink: Int) {
    let (font, synthesis) = Self.synthesis(family, weight: weight, size: size)
    let width = 480
    let height = 100
    func srgb(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> CGColor {
      CGColor(
        srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255,
        alpha: CGFloat(a) / 255)
    }
    func line(_ color: CGColor) -> CTLine {
      CTLineCreateWithAttributedString(
        NSAttributedString(
          string: text,
          attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
          ]))
    }
    let origin = CGPoint(x: 10.3, y: 20)
    let page = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    page.setFillColor(srgb(background.0, background.1, background.2, 255))
    page.fill(CGRect(x: 0, y: 0, width: width, height: height))
    page.scaleBy(x: 2, y: 2)
    Rasterizer.draw(
      line(srgb(color.0, color.1, color.2, color.3)), in: page, at: origin, synthesis: synthesis)
    let opaque = srgb(color.0, color.1, color.2, 255)
    let layers = Rasterizer.Layers(
      width: width, height: height, transform: CGAffineTransform(scaleX: 2, y: 2), fill: opaque)
    Rasterizer.draw(line(opaque), in: layers, at: origin, synthesis: synthesis)
    let slices = layers.coverage()
    let pixels = try #require(page.data).assumingMemoryBound(to: UInt8.self)
    let source = [color.0, color.1, color.2]
    let destination = [background.0, background.1, background.2]
    var mismatches = 0
    var ink = 0
    for index in 0..<width * height {
      let coverage = slices.map { Int($0[index]) }
      ink += coverage.first ?? 0
      for channel in 0..<3 {
        let composited = coverage.reduce(destination[channel]) {
          Self.compositeText(
            $0, source: source[channel], alpha: color.3, coverage: $1,
            black: source == [0, 0, 0])
        }
        if composited != Int(pixels[index * 4 + channel]) { mismatches += 1 }
      }
    }
    return (mismatches, ink)
  }

  @Test("LUB-1072: Web Widget composites text coverage as Core Graphics draws text on a page")
  func textCompositing() throws {
    // Regular and synthetic bold text, light and dark, opaque and translucent, over light and
    // dark pages. The serifs of Times' "m" and "i" touch, so their glyphs overlap.
    for (text, family, size, weight) in [
      ("Illuminate", "system-ui", 12, 400), ("Illuminate", "Chalkduster", 18, 700),
      ("Illuminate", "Hiragino Sans", 32, 400), ("Illuminate", "Times", 20, 400),
    ] as [(String, String, CGFloat, UInt16)] {
      for (color, background) in [
        ((0, 0, 0, 255), (255, 255, 255)), ((255, 255, 255, 255), (0, 0, 0)),
        ((220, 20, 60, 255), (100, 100, 100)), ((255, 220, 0, 255), (20, 40, 120)),
        ((220, 20, 60, 153), (20, 40, 120)), ((255, 220, 0, 179), (20, 40, 120)),
      ] as [((Int, Int, Int, Int), (Int, Int, Int))] {
        let result = try Self.compositingMismatches(
          text, family: family, size: size, weight: weight, color: color,
          background: background)
        #expect(result.ink > 0)
        #expect(
          result.mismatches == 0,
          "\(family) \(size) \(color) over \(background): \(result.mismatches)")
      }
    }
  }

  @Test(
    "LUB-1072: Web Widget draws coverage in the text color, as font smoothing thickens light text")
  func coverageFollowsTextColor() throws {
    func ink(_ color: (Int, Int, Int, Int)) throws -> Int {
      try Self.compositingMismatches(
        "Illuminate", family: "system-ui", size: 12, weight: 400, color: color,
        background: (0, 0, 0)
      ).ink
    }
    #expect(try ink((255, 255, 255, 255)) > ink((0, 0, 0, 255)))
  }

  /// The RGBA pixels of 😀 in Apple Color Emoji at 32px on a baseline at (20.375, 40), drawn by
  /// `drawing`.
  private static func emojiPixels(_ drawing: (CTLine, CGContext, CGPoint) -> Void) throws
    -> [UInt8]
  {
    let font = CTFontCreateWithName("Apple Color Emoji" as CFString, 32, nil)
    let width = 80
    let height = 60
    let context = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: "\u{1F600}",
        attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
    drawing(line, context, CGPoint(x: 20.375, y: 40))
    let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: pixels, count: width * height * 4))
  }

  @Test("LUB-1072: Web Widget draws color bitmap glyphs at fractional positions as WebKit does")
  func colorBitmapDrawing() throws {
    let ours = try Self.emojiPixels { line, context, origin in
      Rasterizer.draw(
        line, in: context, at: origin, synthesis: Rasterizer.Synthesis(weight: 400, italic: false))
    }
    // WebKit draws glyphs with CTFontDrawGlyphs at their positions in the line.
    let webKit = try Self.emojiPixels { line, context, origin in
      for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName as String]
        let count = CTRunGetGlyphCount(run)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = [CGPoint](repeating: .zero, count: count)
        CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
        CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
        let placed = positions.map { CGPoint(x: $0.x + origin.x, y: $0.y + origin.y) }
        CTFontDrawGlyphs(font as! CTFont, glyphs, placed, count, context)
      }
    }
    // A fractional translation in the text matrix resamples the bitmap.
    let translated = try Self.emojiPixels { line, context, origin in
      context.textMatrix = CGAffineTransform(translationX: origin.x, y: origin.y)
      for run in CTLineGetGlyphRuns(line) as! [CTRun] {
        CTRunDraw(run, context, CFRange(location: 0, length: 0))
      }
    }
    #expect(ours.contains { $0 != 0 })
    #expect(ours == webKit)
    #expect(translated != webKit)
  }
}

/// Where Web Widget lines and clusters are placed, so their pixels land where WebKit's do.
@Suite(.tags(.medium))
struct WebWidgetTextPlacementIntegrationTestSuite {
  private typealias Rasterizer = WebWidgetTextRasterizer

  /// CoreText's offset of each character of `text` in `font`, plus `extra` per preceding glyph.
  private static func laidOut(_ text: String, font: CTFont, extra: Float = 0) -> [Float] {
    let line = CTLineCreateWithAttributedString(
      NSAttributedString(
        string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
    let run = (CTLineGetGlyphRuns(line) as! [CTRun])[0]
    var positions = [CGPoint](repeating: .zero, count: CTRunGetGlyphCount(run))
    CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
    return positions.enumerated().map { Float($0.element.x) + Float($0.offset) * extra }
  }

  private static func offsets(
    _ text: String, font: CTFont, captured: [Float], synthesis: Rasterizer.Synthesis
  ) -> [Float] {
    Rasterizer.clusterOffsets(
      text: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font],
      lengths: Array(repeating: 1, count: captured.count), captured: captured,
      synthesis: synthesis)
  }

  @Test("LUB-1072: Web Widget recovers fractional cluster offsets that WebKit floors")
  func clusterOffsetsRecoverFractions() {
    let font = CTFontCreateWithName("Chalkduster" as CFString, 32, nil)
    let regular = Rasterizer.Synthesis(weight: 400, italic: false)
    let exact = Self.laidOut("Illuminate", font: font)
    // WebKit's client rects floor each offset to a whole CSS pixel.
    #expect(
      Self.offsets(
        "Illuminate", font: font, captured: exact.map { $0.rounded(.down) }, synthesis: regular)
        == exact)
    // Synthetic bold widens every advance by size / 36.
    let bold = Rasterizer.Synthesis(weight: 700, italic: false)
    let widened = Self.laidOut("Illuminate", font: font, extra: 32 / 36)
    let result = Self.offsets(
      "Illuminate", font: font, captured: widened.map { $0.rounded(.down) }, synthesis: bold)
    #expect(zip(result, widened).allSatisfy { abs($0 - $1) < 1e-3 })
    // Where WebKit's layout differs from CoreText's, WebKit's offset is kept.
    var spaced = exact.map { $0.rounded(.down) }
    spaced[3] += 5
    #expect(
      Self.offsets("Illuminate", font: font, captured: spaced, synthesis: regular)[3] == spaced[3])
  }

  @Test("Web Widget drops the kerning after a space, as WebKit does")
  func clusterOffsetsDropKerningAfterSpace() throws {
    let font = CTFontCreateWithName("Chalkduster" as CFString, 24, nil)
    let bold = Rasterizer.Synthesis(weight: 700, italic: false)
    let kerned = Self.laidOut("1 AVA", font: font, extra: 24 / 36)
    var space = CGSize.zero
    var glyph = try #require(Self.glyph(" ", font: font))
    CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &space, 1)
    // CoreText kerns the space and "A"; WebKit gives the space its own advance instead, and keeps
    // the kerning of "AVA".
    let kerning = Float(space.width) - (kerned[2] - kerned[1] - 24 / 36)
    #expect(kerning > 1)
    let expected = kerned.enumerated().map { $0.offset >= 2 ? $0.element + kerning : $0.element }
    let result = Self.offsets(
      "1 AVA", font: font, captured: expected.map { $0.rounded(.down) }, synthesis: bold)
    #expect(zip(result, expected).allSatisfy { abs($0 - $1) < 1e-3 }, "\(result) \(expected)")
  }

  private static func glyph(_ character: Character, font: CTFont) -> CGGlyph? {
    var units = Array(String(character).utf16)
    var glyphs = [CGGlyph](repeating: 0, count: units.count)
    guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) else { return nil }
    return glyphs[0]
  }

  @Test("LUB-1072: Web Widget aligns lines to target pixels only when drawn one to one")
  func pixelPhase() {
    var item = LDTXWebWidgetItem()
    item.m = (1, 0, 0, 1, 0, 0)
    item.x = 8.296875
    item.y = 1.5
    // At 2x, the line starts 0.59375 into a target pixel and on a pixel edge vertically.
    #expect(Rasterizer.pixelPhase(item: item, scale: 2, targetScale: 2) == (608, 0))
    // The item's translation counts too.
    item.m = (1, 0, 0, 1, 0.25, 0)
    #expect(Rasterizer.pixelPhase(item: item, scale: 2, targetScale: 2) == (96, 0))
    // Rotated or resampled lines are not aligned.
    item.m = (0, 1, -1, 0, 0, 0)
    #expect(Rasterizer.pixelPhase(item: item, scale: 2, targetScale: 2) == (0, 0))
    item.m = (1, 0, 0, 1, 0, 0)
    #expect(Rasterizer.pixelPhase(item: item, scale: 2, targetScale: 1.5) == (0, 0))
  }

  @Test("LUB-1072: Web Widget takes typeset clusters' glyphs from the whole line's layout")
  func clusterRunsMatchClustersLaidOutAlone() {
    let font = CTFontCreateUIFontForLanguage(.system, 18, nil)!
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font
    ]
    let synthesis = Rasterizer.Synthesis(weight: 400, italic: false)
    for text in ["Hi 😀👍🏽❤️🇯🇵 ok", "e\u{301}cole AVA To", "文字 abc 한국어"] {
      var ranges: [Range<Int>] = []
      var start = 0
      for cluster in text {
        let length = String(cluster).utf16.count
        if !cluster.isWhitespace { ranges.append(start..<start + length) }
        start += length
      }
      let whole = CTLineCreateWithAttributedString(
        NSAttributedString(string: text, attributes: attributes))
      let taken = Rasterizer.clusterRuns(of: whole, ranges: ranges, synthesis: synthesis)
      let units = Array(text.utf16)
      for (range, runs) in zip(ranges, taken) {
        let alone = Rasterizer.runs(
          of: CTLineCreateWithAttributedString(
            NSAttributedString(
              string: String(decoding: units[range], as: UTF16.self), attributes: attributes)),
          synthesis: synthesis)
        #expect(runs.map(\.glyphs) == alone.map(\.glyphs))
        #expect(
          zip(runs.flatMap(\.positions), alone.flatMap(\.positions)).allSatisfy {
            abs($0.x - $1.x) < 1e-3 && abs($0.y - $1.y) < 1e-3
          })
      }
    }
  }

  @Test("LUB-1072: Web Widget tells white space clusters as Character does")
  func whitespaceClustersMatchCharacter() {
    var clusters = (0..<0x80).map { String(UnicodeScalar(UInt8($0))) }
    clusters += [" \t", "\u{a0}", "\u{3000}", "\u{2003}", "\u{85}", "a b", "文", "😀", "e\u{301}"]
    for cluster in clusters {
      #expect(
        Rasterizer.isWhitespace(ArraySlice(cluster.utf16)) == cluster.allSatisfy(\.isWhitespace),
        "\(cluster.unicodeScalars.map { $0.value })")
    }
  }
}
