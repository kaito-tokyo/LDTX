// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import LDTXProgramRuntime
import LDTXWebWidget
import Metal
import WebKit
import XCTest

/// Compares the Web Widget canvas with WebKit's own pixels at 2x, row by row, over a corpus of
/// text: fonts, sizes, synthetic bold and oblique, fallbacks, emoji, and opaque and translucent
/// colors over light, dark and colored pages; and of boxes and images, square and rounded, with
/// and without borders. It is the yardstick for drawing text as WebKit
/// does (docs/web-widget.md, Verification).
///
/// It runs only when `LDTX_WEB_WIDGET_PIXEL_COMPARISON` is set, through xcodebuild as
/// `TEST_RUNNER_LDTX_WEB_WIDGET_PIXEL_COMPARISON`: WebKit's pixels depend on the macOS release
/// and its fonts. It attaches `report.tsv`, `diffs.tsv` and the RGB of each row that differs,
/// from both sides, to the result bundle: the sandboxed app host can't write outside its
/// container. A row must match WebKit exactly unless `baseline` lists it,
/// and then by no more than listed; a row that does better than its baseline fails too, so the
/// baseline is tightened in the change that improves it.
@MainActor
final class WebWidgetPixelComparisonHostedTests: XCTestCase {
  nonisolated static let width = 640
  nonisolated static let rowHeight = 56
  nonisolated static let scale = 2
  /// Rows drawn on one page: 8 rows of 112 target pixels, 896 in all (H57).
  nonisolated static let rowsPerPage = 8

  /// Rows that don't match WebKit yet: the largest channel difference and the pixels that differ.
  static let baseline: [String: (maximum: Int, pixels: Int)] = [
    // One pixel of a synthetic bold oblique "3" in Chalkduster.
    "chalk24bi-white-black": (2, 1), "chalk24bi-red-gray": (1, 1),
    "chalk24bi-yellow-blue": (1, 1), "chalk24bi-redA-blue": (2, 2),
    "chalk24bi-whiteA-gray": (1, 2), "latinbi-chalk": (2, 1), "latinbi-chalk-x3": (2, 1),
    // Rotations, covered by about their exact area (H61, H62, H65, H66).
    // Three pixels where a translucent border's corner under a translation meets its edges (H59).
    "xf-round-border-translucent": (1, 3),
    // Four corner pixels of a translucent square border under a translation (H64).
    "xf-translate-border-translucent": (1, 4),
    // Images under a translation or scale, whose edge pixels Core Graphics covers by a rule
    // that differs between left and bottom edges and isn't modeled yet (H60).
    "xf-img-translate": (1, 121), "xf-img-scale": (1, 227), "xf-img-round-translate": (1, 149),
    "xf-img-round-scale": (1, 152),
    // A rotated box, filled by Core Graphics, whose top edge WebKit covers a level more at a
    // dozen pixels (H170).
    "xf-rotate-box": (1, 12),
    // Rotated borders filled by Core Graphics: an opaque square one's outer edge a few levels
    // lighter, composited from a texture, and a rounded one's a level off at a pixel or two
    // (H172).
    "xf-rotate-border": (3, 331),
    "xf-rotate-round-border": (1, 2), "xf-rotate-round-border-translucent": (1, 1),
    // An image under a rotation, drawn by Core Graphics, a level off at a pixel (H173).
    "xf-img-rotate": (1, 1),
    // Text under a scale or rotation, rasterized under its transform (H71, H72, H73).
    // Their phase in 1/1024 target pixels lands a skewed line exactly (H115).
    "xf-text-scale": (12, 16),
    // Color glyphs under a rotation, whose bitmaps Core Graphics resamples differently (H75).
    "xf-emoji-rotate": (38, 168),
    // An overflow clip under a rotation, cut in the item's own coordinates, at the rotated box's
    // edges (H96).
    "xf-clip-rotate": (5, 39),
    // Double borders as two borders (H87); square ones match once their seams are painted as
    // WebKit's mitered sides leave them (H120).
    "css-double-round": (1, 5),
    // A smooth gradient inside a border, which WebKit paints through a pattern of a strip one CSS
    // pixel deep, dithered otherwise than Core Graphics dithers it (H113, H123).
    "gradient-border": (2, 6440),
    // A radial gradient inside a border, which WebKit paints through a pattern of the padding box,
    // dithered otherwise (H124).
    "gradient-radial-border": (3, 5863),
    // A conic gradient, a pixel of whose seam differs by a level (H125).
    "gradient-conic-from": (1, 1),
    // Conic gradients under rotation, drawn in the target's pixels, a pixel of each at a level
    // (H133, H167).
    "gradient-conic-rotate": (1, 1), "gradient-conic-translucent-rotate": (1, 1),
    // A rotated rounded gradient, a few of whose edge values differ by a level (H135).
    "gradient-round-rotate": (1, 33),
    // A repeating conic gradient, two scattered values of which differ by a level (H129).
    "gradient-repeating-conic": (1, 2),
    // A repeating gradient of translucent stops, a value of which differs by a level (H127).
    "gradient-repeating-translucent": (1, 1),
    // Blurred shadows, whose template Core Graphics scales a level or so otherwise than WebKit's
    // drawing of it does at the joins of its pixels (H114).
    "css-shadow": (2, 771), "shadow-small": (1, 80), "shadow-spread": (3, 1601),
    "shadow-hole": (1, 208), "shadow-translate": (1, 200), "shadow-multiple": (3, 929),
    // Rounded ones, whose template Core Graphics fills with their corners (H118).
    "shadow-round": (1, 184), "shadow-round-corners": (2, 204), "shadow-round-small": (1, 64),
    "shadow-round-hole": (1, 160),
    // Blurred shadows mixed with ones without blur (H119).
    "shadow-mixed": (1, 200), "shadow-round-mixed": (1, 184),
    // Decorations under a scale or a rotation, whose lines match once their origins go into the
    // map (H117, H122) and rotated lines are filled by Core Graphics (H170), leaving the scaled
    // text's edges and a level on the rotated text.
    "xf-decorations-scale": (11, 12), "xf-decorations-rotate": (1, 51),
    // A disc list marker in the system font at 21 pixels, within a 64th of a pixel of WebKit's
    // (H144, H169).
    "list-disc-sys-21": (4, 45),
    // Boxes under a blur filter, a level or two of whose blurred edges differ (H145).
    "survey-filter-blur": (1, 36), "filter-blur-small": (1, 412), "filter-blur-large": (2, 1962),
    "filter-blur-offset": (1, 208),
    // Underlines skipping descenders' ink, a level off at the gaps' edges (H156).
    "underline-skip-helvetica": (1, 42), "underline-skip-times": (1, 48),
    "underline-skip-times-thin": (1, 36), "underline-skip-double": (1, 72),
    "underline-skip-dotted": (1, 20), "underline-skip-dashed": (1, 24),
    // Wavy underlines, a level off at a few pixels that vary from run to run (H155, H180).
    "wavy-underline-20": (1, 4), "wavy-underline-32": (1, 5), "wavy-underline-descenders": (1, 3),
    // Rounded borders of four colors, a level off at a pixel or three (H154).
    "border-round-colors-wide": (1, 3), "border-round-colors-thin": (1, 1),
    // Rounded borders whose neighbors share a color, a level off at a pixel or three (H161).
    "border-round-shared": (1, 3), "border-round-inset": (1, 1),
    // Stroked text, a few levels off where a thin stroke's sides meet (H153).
    "text-stroke-wide": (2, 56), "text-stroke-thin": (1, 244),
    // Blurred inset shadows over a background, a level or three off where the template is
    // scaled (H152).
    "inset-shadow-blur-offset": (3, 3184), "survey-inset-shadow-blur": (1, 1652),
    // The Gaussian fit of H145 under a drop shadow (H151).
    "drop-shadow-large": (2, 4388), "drop-shadow-small": (1, 163),
    "survey-border-round-colors": (1, 1),
    "survey-drop-shadow": (1, 244),
    "survey-text-stroke": (1, 119),
    // Background images in tiles, a level or two off WebKit's resampling, which no Core Graphics
    // bitmap drawing reproduces, tiled or not (H181, H200).
    "background-checker": (2, 2296), "background-checker-small": (1, 1800),
    // A fifth survey's features the capture doesn't send yet (H203); the sized gradient is sent a
    // tile an item, whose dither differs from WebKit's tile, drawn in an IOSurface (H204).
    "survey-gradient-size": (4, 7728),
    // A rounded dashed border's corner pixels that two sides' strokes share, accumulated in one
    // texture before it is composited rather than blended over the page in turn (H208).
    "survey-dashed-radius": (1, 4),
    // Rounded dotted borders, edge pixels a level off where the stroke's texture is composited
    // over the page rather than blended into it (H209).
    "dotted-radius": (1, 8), "dotted-radius-wide": (1, 1),
    // A blurred shadow under elliptical corners, its tail a level off as circular ones' are
    // (H210, H212).
    "survey-shadow-elliptical": (1, 104),
    // A rounded border with only a left side, its fringe where the inner and outer corners
    // meet stronger than WebKit's (H217).
    "survey-border-left-round": (35, 68),
    // A rounded border of two uneven sides, its corner fringe and seam apart from WebKit's
    // (H218, H222).
    "survey-ring-two-sides": (58, 121),
    // A blurred shadow with negative spread, a level of tail in its bottom rows that WebKit's
    // lacks (H225).
    "survey-shadow-negative-spread": (1, 208),
    // A rounded dashed outline, within a level of WebKit at edge pixels as a dashed border is
    // (H208, H221).
    "survey-outline-dashed-round": (1, 6),
    // SVG rectangles as boxes, unsnapped by a translation (H185, H186).
    "svg-rect": (1, 1),
    // SVG strokes as borders, a level off where WebKit fills and then strokes (H191).
    "survey-svg-stroke": (1, 36), "svg-stroke-shapes": (1, 24),
  ]

  struct Row {
    var name: String
    var style: String
    var background: (Int, Int, Int)
    var text: String
  }

  static var rows: [Row] {
    let text = "Illuminate 123 文字"
    let fonts = [
      ("sys12", "400 12px system-ui"), ("sys14b", "700 14px system-ui"),
      ("sys18", "400 18px system-ui"), ("sys32", "400 32px system-ui"),
      ("helv16", "400 16px Helvetica"), ("times20", "400 20px Times"),
      ("hirag14", "400 14px \"Hiragino Sans\""), ("hiragi24", "italic 400 24px \"Hiragino Sans\""),
      ("mincho20", "400 20px \"Hiragino Mincho ProN\""), ("chalk18b", "700 18px Chalkduster"),
      ("chalk32b", "700 32px Chalkduster"), ("chalk24bi", "italic 700 24px Chalkduster"),
      ("sys48", "400 48px system-ui"), ("times24i", "italic 400 24px Times"),
      ("hirag24b", "700 24px \"Hiragino Sans\""),
    ]
    let paints = [
      ("black-white", "rgb(0,0,0)", (255, 255, 255)),
      ("white-black", "rgb(255,255,255)", (0, 0, 0)),
      ("red-gray", "rgb(220,20,60)", (100, 100, 100)),
      ("yellow-blue", "rgb(255,220,0)", (20, 40, 120)),
      ("redA-blue", "rgba(220,20,60,0.6)", (20, 40, 120)),
      ("whiteA-gray", "rgba(255,255,255,0.45)", (100, 100, 100)),
    ]
    var rows: [Row] = []
    for (font, style) in fonts {
      for (paint, color, background) in paints {
        rows.append(
          Row(
            name: "\(font)-\(paint)", style: "font: \(style);color:\(color)",
            background: background, text: text))
      }
    }
    for alpha in ["0.7", "0.5", "0.3", "0.1"] {
      rows.append(
        Row(
          name: "chalk32b-yellow-\(alpha)-blue",
          style: "font: 700 32px Chalkduster;color:rgba(255,220,0,\(alpha))",
          background: (20, 40, 120), text: text))
    }
    for (name, family, sample) in [
      ("cjkbi-chalk", "Chalkduster", "文字漢字永東京 あいう"),
      ("cjkbi-hira", "\"Hiragino Sans\"", "文字漢字永東京 あいう"),
      ("latinbi-chalk", "Chalkduster", "Illuminate 123 AVA"),
    ] {
      let white = "color:rgb(255,255,255)"
      rows.append(
        Row(
          name: name, style: "font: italic 700 24px \(family);\(white)", background: (0, 0, 0),
          text: sample))
      rows.append(
        Row(
          name: name + "-x3", style: "font: italic 700 24px \(family);\(white);padding-left:3px",
          background: (0, 0, 0), text: sample))
      rows.append(
        Row(
          name: name + "-up", style: "font: 700 24px \(family);\(white)", background: (0, 0, 0),
          text: sample))
    }
    rows.append(
      Row(
        name: "emoji-white", style: "font: 400 24px system-ui;color:rgb(0,0,0)",
        background: (255, 255, 255), text: "Hi 😀👍🏽❤️🇯🇵 ok"))
    rows.append(
      Row(
        name: "tifinagh-gray", style: "font: 700 24px system-ui;color:rgba(10,200,90,0.7)",
        background: (100, 100, 100), text: "Ab ⵜⵉⴼⵉⵏⴰⵖ"))
    // Ligatures, which a typeset line draws as WebKit does (H30).
    for (name, family) in [
      ("liga-helv16", "16px Helvetica"), ("liga-times22", "22px Times"),
      ("liga-sys18", "18px system-ui"),
    ] {
      rows.append(
        Row(
          name: name, style: "font: 400 \(family);color:rgb(0,0,0)", background: (255, 255, 255),
          text: "fluffy fi ffl office waffle"))
    }
    // Text transforms, which the capture applies to the text it sends (H31).
    for (name, transform, sample) in [
      ("upper-sys18", "uppercase", "Breaking news: straße 123 ﬁ"),
      ("lower-sys18", "lowercase", "HELLO WORLD ΟΔΥΣΣΕΥΣ"),
      ("capital-sys18", "capitalize", "hello wide-world o'neil 3rd"),
    ] {
      rows.append(
        Row(
          name: name,
          style: "font: 400 18px system-ui;color:rgb(0,0,0);text-transform:\(transform)",
          background: (255, 255, 255), text: sample))
    }
    // Word-spaced text, whose spaces LDTX widens (H32).
    for (name, style, sample) in [
      ("words6-sys18", "400 18px system-ui;word-spacing:6px", "Illuminate 123 office AVA 文字"),
      ("words13-helv16", "400 16px Helvetica;word-spacing:1.3px", "Wave fluffy\u{a0}fi ffl 123"),
      ("wordsneg-times24", "400 24px Times;word-spacing:-2px", "Illuminate 123 AVA To"),
      (
        "wordsboth-sys18", "400 18px system-ui;word-spacing:0.5em;letter-spacing:1px",
        "a b  c office"
      ),
    ] {
      rows.append(
        Row(
          name: name, style: "font: \(style);color:rgb(0,0,0)", background: (255, 255, 255),
          text: sample))
    }
    // Letter-spaced text, laid out with CoreText's kern (docs/web-widget-display-list.md, H29).
    for (name, style, sample) in [
      ("spaced2-sys18", "400 18px system-ui;letter-spacing:2px", "Illuminate 123 office AVA 文字"),
      ("spaced13-helv16", "400 16px Helvetica;letter-spacing:1.3px", "Wave fluffy fi ffl 123"),
      ("spacedneg-times24", "400 24px Times;letter-spacing:-0.7px", "Illuminate 123 AVA To"),
      ("spaced4-hirag14b", "700 14px \"Hiragino Sans\";letter-spacing:4px", "文字漢字 あいう ABC"),
      ("spacedem-chalk20bi", "italic 700 20px Chalkduster;letter-spacing:0.15em", "Spaced 3 AVA"),
    ] {
      rows.append(
        Row(
          name: name, style: "font: \(style);color:rgb(0,0,0)", background: (255, 255, 255),
          text: sample))
    }
    // Boxes, snapped to whole pixels (H48) and with rounded corners and borders filled as Core
    // Graphics fills them (H49, H50). The row's own div is the box.
    for (name, style) in [
      (
        "box-frac",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;background:rgb(220,20,60)"
      ),
      (
        "box-frac-border",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;background:rgb(220,20,60);"
          + "border:1.5px solid rgb(20,40,120)"
      ),
      ("round8", "width:60px;height:40px;margin-top:8px;border-radius:8px;background:rgb(0,0,0)"),
      (
        "round-pill",
        "width:120px;height:30px;margin-top:13px;border-radius:999px;background:rgb(20,40,120)"
      ),
      (
        "round-border",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:8px;"
          + "border:3px solid rgb(0,0,0);background:rgb(0,0,255)"
      ),
      (
        "round-thick",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:4px;"
          + "border:6px solid rgb(220,20,60)"
      ),
      (
        "round-frac",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;border-radius:8px;"
          + "background:rgb(0,0,0)"
      ),
      (
        "round-border-translucent",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:10px;"
          + "border:2px solid rgba(0,0,0,0.5);background:rgb(0,0,255)"
      ),
      (
        "round-border-translucent-alone",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:10px;"
          + "border:2px solid rgba(0,0,0,0.5)"
      ),
      (
        "round-pill-translucent-frac",
        "box-sizing:border-box;width:120.5px;height:30.25px;margin:12.75px 0 0 0.25px;"
          + "border-radius:999px;border:1.5px solid rgba(0,128,0,0.7);"
          + "background:rgba(255,220,0,0.5)"
      ),
      // Under opacity, which WebKit paints into a transparent layer (H54).
      (
        "opacity-box", "width:60px;height:40px;margin-top:8px;background:rgb(20,40,120);opacity:0.5"
      ),
      (
        "opacity-box-frac",
        "width:60.5px;height:40.25px;margin:7.75px 0 0 0.25px;background:rgb(220,20,60);"
          + "opacity:0.7"
      ),
      (
        "opacity-round",
        "width:60px;height:40px;margin-top:8px;border-radius:8px;background:rgb(20,40,120);"
          + "opacity:0.5"
      ),
      (
        "opacity-round-border",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:8px;"
          + "border:3px solid rgb(0,0,0);background:rgb(0,0,255);opacity:0.6"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: ""))
    }
    rows.append(
      Row(
        name: "opacity-text", style: "font: 700 24px system-ui;color:rgb(255,220,0);opacity:0.7",
        background: (100, 100, 100), text: "Illuminate 123 文字"))
    rows.append(
      Row(
        name: "round-img", style: "",
        background: (255, 255, 255),
        text:
          "<img src='\(image)' style='display:block;width:60px;height:40px;margin-top:8px;"
          + "border-radius:8px'>"))
    rows.append(
      Row(
        name: "round-img-frac", style: "",
        background: (255, 255, 255),
        text:
          "<img src='\(image)' style='display:block;width:60.5px;height:40.25px;"
          + "margin:7.75px 0 0 0.25px;border-radius:12.5px'>"))
    rows.append(
      Row(
        name: "opacity-img", style: "",
        background: (255, 255, 255),
        text:
          "<img src='\(image)' style='display:block;width:60px;height:40px;margin-top:8px;"
          + "opacity:0.6'>"))
    rows.append(
      Row(
        name: "opacity-img-frac", style: "",
        background: (255, 255, 255),
        text:
          "<img src='\(image)' style='display:block;width:60.5px;height:40.25px;"
          + "margin:7.75px 0 0 0.25px;opacity:0.7'>"))
    rows.append(
      Row(
        name: "opacity-round-img", style: "",
        background: (100, 100, 100),
        text:
          "<img src='\(image)' style='display:block;width:60px;height:40px;margin-top:8px;"
          + "border-radius:8px;opacity:0.5'>"))
    // Under transforms (H57).
    for (name, style) in [
      (
        "xf-translate-box",
        "width:60px;height:40px;margin-top:8px;background:rgb(220,20,60);transform:translate(10.25px,0.5px)"
      ),
      (
        "xf-translate-round",
        "width:60px;height:40px;margin-top:8px;border-radius:8px;background:rgb(20,40,120);transform:translate(10.25px,0.5px)"
      ),
      (
        "xf-scale-box",
        "width:60px;height:20px;margin-top:18px;background:rgb(220,20,60);transform:scale(1.5)"
      ),
      (
        "xf-scale-round",
        "width:60px;height:20px;margin-top:18px;border-radius:6px;background:rgb(20,40,120);transform:scale(1.5)"
      ),
      (
        "xf-scale-frac-box",
        "width:60px;height:20px;margin-top:18px;background:rgb(220,20,60);transform:scale(1.3,1.17)"
      ),
      (
        "xf-local-frac-box",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;background:rgb(220,20,60);"
          + "transform:translate(0px,3px)"
      ),
      (
        "xf-local-frac-round",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;border-radius:8px;"
          + "background:rgb(20,40,120);transform:translate(0.3px,3px)"
      ),
      (
        "xf-frac-round",
        "width:60px;height:24px;margin-top:14px;border-radius:9px;background:rgb(20,40,120);"
          + "transform:translate(3.3px,0.7px) scale(1.3,1.17)"
      ),
      (
        "xf-round-border",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:8px;"
          + "border:3px solid rgb(0,0,0);background:rgb(0,0,255);transform:translate(10.25px,0.3px)"
      ),
      (
        "xf-round-border-scale",
        "box-sizing:border-box;width:60px;height:24px;margin-top:14px;border-radius:9px;"
          + "border:2px solid rgb(20,40,120);background:rgb(220,20,60);"
          + "transform:translate(3.3px,0.7px) scale(1.3,1.17)"
      ),
      (
        "xf-round-border-translucent",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;border-radius:10px;"
          + "border:2px solid rgba(0,0,0,0.5);background:rgb(0,0,255);transform:translate(10.25px,0.3px)"
      ),
      (
        "xf-translate-border",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;background:rgb(0,0,255);border:1.5px solid rgb(20,40,120);transform:translate(10.25px,0.3px)"
      ),
      (
        "xf-translate-border-translucent",
        "box-sizing:border-box;width:60px;height:40px;margin-top:8px;background:rgb(0,0,255);border:1.5px solid rgba(220,40,20,0.5);transform:translate(10.25px,0.3px)"
      ),
      (
        "xf-scale-border",
        "box-sizing:border-box;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);border:2px solid rgb(20,40,120);transform:scale(1.13,0.87)"
      ),
      (
        "xf-rotate-box",
        "width:60px;height:30px;margin-top:13px;background:rgb(220,20,60);transform:rotate(10deg)"
      ),
      (
        "xf-rotate-round",
        "width:60px;height:30px;margin-top:13px;border-radius:8px;background:rgb(20,40,120);transform:rotate(10deg)"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: ""))
    }
    // Images under a translation or scale (H60).
    for (name, style) in [
      ("xf-img-translate", "transform:translate(10.25px,0.3px)"),
      ("xf-img-scale", "transform:translate(3.3px,0.7px) scale(1.3,1.17)"),
      ("xf-img-round-translate", "border-radius:8px;transform:translate(10.25px,0.3px)"),
      ("xf-img-round-scale", "border-radius:9px;transform:translate(3.3px,0.7px) scale(1.3,1.17)"),
    ] {
      rows.append(
        Row(
          name: name, style: "", background: (255, 255, 255),
          text:
            "<img src='\(image)' style='display:block;width:60px;height:30px;margin-top:13px;"
            + "\(style)'>"))
    }
    // Under an ancestor's opacity, which WebKit composites as one layer (H56).
    rows.append(
      Row(
        name: "group-badge",
        style: "opacity:0.6;background:rgb(20,40,120);padding:0 8px;line-height:40px;"
          + "font: 700 20px system-ui;color:rgb(255,220,0)",
        background: (255, 255, 255), text: "Badge 123"))
    rows.append(
      Row(
        name: "group-nested", style: "opacity:0.5",
        background: (255, 255, 255),
        text:
          "<div style='width:60px;height:40px;margin-top:8px;background:rgb(220,20,60);"
          + "opacity:0.5'></div>"))
    rows.append(
      Row(
        name: "group-overlap", style: "opacity:0.5",
        background: (255, 255, 255),
        text:
          "<div style='position:relative;width:60px;height:40px;margin-top:8px;"
          + "background:rgb(220,20,60)'><div style='position:absolute;left:20px;top:10px;"
          + "width:60px;height:20px;background:rgb(0,0,255)'></div></div>"))
    // Square borders under a rotation (H65).
    for (name, color) in [
      ("xf-rotate-border", "rgb(20,40,120)"),
      ("xf-rotate-border-translucent", "rgba(220,40,20,0.5)"),
    ] {
      rows.append(
        Row(
          name: name,
          style:
            "box-sizing:border-box;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);"
            + "border:2px solid \(color);transform:rotate(10deg)",
          background: (255, 255, 255), text: ""))
    }
    // Rounded borders under a rotation (H66).
    for (name, color) in [
      ("xf-rotate-round-border", "rgb(20,40,120)"),
      ("xf-rotate-round-border-translucent", "rgba(220,40,20,0.5)"),
    ] {
      rows.append(
        Row(
          name: name,
          style:
            "box-sizing:border-box;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);"
            + "border:2px solid \(color);border-radius:9px;transform:rotate(10deg)",
          background: (255, 255, 255), text: ""))
    }
    // Images under a rotation (H67).
    for (name, style) in [
      ("xf-img-rotate", "transform:rotate(10deg)"),
      ("xf-img-round-rotate", "border-radius:9px;transform:rotate(10deg)"),
    ] {
      rows.append(
        Row(
          name: name, style: "", background: (255, 255, 255),
          text:
            "<img src='\(image)' style='display:block;width:60px;height:30px;margin-top:13px;"
            + "\(style)'>"))
    }
    // Text under transforms (H70).
    for (name, transform) in [
      ("xf-text-translate", "translate(10.25px,0.3px)"), ("xf-text-scale", "scale(1.13,0.87)"),
      ("xf-text-rotate", "rotate(3deg)"),
    ] {
      rows.append(
        Row(
          name: name, style: "font: 400 18px system-ui;color:rgb(0,0,0);transform:\(transform)",
          background: (255, 255, 255), text: text))
    }
    // Text under a skew, and under a rotation and opacity (H73).
    for (name, style) in [
      ("xf-text-skew", "transform:skewX(-12deg)"),
      ("xf-text-rotate-opacity", "opacity:0.6;transform:rotate(3deg)"),
    ] {
      rows.append(
        Row(
          name: name, style: "font: 400 18px system-ui;color:rgb(0,0,0);\(style)",
          background: (255, 255, 255), text: text))
    }
    // Color glyphs and a clipped child under a rotation, and a clipped child without one (H75).
    rows.append(
      Row(
        name: "xf-emoji-rotate",
        style: "font: 400 18px system-ui;color:rgb(0,0,0);transform:rotate(3deg)",
        background: (255, 255, 255), text: "Go 😀🎉 123"))
    rows.append(
      Row(
        name: "xf-clip-rotate",
        style: "width:60px;height:30px;margin-top:13px;overflow:hidden;transform:rotate(10deg)",
        background: (255, 255, 255),
        text:
          "<div style='width:90px;height:20px;margin:-5px 0 0 -10px;"
          + "background:rgb(220,20,60)'></div>"))
    rows.append(
      Row(
        name: "clip-plain", style: "width:60px;height:30px;margin-top:13px;overflow:hidden",
        background: (255, 255, 255),
        text:
          "<div style='width:90px;height:20px;margin:-5px 0 0 -10px;"
          + "background:rgb(220,20,60)'></div>"))
    // CSS features the capture may not send yet (H77).
    for (name, style, text) in [
      (
        "css-underline", "font: 400 18px system-ui;color:rgb(0,0,0);text-decoration:underline",
        "Underlined 123"
      ),
      (
        "css-shadow",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);box-shadow:4px 4px 6px rgba(0,0,0,0.5)",
        ""
      ),
      (
        "css-gradient",
        "width:60px;height:30px;margin-top:13px;background:linear-gradient(90deg,rgb(220,20,60),rgb(0,0,255))",
        ""
      ),
      (
        "css-corners",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);border-radius:0 12px 4px 8px",
        ""
      ),
      (
        "css-sides",
        "box-sizing:border-box;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);border-style:solid;border-width:1px 3px 5px 2px;border-color:rgb(20,40,120)",
        ""
      ),
      (
        "css-outline",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);outline:2px solid rgb(220,20,60)",
        ""
      ),
      (
        "css-outline-round",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);border-radius:8px;outline:2px solid rgb(220,20,60);outline-offset:1px",
        ""
      ),
      (
        "css-shadow-hard",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);border-radius:6px;box-shadow:4px 3px 0 2px rgba(0,0,0,0.5),-3px -2px 0 rgb(220,20,60)",
        ""
      ),
      (
        "css-outline-overflow",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);outline:3px solid rgb(220,20,60)",
        "<div style='position:absolute;left:40px;top:-6px;width:30px;height:12px;background:rgb(0,160,0)'></div>"
      ),
      (
        "css-outline-overflow-flow",
        "display:flow-root;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);outline:3px solid rgb(220,20,60)",
        "<div style='margin:-6px 0 0 40px;width:30px;height:12px;background:rgb(0,160,0)'></div>"
      ),
      (
        "stack-positioned",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255)",
        "<div style='position:absolute;left:10px;top:5px;width:40px;height:30px;background:rgb(220,20,60)'></div>"
          + "<div style='margin-left:30px;width:50px;height:20px;background:rgb(0,160,0)'></div>"
      ),
      (
        "stack-z-index",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255)",
        "<div style='position:absolute;z-index:2;left:10px;top:5px;width:40px;height:20px;background:rgb(220,20,60)'></div>"
          + "<div style='position:absolute;z-index:1;left:30px;top:10px;width:40px;height:20px;background:rgb(0,160,0)'></div>"
      ),
      (
        "stack-negative",
        "z-index:0;width:60px;height:30px;margin-top:13px;background:rgb(0,0,255)",
        "<div style='width:30px;height:20px;background:rgb(255,220,0)'></div>"
          + "<div style='position:absolute;z-index:-1;left:20px;top:5px;width:50px;height:30px;background:rgb(220,20,60)'></div>"
      ),
      (
        "css-outline-sibling",
        "width:60px;margin-top:13px;line-height:normal",
        "<div style='height:20px;background:rgb(0,0,255);outline:3px solid rgb(220,20,60)'></div>"
          + "<div style='margin:-4px 0 0 20px;width:40px;height:12px;background:rgb(0,160,0)'></div>"
      ),
      (
        "phase-text-under-block",
        "width:80px;margin-top:13px;line-height:normal;font:400 18px system-ui;color:rgb(0,0,0)",
        "<div>Abc 123</div><div style='margin:-14px 0 0 10px;width:40px;height:10px;background:rgb(0,160,0)'></div>"
      ),
      (
        "phase-float",
        "width:80px;margin-top:13px;line-height:normal",
        "<div style='float:left;width:30px;height:24px;background:rgb(220,20,60)'></div>"
          + "<div style='height:12px;background:rgb(0,0,255)'></div>"
      ),
      (
        "stack-isolation",
        "width:80px;margin-top:13px;line-height:normal",
        "<div style='isolation:isolate;width:60px;height:30px;background:rgb(0,0,255)'>"
          + "<div style='position:absolute;z-index:-1;left:20px;top:5px;width:50px;height:20px;background:rgb(220,20,60)'></div></div>"
      ),
      (
        "stack-flex-z-index",
        "display:flex;width:80px;margin-top:13px;line-height:normal",
        "<div style='z-index:1;width:40px;height:30px;background:rgb(220,20,60)'></div>"
          + "<div style='margin-left:-20px;width:40px;height:20px;background:rgb(0,0,255)'></div>"
      ),
      (
        "phase-flex-items",
        "display:flex;width:90px;margin-top:13px;line-height:normal;font:400 18px system-ui;color:rgb(0,0,0)",
        "<div style='width:40px;height:30px'>Abcdef</div>"
          + "<div style='margin-left:-14px;width:40px;height:20px;background:rgb(0,160,0)'></div>"
      ),
      (
        "phase-flex-order",
        "display:flex;width:90px;margin-top:13px;line-height:normal",
        "<div style='order:2;margin-left:-20px;width:40px;height:30px;background:rgb(220,20,60)'></div>"
          + "<div style='width:40px;height:20px;background:rgb(0,0,255)'></div>"
      ),
      (
        "phase-inline-order",
        "width:120px;margin-top:13px;line-height:normal;font:400 18px system-ui;color:rgb(0,0,0)",
        "<span style='background:rgb(0,160,0);padding-right:12px;margin-right:-12px'>Ab</span>cd ef"
      ),
      (
        "css-text-shadow",
        "width:160px;margin-top:13px;line-height:normal;font:400 18px system-ui;color:rgb(0,0,0);"
          + "text-shadow:2px 1px 0 rgb(220,20,60),-1px -2px 0 rgba(0,0,255,0.5)",
        "Shadow 123"
      ),
      (
        "css-double",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:7px double rgb(0,0,255)",
        ""
      ),
      (
        "css-double-round",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:6px double rgb(0,0,255);border-radius:10px",
        ""
      ),
      (
        "css-shadow-translucent",
        "width:60px;height:30px;margin-top:13px;background:rgba(0,0,255,0.4);"
          + "box-shadow:6px 4px 0 1px rgb(220,20,60),-3px -2px 0 rgba(0,160,0,0.5)",
        ""
      ),
      (
        "css-shadow-inset",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:2px solid rgb(0,0,255);"
          + "box-shadow:inset 5px 3px 0 1px rgba(0,0,0,0.5),inset -2px -4px 0 rgb(220,20,60)",
        ""
      ),
      (
        "css-background-clip",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:6px solid rgba(0,0,255,0.3);"
          + "background-clip:padding-box",
        ""
      ),
      (
        "css-background-clip-content",
        "width:60px;height:30px;margin-top:13px;padding:3px;background:rgb(255,220,0);"
          + "border:4px solid rgba(0,0,255,0.3);border-radius:10px;background-clip:content-box",
        ""
      ),
      (
        "css-dashed",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:2px dashed rgb(0,0,255)",
        ""
      ),
      (
        "css-dashed-wide",
        "width:90px;height:24px;margin-top:13px;background:rgb(255,220,0);border:3px dashed rgb(0,0,255)",
        ""
      ),
      (
        "css-dotted",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);border:2px dotted rgb(0,0,255)",
        ""
      ),
      (
        "css-dotted-wide",
        "width:90px;height:24px;margin-top:13px;background:rgb(255,220,0);border:4px dotted rgb(0,0,255)",
        ""
      ),
      (
        "css-outline-dashed",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);outline:2px dashed rgb(0,0,255);outline-offset:2px",
        ""
      ),
      (
        "css-outline-dotted",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);outline:3px dotted rgb(0,0,255)",
        ""
      ),
      (
        "css-outline-double",
        "width:60px;height:30px;margin-top:13px;background:rgb(255,220,0);outline:6px double rgb(0,0,255)",
        ""
      ),
      (
        "css-gradient-stops",
        "width:61px;height:30px;margin-top:13px;background:rgb(255,220,0) linear-gradient(90deg, "
          + "rgb(220,20,60) 30%, rgb(0,0,255) 30%, rgb(0,0,255) 70%, rgba(0,160,0,0.5) 70%)",
        ""
      ),
      (
        "css-gradient-stops-vertical",
        "width:60px;height:31px;margin-top:13px;background:linear-gradient(to bottom, "
          + "rgb(220,20,60) 10px, rgb(0,0,255) 10px, rgb(0,0,255) 20.5px, rgb(0,160,0) 20.5px)",
        ""
      ),
      (
        "clip-escape",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:40px;height:20px;background:rgb(255,220,0)'>"
          + "<div style='width:60px;height:10px;background:rgb(0,0,255)'></div>"
          + "<div style='position:absolute;left:30px;top:10px;width:30px;height:20px;background:rgb(220,20,60)'></div></div>"
      ),
      (
        "clip-x",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow-x:clip;width:40px;height:20px;background:rgb(255,220,0)'>"
          + "<div style='margin:-4px 0 0 -6px;width:60px;height:34px;background:rgb(0,0,255)'></div></div>"
      ),
      (
        "clip-ellipsis",
        "width:110px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0)",
        "Ellipsis cuts this long line"
      ),
      (
        "css-underline-large",
        "font:400 30px system-ui;color:rgb(0,0,120);text-decoration:underline rgb(200,0,0)",
        "Under 30"
      ),
      (
        "css-underline-span", "font:400 18px system-ui;color:rgb(0,0,0)",
        "Plain <span style='text-decoration:underline'>marked</span> text"
      ),
      (
        "css-overline", "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:overline",
        "Overlined 123"
      ),
      (
        "css-line-through",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:line-through rgb(200,0,0)",
        "Struck through 123"
      ),
      (
        "css-decorations-thick",
        "font:400 24px system-ui;color:rgb(0,0,120);text-decoration:underline overline line-through 3px",
        "All three 24"
      ),
      (
        "css-decorations-double",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline overline line-through double rgb(200,0,0)",
        "Double 123"
      ),
      (
        "css-decorations-double-thick",
        "font:400 24px system-ui;color:rgb(0,0,120);text-decoration:underline line-through double rgb(200,0,0) 3px",
        "Double 24"
      ),
      (
        "css-decorations-dotted",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline line-through dotted rgb(200,0,0)",
        "Dotted 123"
      ),
      (
        "css-decorations-dashed",
        "font:400 24px system-ui;color:rgb(0,0,0);text-decoration:underline line-through dashed rgb(200,0,0) 3px",
        "Dashed 24"
      ),
      (
        "xf-decorations-translate",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline line-through rgb(200,0,0);transform:translate(10.25px,0.3px)",
        "Moved 123"
      ),
      (
        "xf-decorations-scale",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline line-through rgb(200,0,0);transform:scale(1.13,0.87)",
        "Scaled 123"
      ),
      (
        "xf-decorations-rotate",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline line-through rgb(200,0,0);transform:rotate(3deg)",
        "Rotated 123"
      ),
      (
        "clip-ellipsis-inline",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0)",
        "Cut <b>across bold</b> and <i>more words</i>"
      ),
      (
        "clip-ellipsis-inline-start",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0)",
        "Plain words <span style='color:rgb(0,0,200)'>then blue</span>"
      ),
      (
        "clip-ellipsis-spaced",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0);letter-spacing:1.5px;word-spacing:4px",
        "Spaced out words here"
      ),
      (
        "clip-ellipsis-letter-spaced",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0);letter-spacing:1.5px",
        "Spaced out words here"
      ),
      (
        "clip-ellipsis-word-spaced",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0);word-spacing:4px",
        "Spaced out words here"
      ),
      (
        "clip-ellipsis-spaced-more",
        "width:130px;overflow:hidden;text-overflow:ellipsis;font:400 18px system-ui;color:rgb(0,0,0);letter-spacing:1px;word-spacing:3px",
        "A b c spaced words"
      ),
      (
        "clip-line-clamp",
        "width:150px;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden;white-space:normal;line-height:normal;font:400 16px system-ui;color:rgb(0,0,0)",
        "Clamped text runs on over several lines until it is cut"
      ),
      (
        "clip-text",
        "width:120px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:70px;height:13px;font:400 18px system-ui;line-height:normal;"
          + "white-space:nowrap;color:rgb(0,0,0);background:rgb(255,220,0)'>Clipped text runs on</div>"
      ),
      (
        "clip-image",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:40px;height:24px;background:rgb(255,220,0)'>"
          + "<img src='\(image)' style='display:block;margin:-4px 0 0 -6px;width:60px;height:40px'></div>"
      ),
      (
        "clip-border",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:40px;height:24px;background:rgb(255,220,0)'>"
          + "<div style='margin:-4px 0 0 -6px;width:60px;height:34px;box-sizing:border-box;"
          + "border:3px solid rgb(0,0,255);background:rgb(220,20,60)'></div></div>"
      ),
      (
        "clip-child-translate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:40px;height:24px;background:rgb(255,220,0)'>"
          + "<div style='transform:translate(5.5px,3.25px);width:60px;height:34px;background:rgb(0,0,255)'></div></div>"
      ),
      // Blurred box shadows, drawn as WebKit's ShadowBlur draws them (H114).
      (
        "shadow-small",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:20px;height:10px;background:rgb(0,0,255);"
          + "box-shadow:3px 2px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "shadow-spread",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:50px;height:24px;background:rgb(255,220,0);"
          + "box-shadow:-3px 5px 4px 2px rgb(220,20,60)'></div>"
      ),
      (
        "shadow-hole",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:6px;width:50px;height:26px;background:rgba(0,0,255,0.3);"
          + "box-shadow:4px 4px 8px rgba(0,0,0,0.6)'></div>"
      ),
      (
        "shadow-translate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:6px;width:50px;height:26px;transform:translate(3.5px,1.25px);"
          + "background:rgb(0,0,255);box-shadow:4px 4px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "shadow-multiple",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:50px;height:24px;background:rgb(255,255,255);"
          + "box-shadow:4px 4px 6px rgba(0,0,0,0.5),-2px -2px 3px rgb(0,160,0)'></div>"
      ),
      // Blurred shadows of rounded boxes, whose radii grow by the spread and widen the template
      // (H118).
      (
        "shadow-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:6px;width:56px;height:28px;border-radius:8px;background:rgb(0,0,255);"
          + "box-shadow:4px 4px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "shadow-round-spread",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:50px;height:24px;border-radius:5px;background:rgb(255,220,0);"
          + "box-shadow:-3px 5px 4px 2px rgb(220,20,60)'></div>"
      ),
      (
        "shadow-round-small",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:20px;height:12px;border-radius:4px;background:rgb(0,0,255);"
          + "box-shadow:3px 2px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "shadow-round-corners",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:6px;width:56px;height:28px;border-radius:12px 0 4px 8px;"
          + "background:rgb(255,255,255);box-shadow:3px 3px 5px rgba(0,0,0,0.6)'></div>"
      ),
      (
        "shadow-round-hole",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:6px;width:50px;height:26px;border-radius:9px;background:rgba(0,0,255,0.3);"
          + "box-shadow:4px 4px 8px rgba(0,0,0,0.6)'></div>"
      ),
      // Blurred shadows mixed with ones without blur, in their order (H119).
      (
        "shadow-mixed",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:50px;height:24px;background:rgb(255,255,255);"
          + "box-shadow:3px 3px 0 rgb(0,160,0),5px 5px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "shadow-round-mixed",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin:8px;width:50px;height:24px;border-radius:6px;background:rgb(0,0,255);"
          + "box-shadow:0 0 0 3px rgb(255,220,0),4px 4px 8px rgba(0,0,0,0.6)'></div>"
      ),
      // Smooth linear gradients, drawn by Core Graphics (H113).
      (
        "gradient-angle",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:linear-gradient(30deg,rgb(255,220,0),rgb(20,40,120))'></div>"
      ),
      (
        "gradient-stops",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:linear-gradient(to bottom,rgb(0,160,0) 4px,"
          + "rgb(255,255,255) 40%,rgb(220,20,60))'></div>"
      ),
      (
        "gradient-border",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:64px;height:28px;border:3px solid rgb(0,0,0);"
          + "background:linear-gradient(to left,rgb(0,0,255),rgb(255,220,0))'></div>"
      ),
      (
        "gradient-translucent",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:linear-gradient(rgba(220,20,60,0.8),rgba(0,0,255,0.2))'></div>"
      ),
      (
        "gradient-translate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;transform:translate(3.5px,1.25px);"
          + "background:linear-gradient(90deg,rgb(220,20,60),rgb(0,0,255))'></div>"
      ),
      // Radial gradients, drawn by Core Graphics as WebKit sizes and scales them (H124).
      (
        "gradient-radial",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:radial-gradient(rgb(255,220,0),rgb(0,0,255))'></div>"
      ),
      (
        "gradient-radial-circle",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:radial-gradient(circle at 20px 10px,"
          + "rgb(220,20,60),rgb(255,255,255) 60%,rgb(0,0,255))'></div>"
      ),
      (
        "gradient-radial-side",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:radial-gradient(closest-side at 30% 70%,"
          + "rgba(220,20,60,0.8),rgba(0,0,255,0.2))'></div>"
      ),
      (
        "gradient-radial-size",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:radial-gradient(30px 10px at 70% 40%,"
          + "rgb(0,160,0),rgb(255,255,255) 20px)'></div>"
      ),
      (
        "gradient-radial-border",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:64px;height:28px;border:3px solid rgb(0,0,0);"
          + "background:radial-gradient(farthest-side at calc(100% - 10px) 5px,rgb(255,220,0),rgb(0,0,255))'></div>"
      ),
      // Conic gradients of opaque stops, drawn by Core Graphics as WebKit turns them (H125).
      (
        "gradient-conic",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:conic-gradient(rgb(255,220,0),rgb(0,0,255),rgb(255,220,0))'></div>"
      ),
      (
        "gradient-conic-from",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:conic-gradient(from 45deg at 30% 40%,"
          + "rgb(220,20,60),rgb(255,255,255) 90deg,rgb(0,160,0) 60%,rgb(0,0,255))'></div>"
      ),
      (
        "gradient-conic-scale",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;transform:scale(1.2,0.8);"
          + "background:conic-gradient(at 20px 10px,rgb(220,20,60),rgb(0,0,255))'></div>"
      ),
      // Repeating linear gradients, each period drawn on its own as WebKit draws it (H127).
      (
        "gradient-repeating",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-linear-gradient(45deg,rgb(255,220,0),rgb(0,0,255) 10px)'></div>"
      ),
      (
        "gradient-repeating-axis",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-linear-gradient(90deg,"
          + "rgb(220,20,60) 10%,rgb(255,255,255) 20%,rgb(0,160,0) 30%)'></div>"
      ),
      (
        "gradient-repeating-translucent",
        "width:80px;height:40px;margin-top:8px;background:rgb(255,255,255)",
        "<div style='width:70px;height:34px;background:repeating-linear-gradient(-30deg,"
          + "rgba(0,0,255,0.6),rgba(255,0,0,0.2) 7px)'></div>"
      ),
      // Repeating radial gradients, their stops repeated out to the farthest corner and cut at
      // the center (H128).
      (
        "gradient-repeating-radial",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-radial-gradient(circle at 30% 40%,"
          + "rgb(255,220,0),rgb(0,0,255) 8px)'></div>"
      ),
      (
        "gradient-repeating-ellipse",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-radial-gradient("
          + "rgb(220,20,60) 10%,rgb(255,255,255) 20%,rgb(0,160,0) 30%)'></div>"
      ),
      (
        "gradient-repeating-radial-cut",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-radial-gradient(circle 12px at 20px 10px,"
          + "rgb(255,220,0) 4px,rgb(0,0,255) 10px)'></div>"
      ),
      // Repeating conic gradients and conic stops outside a turn, cut at its ends (H129).
      (
        "gradient-repeating-conic",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-conic-gradient(from 10deg at 40% 60%,"
          + "rgb(255,220,0) 10deg,rgb(0,0,255) 50deg)'></div>"
      ),
      (
        "gradient-repeating-conic-three",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:repeating-conic-gradient("
          + "rgb(220,20,60) 5%,rgb(255,255,255) 12%,rgb(0,160,0) 17%)'></div>"
      ),
      (
        "gradient-conic-outside",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:conic-gradient("
          + "rgb(255,220,0) -40deg,rgb(0,0,255) 200deg,rgb(220,20,60) 420deg)'></div>"
      ),
      // Conic gradients of translucent stops, interpolated premultiplied (H130).
      (
        "gradient-conic-translucent",
        "width:80px;height:40px;margin-top:8px;background:rgb(255,255,255)",
        "<div style='width:70px;height:34px;background:conic-gradient(from 30deg at 40% 45%,"
          + "rgba(0,0,255,0.7),rgba(255,0,0,0.1) 40%,rgb(0,160,0) 70%,rgba(0,0,255,0.7))'></div>"
      ),
      (
        "gradient-conic-transparent",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:conic-gradient("
          + "rgba(255,220,0,0),rgb(220,20,60) 50%,rgba(0,0,255,0.4))'></div>"
      ),
      // A conic gradient of translucent stops under rotation, drawn at the box's origin (H131).
      (
        "gradient-conic-translucent-rotate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:24px;margin:8px 10px;transform:rotate(12deg);"
          + "background:conic-gradient(at 40% 45%,rgba(0,0,255,0.7),rgba(255,0,0,0.1) 40%,"
          + "rgb(0,160,0) 70%,rgba(0,0,255,0.7))'></div>"
      ),
      (
        "gradient-conic-rotate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:24px;margin:8px 10px;transform:rotate(12deg);"
          + "background:conic-gradient(at 40% 45%,rgb(0,0,255),rgb(255,0,0) 40%,"
          + "rgb(0,160,0) 70%,rgb(0,0,255))'></div>"
      ),
      // A linear gradient under rotation, its edges covered as a rotated box's (H132).
      (
        "gradient-rotate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:24px;margin:8px 10px;transform:rotate(-9deg);"
          + "background:linear-gradient(70deg,rgb(255,220,0),rgb(0,0,255))'></div>"
      ),
      // Gradients in rounded boxes, cut by their own rounded box as a clip (H135).
      (
        "gradient-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;border-radius:10px;"
          + "background:linear-gradient(120deg,rgb(255,220,0),rgb(0,0,255))'></div>"
      ),
      (
        "gradient-round-corners",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;border-radius:16px 4px 0 9.5px;"
          + "background:radial-gradient(circle at 30% 40%,rgb(220,20,60),rgb(255,255,255) 60%,rgb(0,160,0))'></div>"
      ),
      (
        "gradient-round-scale",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:28px;border-radius:8px;transform:translate(3.3px,0.7px) scale(1.15);"
          + "background:linear-gradient(rgb(0,160,0),rgba(0,0,255,0.5))'></div>"
      ),
      (
        "gradient-round-scale-xy",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:28px;border-radius:8px;transform:translate(3.3px,0.7px) scale(1.1,1.2);"
          + "background:linear-gradient(rgb(0,160,0),rgba(0,0,255,0.5))'></div>"
      ),
      (
        "gradient-round-rotate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:24px;margin:8px 10px;border-radius:12px 3px;transform:rotate(8deg);"
          + "background:linear-gradient(70deg,rgb(255,220,0),rgb(0,0,255))'></div>"
      ),
      (
        "gradient-translucent-scale",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:28px;transform:translate(3.3px,0.7px) scale(1.15);"
          + "background:linear-gradient(rgb(0,160,0),rgba(0,0,255,0.5))'></div>"
      ),
      // Rounded overflow clips (H110).
      (
        "clip-round-child",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:60px;height:34px;border-radius:12px;background:rgb(255,220,0)'>"
          + "<div style='margin:-4px 0 0 -6px;width:80px;height:20px;background:rgb(0,0,255)'></div></div>"
      ),
      (
        "clip-round-image",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:60px;height:34px;border-radius:10px 4px 16px 0'>"
          + "<img src='\(image)' style='display:block;margin:-4px 0 0 -6px;width:80px;height:44px'></div>"
      ),
      (
        "clip-round-border",
        "width:80px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:54px;height:28px;border:3px solid rgb(0,0,0);border-radius:12px;"
          + "background:rgb(255,220,0)'><div style='margin:-4px 0 0 -6px;width:80px;height:20px;"
          + "background:rgb(220,20,60)'></div></div>"
      ),
      (
        "clip-round-text",
        "width:120px;height:40px;margin-top:8px",
        "<div style='overflow:hidden;width:90px;height:22px;border-radius:11px;font:700 24px system-ui;"
          + "line-height:22px;white-space:nowrap;color:rgb(0,0,0);background:rgb(255,220,0)'>Rounded text</div>"
      ),
      // A survey of common CSS the yardstick didn't cover (H138).
      (
        "survey-before-text",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<style>.sbt::before{content:'Hi ';color:rgb(200,0,0)}</style><span class=sbt>there</span>"
      ),
      (
        "survey-before-box",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<style>.sbb::before{content:'';display:inline-block;width:10px;height:10px;margin-right:4px;"
          + "background:rgb(0,0,255)}</style><span class=sbb>Dot</span>"
      ),
      (
        "survey-list-marker",
        "font:400 16px system-ui;color:rgb(0,0,0)",
        "<ul style='margin:0;padding-left:24px'><li>Item</li></ul>"
      ),
      (
        "survey-border-colors",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:4px solid;"
          + "border-color:rgb(200,0,0) rgb(0,160,0) rgb(0,0,255) rgb(255,220,0)'></div>"
      ),
      (
        "survey-text-shadow-blur",
        "font:700 24px system-ui;color:rgb(0,0,0);text-shadow:2px 2px 3px rgba(0,0,255,0.6)",
        "Shadow"
      ),
      (
        "survey-filter-blur",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;margin:8px;filter:blur(2px);background:rgb(0,0,255)'></div>"
      ),
      (
        "survey-clip-path",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:30px;clip-path:circle(14px);background:rgb(0,0,255)'></div>"
      ),
      // A second survey of common CSS the yardstick didn't cover (H146).
      (
        "survey-after-text",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<style>.sat::after{content:' ok';color:rgb(0,140,0)}</style><span class=sat>Done</span>"
      ),
      (
        "survey-list-decimal",
        "font:400 16px system-ui;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:28px'><li>First</li></ol>"
      ),
      (
        "survey-border-inset",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:4px inset rgb(0,120,200)'></div>"
      ),
      (
        "survey-border-round-colors",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:4px solid;border-radius:8px;"
          + "border-color:rgb(200,0,0) rgb(0,160,0) rgb(0,0,255) rgb(255,220,0)'></div>"
      ),
      (
        "survey-drop-shadow",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:drop-shadow(3px 3px 2px rgba(0,0,0,0.5));"
          + "background:rgb(255,140,0)'></div>"
      ),
      (
        "survey-inset-shadow-blur",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:50px;height:30px;box-shadow:inset 0 0 6px rgb(0,0,160);background:rgb(255,255,200)'></div>"
      ),
      (
        "survey-text-stroke",
        "font:700 24px system-ui;color:rgb(255,220,0);-webkit-text-stroke:1px rgb(0,0,0)",
        "Stroke"
      ),
      (
        "survey-wavy-underline",
        "font:400 20px system-ui;color:rgb(0,0,0);text-decoration:underline wavy rgb(200,0,0)",
        "Wavy line"
      ),
      (
        "survey-blend-multiply",
        "width:80px;height:40px;margin-top:8px;background:rgb(0,200,255)",
        "<div style='width:40px;height:20px;mix-blend-mode:multiply;background:rgb(255,140,0)'></div>"
      ),
      // A third survey of common CSS the yardstick didn't cover (H174).
      (
        "survey-filter-grayscale",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(1);background:rgb(255,140,0)'></div>"
      ),
      (
        "survey-blend-screen",
        "width:80px;height:40px;margin-top:8px;background:rgb(0,60,160)",
        "<div style='width:40px;height:20px;mix-blend-mode:screen;background:rgb(255,140,0)'></div>"
      ),
      (
        "survey-background-image",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:url(\(Self.image)) 0 0/20px 15px'></div>"
      ),
      (
        "survey-object-fit",
        "width:80px;height:40px;margin-top:8px",
        "<img src='\(Self.image)' style='display:block;width:30px;height:40px;object-fit:cover'>"
      ),
      (
        "survey-small-caps",
        "font:400 18px system-ui;color:rgb(0,0,0);font-variant:small-caps",
        "Small Caps"
      ),
      (
        "survey-list-square",
        "font:400 16px system-ui;color:rgb(0,0,0)",
        "<ul style='margin:0;padding-left:24px;list-style-type:square'><li>Item</li></ul>"
      ),
      (
        "survey-decoration-color",
        "font:400 20px system-ui;color:rgb(0,0,0);text-decoration:underline 3px rgb(200,0,0)",
        "Underline"
      ),
      (
        "survey-border-groove",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:4px groove rgb(0,120,200)'></div>"
      ),
      (
        "survey-mask-gradient",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(0,0,255);"
          + "mask-image:linear-gradient(to right,black,transparent)'></div>"
      ),
      (
        "survey-svg-circle",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='40' height='40'><circle cx='20' cy='20' r='16' fill='rgb(0,160,0)'/></svg>"
      ),
      (
        "survey-vertical-text",
        "font:400 14px \"Hiragino Sans\";color:rgb(0,0,0);writing-mode:vertical-rl;height:56px",
        "縦書き"
      ),
      // A fourth survey of features not yet tried (H190).
      (
        "survey-svg-ellipse",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='60' height='40'><ellipse cx='30' cy='20' rx='24' ry='12' fill='rgb(0,120,200)'/></svg>"
      ),
      (
        "survey-svg-stroke",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='40' height='40'><circle cx='20' cy='20' r='14' fill='rgb(250,220,0)' "
          + "stroke='rgb(0,0,0)' stroke-width='3'/></svg>"
      ),
      (
        "survey-border-image",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:6px solid;"
          + "border-image:linear-gradient(rgb(200,0,0),rgb(0,0,200)) 1'></div>"
      ),
      (
        "survey-background-clip-text",
        "font:700 24px system-ui;color:rgba(0,0,0,0);-webkit-background-clip:text;background-clip:text;"
          + "background-image:linear-gradient(90deg,rgb(200,0,0),rgb(0,0,200))",
        "Gradient"
      ),
      (
        "survey-underline-offset",
        "font:400 20px system-ui;color:rgb(0,0,0);text-decoration:underline;text-underline-offset:5px",
        "Offset"
      ),
      (
        "survey-list-roman",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:40px;list-style:lower-roman' start='4'><li>Roman</li></ol>"
      ),
      (
        "survey-text-emphasis",
        "font:400 18px \"Hiragino Sans\";color:rgb(0,0,0);text-emphasis:filled dot rgb(200,0,0)",
        "強調する"
      ),
      (
        "survey-letter-spacing-negative",
        "font:400 20px system-ui;color:rgb(0,0,0);letter-spacing:-1.5px",
        "Tight text"
      ),
      (
        "survey-outline-offset",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;margin:6px;outline:2px solid rgb(200,0,0);"
          + "outline-offset:3px'></div>"
      ),
      // Inset and outset borders, their sides shaded as WebKit shades them (H147).
      (
        "border-outset",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:5px outset rgb(180,60,20);background:rgb(240,240,240)'></div>"
      ),
      (
        "border-inset-dark",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:3px inset rgb(40,40,40)'></div>"
      ),
      (
        "border-outset-light",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:4px outset rgb(230,230,250)'></div>"
      ),
      // Boxes under a grayscale filter, colored through WebKit's matrix in 256ths (H178).
      (
        "grayscale-red",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(1);background:rgb(255,0,0)'></div>"
      ),
      (
        "grayscale-green",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(1);background:rgb(0,255,0)'></div>"
      ),
      (
        "grayscale-blue",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(1);background:rgb(0,0,255)'></div>"
      ),
      (
        "grayscale-mid",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(1);background:rgb(100,100,100)'></div>"
      ),
      (
        "grayscale-half",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(0.5);background:rgb(255,140,0)'></div>"
      ),
      // Boxes under other color filters, colored through the same matrix rule (H179).
      (
        "filter-sepia",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:sepia(1);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-saturate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:saturate(0.3);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-hue-rotate",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:hue-rotate(90deg);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-invert",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:invert(1);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-brightness",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:brightness(0.5);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-contrast",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:contrast(0.5);background:rgb(255,140,0)'></div>"
      ),
      // Boxes under contrast and lists of color filters, each applied in turn, those with
      // intercepts in single precision (H180).
      (
        "filter-contrast-low",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:contrast(0.3);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-list-gray-sepia",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:grayscale(0.5) sepia(0.5);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-list-bright-contrast",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:brightness(0.8) contrast(1.2);background:rgb(255,140,0)'></div>"
      ),
      (
        "filter-list-invert-hue",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;filter:invert(1) hue-rotate(45deg);background:rgb(255,140,0)'></div>"
      ),
      // Background images repeated over the box as tiles (H181).
      (
        "background-checker",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:64px;height:32px;background:url(\(Self.checker)) 0 0/16px 16px'></div>"
      ),
      (
        "background-checker-small",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:url(\(Self.checker)) 0 0/6px 5px'></div>"
      ),
      // Roman and alphabetic list markers (H192).
      (
        "list-roman-upper",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:56px;list-style:upper-roman' start='14'><li>Fourteen</li></ol>"
      ),
      (
        "list-alpha",
        "font:400 18px system-ui;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:40px;list-style:lower-alpha' start='28'><li>Letters</li></ol>"
      ),
      // Gradients on boxes of fractional width and height (H197).
      (
        "gradient-fractional-box",
        "font:700 24px system-ui;color:rgba(0,0,0,0);"
          + "background-image:linear-gradient(90deg,rgb(200,0,0),rgb(0,0,200))",
        "Gradient"
      ),
      (
        "gradient-fractional-inner",
        "font:400 14px system-ui;color:rgb(0,0,0)",
        "<div style='width:97.3px;height:21.7px;margin-top:5.4px;"
          + "background-image:linear-gradient(170deg,rgb(0,120,0),rgb(220,200,0))'></div>"
      ),
      // A fifth survey of CSS the yardstick didn't cover (H203).
      (
        "survey-radius-elliptical",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:30px;background:rgb(0,120,200);border-radius:30px / 12px'></div>"
      ),
      (
        "survey-gradient-size",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:64px;height:32px;background:linear-gradient(45deg,rgb(200,0,0),rgb(0,0,200)) 0 0/16px 16px'></div>"
      ),
      (
        "survey-clip-polygon",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(200,60,0);clip-path:polygon(0 0,100% 50%,0 100%)'></div>"
      ),
      (
        "survey-dashed-radius",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:26px;border:2px dashed rgb(0,0,160);border-radius:8px'></div>"
      ),
      // A rounded dotted border, stroked as a dashed one with dashes one width long (H209).
      (
        "dotted-radius",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:26px;border:2px dotted rgb(160,0,0);border-radius:8px'></div>"
      ),
      (
        "dotted-radius-wide",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:58px;height:24px;border:3px dotted rgb(0,100,0);border-radius:12px;background:rgb(240,240,200)'></div>"
      ),
      (
        "survey-gradient-center",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:34px;background:radial-gradient(circle,rgb(255,255,0),rgb(0,140,0)) center/30px 20px no-repeat rgb(230,230,255)'></div>"
      ),
      (
        "survey-decoration-thickness",
        "font:400 18px system-ui;color:rgb(0,0,0);text-decoration:underline 3px rgb(200,0,0)",
        "Thick line"
      ),
      (
        "survey-italic-synthesized",
        "font:italic 400 20px \"Hiragino Sans\";color:rgb(0,0,0)",
        "斜体のテキスト"
      ),
      // A sixth survey of CSS the yardstick didn't cover (H210).
      (
        "survey-text-uppercase",
        "font:400 18px system-ui;color:rgb(0,0,0);text-transform:uppercase",
        "Upper case"
      ),
      (
        "survey-text-justify",
        "font:400 14px system-ui;color:rgb(0,0,0);width:150px;text-align:justify",
        "Justified text spreads its words across the line"
      ),
      (
        "survey-shadow-elliptical",
        "width:100px;height:50px;margin-top:8px",
        "<div style='margin:10px;width:70px;height:26px;background:rgb(255,255,255);border-radius:30px / 12px;box-shadow:0 2px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "survey-opacity-group",
        "width:80px;height:40px;margin-top:8px",
        "<div style='opacity:0.5;position:relative;width:60px;height:30px'><div style='position:absolute;left:0;top:0;width:40px;height:30px;background:rgb(200,0,0)'></div><div style='position:absolute;left:20px;top:0;width:40px;height:30px;background:rgb(0,0,200)'></div></div>"
      ),
      (
        "survey-gradient-transparent",
        "width:80px;height:40px;margin-top:8px;background:rgb(255,255,255)",
        "<div style='width:70px;height:30px;background:linear-gradient(to right,transparent,rgb(0,120,0))'></div>"
      ),
      (
        "survey-skew-box",
        "width:80px;height:40px;margin-top:8px",
        "<div style='margin-left:10px;width:50px;height:30px;background:rgb(0,100,200);transform:skewX(20deg)'></div>"
      ),
      (
        "survey-font-light",
        "font:300 20px system-ui;color:rgb(0,0,0)",
        "Light weight"
      ),
      (
        "survey-inline-background",
        "font:400 14px system-ui;color:rgb(0,0,0);width:120px",
        "Some <span style='background:rgb(255,220,120)'>highlighted words wrap here</span> too"
      ),
      // A seventh survey of CSS the yardstick didn't cover (H213).
      (
        "survey-inset-shadow-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(255,255,255);border-radius:10px;box-shadow:inset 0 2px 6px rgba(0,0,0,0.5)'></div>"
      ),
      (
        "survey-gradient-hint",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:30px;background:linear-gradient(to right,rgb(200,0,0),30%,rgb(0,0,200))'></div>"
      ),
      (
        "survey-two-backgrounds",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:30px;background:linear-gradient(rgba(255,255,255,0.5),rgba(255,255,255,0)),linear-gradient(to right,rgb(0,120,200),rgb(0,200,120))'></div>"
      ),
      (
        "survey-italic-system",
        "font:italic 400 18px system-ui;color:rgb(0,0,0)",
        "Italic system text"
      ),
      (
        "survey-border-left-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(240,240,240);border-left:4px solid rgb(200,0,0);border-radius:6px'></div>"
      ),
      (
        "survey-text-indent",
        "font:400 14px system-ui;color:rgb(0,0,0);width:140px;text-indent:20px",
        "An indented paragraph wraps onto a second line"
      ),
      (
        "survey-scale-text",
        "width:120px;height:40px;margin-top:8px",
        "<div style='font:400 14px system-ui;color:rgb(0,0,0);transform:scale(1.5);transform-origin:0 0'>Scaled text</div>"
      ),
      (
        "survey-rgba-border-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:56px;height:26px;background:rgb(255,240,200);border:3px solid rgba(0,0,200,0.5);border-radius:10px'></div>"
      ),
      // A ninth survey of CSS the yardstick didn't cover (H225).
      (
        "survey-text-align-right",
        "font:400 14px system-ui;color:rgb(0,0,0);width:140px;text-align:right",
        "Right aligned words wrap here"
      ),
      (
        "survey-line-height",
        "font:400 14px system-ui;color:rgb(0,0,0);width:120px;line-height:28px",
        "Tall lines of text wrap onto two"
      ),
      (
        "survey-radial-corner",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:30px;background:radial-gradient(circle at top left,rgb(255,200,0),rgb(0,80,160))'></div>"
      ),
      (
        "survey-bold-italic",
        "font:italic 700 18px system-ui;color:rgb(0,0,0)",
        "Bold italic text"
      ),
      (
        "survey-shadow-negative-spread",
        "width:80px;height:50px;margin-top:8px",
        "<div style='margin:6px;width:60px;height:26px;background:rgb(255,255,255);box-shadow:0 8px 6px -4px rgba(0,0,0,0.6)'></div>"
      ),
      (
        "survey-stripes",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:70px;height:30px;background:repeating-linear-gradient(45deg,rgb(0,0,0) 0 4px,rgb(255,220,0) 4px 8px)'></div>"
      ),
      (
        "survey-dashed-colors",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:26px;border:2px dashed rgb(200,0,0);border-left-color:rgb(0,0,200);border-right-color:rgb(0,0,200)'></div>"
      ),
      (
        "survey-sup-sub",
        "font:400 16px system-ui;color:rgb(0,0,0)",
        "x<sup>2</sup> + H<sub>2</sub>O"
      ),
      // The system font's serif and rounded designs (H224).
      (
        "font-ui-serif",
        "font:400 16px ui-serif;color:rgb(0,0,0)",
        "Serif design 0123"
      ),
      (
        "font-ui-rounded",
        "font:600 16px ui-rounded;color:rgb(0,0,0)",
        "Rounded design 0123"
      ),
      // An eighth survey of CSS the yardstick didn't cover (H218).
      (
        "survey-dashed-bottom",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:26px;background:rgb(240,240,240);border-bottom:2px dashed rgb(0,0,160)'></div>"
      ),
      (
        "survey-rotate-text",
        "font:400 16px system-ui;color:rgb(0,0,0);width:120px;height:40px;padding-top:8px",
        "<div style='transform:rotate(-8deg);width:100px'>Tilted text</div>"
      ),
      (
        "survey-overline",
        "font:400 16px system-ui;color:rgb(0,0,0)",
        "<span style='text-decoration:overline'>Overlined words</span>"
      ),
      (
        "survey-ring-two-sides",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:26px;background:rgb(240,240,240);border-top:6px solid rgb(0,120,0);border-left:2px solid rgb(0,120,0);border-radius:10px'></div>"
      ),
      (
        "survey-inset-shadow-spread-round",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(255,255,255);border-radius:12px;box-shadow:inset 0 0 4px 3px rgba(0,0,160,0.6)'></div>"
      ),
      (
        "survey-font-monospace",
        "font:400 14px ui-monospace;color:rgb(0,0,0)",
        "mono 0123 {x}"
      ),
      (
        "survey-filter-opacity",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(200,0,0);filter:opacity(0.4)'></div>"
      ),
      (
        "survey-outline-dashed-round",
        "width:80px;height:40px;margin-top:8px;padding:6px",
        "<div style='width:50px;height:20px;background:rgb(240,240,240);outline:2px dashed rgb(0,0,160);outline-offset:2px;border-radius:6px'></div>"
      ),
      // Radial, conic and hard-stop gradients on fractional boxes (H198).
      (
        "gradient-fractional-radial",
        "font:400 14px system-ui;color:rgb(0,0,0)",
        "<div style='width:97.3px;height:41.7px;margin-top:5.4px;margin-left:0.3px;"
          + "background-image:radial-gradient(circle at 30% 40%,rgb(255,200,0),rgb(0,0,180))'></div>"
      ),
      (
        "gradient-fractional-conic",
        "font:400 14px system-ui;color:rgb(0,0,0)",
        "<div style='width:97.3px;height:41.7px;margin-top:5.4px;margin-left:0.3px;"
          + "background-image:conic-gradient(from 30deg,rgb(200,0,0),rgb(0,0,200),rgb(200,0,0))'></div>"
      ),
      (
        "gradient-fractional-hard",
        "font:400 14px system-ui;color:rgb(0,0,0)",
        "<div style='width:97.3px;height:41.7px;margin-top:5.4px;margin-left:0.3px;"
          + "background-image:linear-gradient(90deg,rgb(200,0,0) 40%,rgb(0,0,200) 40%)'></div>"
      ),
      // A vertical gradient clipped to CJK text (H196).
      (
        "gradient-text-vertical",
        "font:400 28px \"Hiragino Sans\";color:rgba(0,0,0,0);-webkit-background-clip:text;"
          + "background-clip:text;background-image:linear-gradient(rgb(0,150,0),rgb(200,100,0))",
        "グラデ文字"
      ),
      // Emphasis marks over CJK text (H195).
      (
        "emphasis-open-circle",
        "font:400 22px \"Hiragino Sans\";color:rgb(0,0,0);text-emphasis:open circle rgb(0,0,160)",
        "日本語の文"
      ),
      // Gradient border images, a region each (H194).
      (
        "border-image-gradients",
        "width:80px;height:40px;margin-top:8px",
        "<div style='display:flex;gap:6px'><div style='width:24px;height:16px;border:5px solid;"
          + "border-image:linear-gradient(to right,rgb(0,160,0),rgb(240,200,0)) 2'></div>"
          + "<div style='width:20px;height:20px;border:4px solid;border-width:3px 6px;"
          + "border-image:linear-gradient(rgb(0,0,0),rgb(255,255,255)) 4'></div></div>"
      ),
      // SVG ellipses, as circles under a vertical scale (H193).
      (
        "svg-ellipses",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='80' height='40'><ellipse cx='15' cy='20' rx='12' ry='7.5' fill='rgb(200,0,80)'/>"
          + "<ellipse cx='46.5' cy='18' rx='8' ry='15' fill='rgb(0,100,0)'/></svg>"
      ),
      // Stroked SVG shapes, as boxes with borders (H191).
      (
        "svg-stroke-shapes",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='80' height='40'><circle cx='12' cy='14' r='8.5' fill='rgb(250,220,0)' "
          + "stroke='rgb(0,0,0)' stroke-width='2'/><rect x='30.5' y='6' width='18' height='24' "
          + "fill='rgb(255,255,255)' stroke='rgb(0,140,60)' stroke-width='3'/>"
          + "<rect x='56' y='8' width='18' height='20' rx='5' fill='rgb(200,60,0)' "
          + "stroke='rgb(0,0,160)' stroke-width='1.5'/></svg>"
      ),
      // Upright vertical text moved across by fractions of a pixel (H188).
      (
        "vertical-text-quarter",
        "font:400 14px \"Hiragino Sans\";color:rgb(0,0,0);writing-mode:vertical-rl;height:56px;"
          + "margin-left:0.25px",
        "縦書き"
      ),
      (
        "vertical-text-half",
        "font:400 14px \"Hiragino Sans\";color:rgb(0,0,0);writing-mode:vertical-rl;height:56px;"
          + "margin-left:0.5px",
        "縦書き"
      ),
      (
        "vertical-text-three-quarters",
        "font:400 14px \"Hiragino Sans\";color:rgb(0,0,0);writing-mode:vertical-rl;height:56px;"
          + "margin-left:0.75px",
        "縦書き"
      ),
      // Filled SVG circles, sent as boxes rounded to circles (H184).
      (
        "svg-circle-small",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='40' height='40'><circle cx='12.5' cy='14' r='7' fill='rgb(200,40,40)'/>"
          + "<circle cx='30' cy='26' r='9.5' fill='rgb(20,20,160)'/></svg>"
      ),
      // Filled SVG rectangles, square, rounded, and at fractional places (H185).
      (
        "svg-rect",
        "width:80px;height:40px;margin-top:8px",
        "<svg width='70' height='40'><rect x='2' y='3' width='20' height='14' fill='rgb(0,140,60)'/>"
          + "<rect x='26.5' y='4.25' width='17' height='22.5' rx='5' fill='rgb(200,90,0)'/>"
          + "<rect x='48' y='10' width='18' height='18' ry='18' fill='rgb(90,0,160)'/></svg>"
      ),
      // Boxes under gradient masks, sent as gradients of their color (H183).
      (
        "mask-gradient-vertical",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:60px;height:30px;background:rgb(200,30,60);"
          + "mask-image:linear-gradient(rgba(0,0,0,0.9),rgba(0,0,0,0.2) 70%,transparent)'></div>"
      ),
      // Ridge borders, the full border and its inner half shaded apart (H175).
      (
        "border-ridge",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:40px;height:20px;border:5px ridge rgb(180,60,20);background:rgb(240,240,240)'></div>"
      ),
      // Underlines skipping the ink of descenders (H156).
      (
        "underline-skip-helvetica",
        "font:400 20px Helvetica;color:rgb(0,0,0);text-decoration:underline rgb(200,0,0)",
        "gypsy jumpy queue"
      ),
      (
        "underline-skip-times",
        "font:400 24px Times;color:rgb(0,0,120);text-decoration:underline 2px rgb(0,120,0)",
        "Typography gap"
      ),
      // A thick underline, whose gaps WebKit dilates by a fifth of the font's height (H158).
      (
        "underline-skip-thick",
        "font:400 20px Helvetica;color:rgb(0,0,0);text-decoration:underline 6px rgb(200,0,0)",
        "gypsy jumpy"
      ),
      // A double underline, both of whose lines WebKit cuts where the first meets ink (H159).
      (
        "underline-skip-double",
        "font:400 20px Helvetica;color:rgb(0,0,0);text-decoration:underline double rgb(200,0,0)",
        "gypsy jumpy"
      ),
      // Dotted and dashed underlines, whose dashes WebKit lays out again between gaps (H160).
      (
        "underline-skip-dotted",
        "font:400 20px Helvetica;color:rgb(0,0,0);text-decoration:underline dotted 2px rgb(200,0,0)",
        "gypsy jumpy"
      ),
      (
        "underline-skip-dashed",
        "font:400 24px Times;color:rgb(0,0,120);text-decoration:underline dashed rgb(0,120,0)",
        "Typography gap"
      ),
      // A Times underline over no descenders, placed from the rounded raised ascent.
      (
        "underline-times-plain",
        "font:400 24px Times;color:rgb(0,0,120);text-decoration:underline 2px rgb(0,120,0)",
        "Tomato hen"
      ),
      (
        "underline-skip-times-thin",
        "font:400 24px Times;color:rgb(0,0,120);text-decoration:underline rgb(0,120,0)",
        "Typography gap"
      ),
      // Wavy underlines (H155).
      (
        "wavy-underline-20",
        "font:400 20px Helvetica;color:rgb(0,0,0);text-decoration:underline wavy rgb(200,0,0)",
        "Wave main bar"
      ),
      (
        "wavy-underline-32",
        "font:400 32px Times;color:rgb(0,0,120);text-decoration:underline wavy rgb(0,120,0) 3px",
        "Wide wave"
      ),
      // A wavy underline over descenders, which WebKit strokes whole under them (H157).
      (
        "wavy-underline-descenders",
        "font:400 24px Times;color:rgb(0,0,120);text-decoration:underline wavy rgb(0,120,0)",
        "Typography gap"
      ),
      // Rounded borders whose sides differ in color (H154).
      (
        "border-round-colors-wide",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:50px;height:24px;border:7px solid;border-radius:14px;background:rgb(250,250,210);"
          + "border-color:rgb(0,0,160) rgb(230,120,0) rgb(0,140,70) rgb(150,0,150)'></div>"
      ),
      // Rounded borders whose neighboring sides share a color, joined without antialiasing
      // (H161).
      (
        "border-round-shared",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:50px;height:24px;border:7px solid;border-radius:14px;background:rgb(250,250,210);"
          + "border-color:rgb(0,0,160) rgb(0,0,160) rgb(0,140,70) rgb(0,140,70)'></div>"
      ),
      (
        "border-round-inset",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:50px;height:24px;border:5px inset rgb(200,120,60);border-radius:10px;"
          + "background:rgb(255,255,255)'></div>"
      ),
      (
        "border-round-colors-thin",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:60px;height:30px;border:2px solid;border-radius:6px;"
          + "border-color:rgb(200,0,0) rgb(0,0,0) rgb(0,0,255) rgb(0,160,0)'></div>"
      ),
      // Stroked text (H153).
      (
        "text-stroke-wide",
        "font:400 32px Times;color:rgb(255,255,255);-webkit-text-stroke:2px rgb(200,0,0)",
        "Outline"
      ),
      (
        "text-stroke-thin",
        "font:400 18px Helvetica;color:rgb(0,0,160);-webkit-text-stroke:0.5px rgb(0,0,0)",
        "Thin stroke"
      ),
      // Blurred inset box shadows (H152).
      (
        "inset-shadow-blur-offset",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:60px;height:36px;box-shadow:inset 4px 3px 5px 2px rgba(160,0,0,0.7);"
          + "background:rgb(220,240,255)'></div>"
      ),
      (
        "inset-shadow-blur-border",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:4px;width:50px;height:30px;border:3px solid rgb(0,120,0);"
          + "box-shadow:inset -3px 0 12px rgb(0,0,0)'></div>"
      ),
      // Boxes under a drop shadow filter (H151).
      (
        "drop-shadow-large",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:8px;width:40px;height:20px;filter:drop-shadow(5px 4px 6px rgb(0,0,160));"
          + "background:rgb(255,220,0)'></div>"
      ),
      (
        "drop-shadow-small",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:8px;width:40px;height:20px;filter:drop-shadow(-2px 3px 1px rgba(200,0,0,0.6));"
          + "background:rgb(0,160,0)'></div>"
      ),
      (
        "drop-shadow-sharp",
        "width:100px;height:50px;margin-top:4px",
        "<div style='margin:8px;width:40px;height:20px;filter:drop-shadow(4px 4px 0 rgb(0,0,0));"
          + "background:rgb(0,160,0)'></div>"
      ),
      // Boxes blending by multiplying (H150).
      (
        "blend-multiply-over-box",
        "width:100px;height:50px;margin-top:4px",
        "<div style='position:absolute;left:10px;top:6px;width:50px;height:30px;background:rgb(120,200,40)'></div>"
          + "<div style='position:absolute;left:30px;top:16px;width:50px;height:30px;mix-blend-mode:multiply;"
          + "background:rgb(200,100,250)'></div>"
      ),
      (
        "blend-multiply-frac",
        "width:100px;height:50px;margin-top:4px;background:rgb(250,240,130)",
        "<div style='margin:5.3px 0 0 7.6px;width:40.4px;height:20.7px;mix-blend-mode:multiply;background:rgb(30,90,200)'></div>"
      ),
      // Decimal list markers, as text before the item's content edge (H149).
      (
        "list-decimal-helvetica",
        "font:400 14px Helvetica;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:30px' start=9><li>Ninth</li><li style='color:rgb(0,0,180)'>Tenth</li></ol>"
      ),
      (
        "list-decimal-times",
        "font:400 20px Times;color:rgb(0,0,0)",
        "<ol style='margin:0;padding-left:40px'><li>One</li></ol>"
      ),
      // Inline ::after text, after the element's last text (H148).
      (
        "after-text-block",
        "font:400 16px Helvetica;color:rgb(0,0,0)",
        "<style>.atb::after{content:' (new)';color:rgb(200,0,0)}</style><div class=atb>Read me</div>"
      ),
      (
        "after-text-times",
        "font:italic 400 20px Times;color:rgb(0,0,0)",
        "<style>.att::after{content:' \u{2014} end';color:rgb(0,0,180)}</style><span class=att>Chapter</span>"
      ),
      // Inline ::before text (H142).
      (
        "before-text-block",
        "font:400 16px Helvetica;color:rgb(0,0,0)",
        "<style>.btb::before{content:'Note: ';color:rgb(0,0,200)}</style><div class=btb>Read me</div>"
      ),
      (
        "before-text-arrow",
        "font:700 18px system-ui;color:rgb(0,0,0)",
        "<style>.bta::before{content:'\\2192  ';color:rgb(0,140,0)}</style><span class=bta>Next</span>"
      ),
      // Inline-block ::before boxes on the baseline (H143).
      (
        "before-box-helvetica",
        "font:400 16px Helvetica;color:rgb(0,0,0)",
        "<style>.bbh::before{content:'';display:inline-block;width:7px;height:7px;margin:0 6px 2px 3px;"
          + "background:rgb(220,20,60)}</style><div class=bbh>Bullet</div>"
      ),
      (
        "before-box-times",
        "font:400 22px Times;color:rgb(0,0,0)",
        "<style>.bbt::before{content:'';display:inline-block;width:12px;height:4px;margin-right:5px;"
          + "background:rgb(0,160,0)}</style><span class=bbt>Dash</span>"
      ),
      // Boxes under a blur filter, blurred by a Gaussian in device pixels (H145).
      (
        "filter-blur-small",
        "width:80px;height:40px",
        "<div style='width:30px;height:24px;margin:10px;filter:blur(0.75px);background:rgb(200,0,0)'></div>"
      ),
      (
        "filter-blur-large",
        "width:120px;height:80px",
        "<div style='width:50px;height:30px;margin:25px;filter:blur(5.5px);background:rgb(0,120,0)'></div>"
      ),
      (
        "filter-blur-offset",
        "width:80px;height:50px",
        "<div style='width:31.3px;height:17.6px;margin:12.4px 0 0 13.7px;filter:blur(3px);background:rgb(0,0,0)'></div>"
      ),
      // Disc list markers, drawn as filled circles from the font's ascent (H144).
      (
        "list-disc-helvetica",
        "font:400 12px Helvetica;color:rgb(0,0,0)",
        "<ul style='margin:0;padding-left:20px'><li>Small</li></ul>"
      ),
      (
        "list-disc-times",
        "font:400 24px Times;color:rgb(0,0,200)",
        "<ul style='margin:0;padding-left:30px'><li>Large</li></ul>"
      ),
      (
        "list-disc-sys-21",
        "font:400 21px system-ui;color:rgb(0,0,0)",
        "<ul style='margin:0;padding-left:27px'><li>Odd</li></ul>"
      ),
      // Clip paths as rounded clips (H141).
      (
        "clip-path-inset",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:50px;height:30px;clip-path:inset(3px 5px round 6px);background:rgb(255,220,0)'>"
          + "<div style='margin:-4px 0 0 20px;width:40px;height:20px;background:rgb(0,0,255)'></div></div>"
      ),
      (
        "clip-path-circle-at",
        "width:80px;height:40px;margin-top:8px",
        "<div style='width:50px;height:30px;clip-path:circle(11px at 30% 40%);background:rgb(220,20,60);"
          + "font:700 18px system-ui;color:rgb(255,255,255)'>Hi</div>"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: text))
    }
    return rows
  }

  /// A 4×4 opaque PNG as a data URL, its 2×2 quarters blue and orange alternately.
  static var checker: String {
    let context = CGContext(
      data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 40 / 255, green: 120 / 255, blue: 200 / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    context.setFillColor(CGColor(srgbRed: 1, green: 140 / 255, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
    context.fill(CGRect(x: 2, y: 2, width: 2, height: 2))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return "data:image/png;base64," + (data as Data).base64EncodedString()
  }

  /// A 4×4 opaque blue PNG as a data URL.
  static var image: String {
    let context = CGContext(
      data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(srgbRed: 40 / 255, green: 120 / 255, blue: 200 / 255, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return "data:image/png;base64," + (data as Data).base64EncodedString()
  }

  func testCanvasMatchesWebKit() async throws {
    guard ProcessInfo.processInfo.environment["LDTX_WEB_WIDGET_PIXEL_COMPARISON"] != nil
    else { throw XCTSkip("Set LDTX_WEB_WIDGET_PIXEL_COMPARISON to compare with WebKit.") }
    // Core Graphics covers the same path a level apart at a few edge pixels in a tall bitmap:
    // from about 8192 target pixels for a fill, and from under 1792 for a clipped layer. The rows
    // are drawn on pages short enough to stay below both (H56, H57).
    let rows = Self.rows
    let pages = stride(from: 0, to: rows.count, by: Self.rowsPerPage).map {
      Array(rows[$0..<min($0 + Self.rowsPerPage, rows.count)])
    }
    var comparison = Comparison(
      rows: [], report: "row\tmaximum\tpixels\n", diffs: "row\tx\ty\twebkit\tldtx\n", rgb: [:])
    for rows in pages {
      let page = try await comparePage(rows)
      comparison.rows += page.rows
      comparison.report += page.report.drop(while: { $0 != "\n" }).dropFirst()
      comparison.diffs += page.diffs.drop(while: { $0 != "\n" }).dropFirst()
      comparison.rgb.merge(page.rgb) { first, _ in first }
    }
    func attach(_ data: Data, named name: String) {
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.data")
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    attach(Data(comparison.report.utf8), named: "report.tsv")
    attach(Data(comparison.diffs.utf8), named: "diffs.tsv")
    for (name, (ours, theirs)) in comparison.rgb.sorted(by: { $0.key < $1.key }) {
      attach(Data(theirs), named: "\(name).webkit.rgb")
      attach(Data(ours), named: "\(name).ldtx.rgb")
    }
    for row in comparison.rows {
      let allowed = Self.baseline[row.name] ?? (0, 0)
      XCTAssertLessThanOrEqual(row.maximum, allowed.maximum, "\(row.name): largest difference")
      XCTAssertLessThanOrEqual(row.pixels, allowed.pixels, "\(row.name): pixels that differ")
      if row.maximum < allowed.maximum || row.pixels < allowed.pixels {
        XCTFail(
          "\(row.name) improved to (\(row.maximum), \(row.pixels)); tighten its baseline")
      }
    }
    XCTAssertEqual(Set(Self.baseline.keys).subtracting(comparison.rows.map(\.name)), [])
  }

  /// Draws `rows` on one page in WebKit and in the renderer, and compares them.
  func comparePage(_ rows: [Row]) async throws -> Comparison {
    let height = Self.rowHeight * rows.count
    var html = "<!doctype html><html><body style='margin:0'>"
    for (index, row) in rows.enumerated() {
      let (red, green, blue) = row.background
      let top = index * Self.rowHeight
      html +=
        "<div style='position:absolute;left:0;top:\(top)px;width:\(Self.width)px;"
        + "height:\(Self.rowHeight)px;background:rgb(\(red),\(green),\(blue))'></div>"
        + "<div style='position:absolute;left:8px;top:\(top)px;height:\(Self.rowHeight)px;"
        + "line-height:\(Self.rowHeight)px;white-space:nowrap;\(row.style)'>\(row.text)</div>"
    }
    html += "</body></html>"

    let host = try WebWidgetHost(viewportSize: CGSize(width: Self.width, height: height))
    host.loadHTMLString(html, baseURL: nil)
    try await host.waitUntilReady()
    try await Task.sleep(for: .milliseconds(300))
    let list = try await host.renderFrame(at: 0)

    // WebKit draws only in a window; the snapshot is taken at the window's 2x backing scale.
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: Self.width, height: height),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host.webView
    try await Task.sleep(for: .milliseconds(500))
    let configuration = WKSnapshotConfiguration()
    configuration.snapshotWidth = NSNumber(value: Self.width)
    configuration.afterScreenUpdates = true
    let snapshot = try await host.webView.takeSnapshot(configuration: configuration)
    let webKit = try Self.pixels(
      of: snapshot, width: Self.width * Self.scale, height: height * Self.scale)

    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let renderer = try MetalWebWidgetRenderer(device: device, keepsCanvas: true)
    _ = try XCTUnwrap(
      try renderer.render(list, width: Self.width, height: height, scale: Float(Self.scale)))
    // Images decode in the background after the first frame asks for them; draw again once they
    // have.
    try await Task.sleep(for: .milliseconds(500))
    _ = try XCTUnwrap(
      try renderer.render(list, width: Self.width, height: height, scale: Float(Self.scale)))
    let canvas = try Self.readBack(try XCTUnwrap(renderer.canvas), device: device)
    window.contentView = nil
    return Self.compare(webKit, canvas, rows: rows)
  }

  struct Comparison {
    var rows: [(name: String, maximum: Int, pixels: Int)]
    var report: String
    var diffs: String
    var rgb: [String: ([UInt8], [UInt8])]
  }

  /// Compares the RGB of two premultiplied RGBA images row band by row band.
  nonisolated static func compare(_ webKit: [UInt8], _ canvas: [UInt8], rows: [Row])
    -> Comparison
  {
    let width = Self.width * Self.scale
    let band = Self.rowHeight * Self.scale
    var comparison = Comparison(
      rows: [], report: "row\tmaximum\tpixels\n", diffs: "row\tx\ty\twebkit\tldtx\n", rgb: [:])
    for (index, row) in rows.enumerated() {
      var maximum = 0
      var pixels = 0
      var ours: [UInt8] = []
      var theirs: [UInt8] = []
      for y in index * band..<(index + 1) * band {
        for x in 0..<width {
          let pixel = (y * width + x) * 4
          var difference = 0
          for channel in 0..<3 {
            ours.append(canvas[pixel + channel])
            theirs.append(webKit[pixel + channel])
            difference = max(
              difference, abs(Int(canvas[pixel + channel]) - Int(webKit[pixel + channel])))
          }
          guard difference > 0 else { continue }
          maximum = max(maximum, difference)
          pixels += 1
          let rgb = { (image: [UInt8]) in
            "\(image[pixel]),\(image[pixel + 1]),\(image[pixel + 2])"
          }
          comparison.diffs +=
            "\(row.name)\t\(x)\t\(y - index * band)\t\(rgb(webKit))\t\(rgb(canvas))\n"
        }
      }
      comparison.rows.append((row.name, maximum, pixels))
      comparison.report += "\(row.name)\t\(maximum)\t\(pixels)\n"
      if pixels > 0 { comparison.rgb[row.name] = (ours, theirs) }
    }
    return comparison
  }

  /// The snapshot's premultiplied sRGB RGBA pixels at `width` by `height`.
  static func pixels(of image: NSImage, width: Int, height: Int) throws -> [UInt8] {
    let cgImage = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue))
    context.interpolationQuality = .none
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
    let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
    return Array(UnsafeBufferPointer(start: data, count: width * height * 4))
  }

  /// The canvas's RGBA pixels, copied through a shared texture.
  nonisolated static func readBack(_ canvas: MTLTexture, device: MTLDevice) throws -> [UInt8] {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: canvas.width, height: canvas.height, mipmapped: false)
    descriptor.storageMode = .shared
    let shared = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    let commands = try XCTUnwrap(device.makeCommandQueue()?.makeCommandBuffer())
    let blit = try XCTUnwrap(commands.makeBlitCommandEncoder())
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
}
