// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics
import Foundation
@testable import LDTXProgramRuntime
import LDTXWebWidget
import Metal
import WebKit
import XCTest

/// Compares the Web Widget canvas with WebKit's own pixels at 2x, row by row, over a corpus of
/// text: fonts, sizes, synthetic bold and oblique, fallbacks, emoji, and opaque and translucent
/// colors over light, dark and colored pages; and of rounded boxes and overflow clips. It is the yardstick for drawing text as WebKit
/// does (Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget.md, Verification).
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

  /// Rows that don't match WebKit yet: the largest channel difference and the pixels that differ.
  static let baseline: [String: (maximum: Int, pixels: Int)] = [
    // One pixel of a synthetic bold oblique "3" in Chalkduster.
    "chalk24bi-white-black": (2, 1), "chalk24bi-red-gray": (1, 1),
    "chalk24bi-yellow-blue": (1, 1), "chalk24bi-redA-blue": (2, 2),
    "chalk24bi-whiteA-gray": (1, 2), "latinbi-chalk": (2, 1), "latinbi-chalk-x3": (2, 1),
    // Rounded corners and rounded clips, antialiased by a distance field rather than covered by
    // area as Core Graphics covers them: a few dozen levels at their edge pixels.
    "round8": (35, 132), "round-pill": (32, 244), "round-border": (63, 216),
    "round-corners": (36, 95), "round-ellipse": (30, 301), "round-percent": (33, 620),
    "clip-round": (32, 188), "clip-round-border": (51, 302), "clip-nested": (31, 132),
    "clip-text": (33, 155), "clip-absolute": (32, 154),
    // A fractional box, which WebKit snaps to whole pixels and LDTX doesn't yet.
    "round-frac": (157, 276),
    // Paintings: where sides meet and at rounded inner edges, Core Graphics antialiases each
    // side and the background apart, where WebKit paints them together.
    "border-sides": (56, 64), "border-round-sides": (64, 36), "border-double": (1, 32),
    "border-groove": (1, 48), "border-inset": (46, 32), "grad-round": (63, 11634),
    // Shadows blurred by three box blurs that are not WebKit's own, and hard shadows' corners.
    "shadow-hard": (24, 4), "shadow-blur": (9, 10564), "shadow-round": (41, 8704),
    "shadow-inset": (18, 6160),
    // Gradients interpolated in a level or a few apart, and a repeating gradient's hard stops
    // on pixel centers, which WebKit gives to the stop that ends there.
    "grad-angle": (6, 8398), "grad-radial": (3, 5329), "grad-conic": (2, 12222),
    "grad-repeating": (255, 64),
    // Decorations: the edges of the gaps an underline leaves for the ink, and of the lines where
    // a glyph's antialiasing meets them.
    "text-underline": (255, 72), "text-underline-noskip": (97, 7),
    "text-underline-thick": (235, 62),
    "text-overline": (85, 5), "text-through": (80, 6), "text-double": (100, 6),
    "text-wavy": (98, 10),
    // Text painted with Core Graphics, blurred by three box blurs, and where a stroke meets the
    // glyphs filled under it.
    "text-shadow-blur": (27, 8934), "text-stroke": (220, 1951), "text-stroke-only": (5, 153),
    "text-emphasis": (30, 566), "text-emphasis-open": (7, 226),
    // Outlines at their corners, a filter's blur by three box blurs, and the antialiased edges
    // of rounded clip paths.
    "outline-solid": (37, 12), "outline-double": (1, 32), "outline-round": (36, 574),
    "filter-blur": (5, 17232), "filter-drop": (24, 3789), "clip-circle": (90, 160),
    "clip-ellipse": (31, 404), "clip-inset": (31, 124), "clip-children": (35, 244),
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
    // Letter-spaced text, laid out with CoreText's kern (Packages/LDTXWebWidget/Sources/LDTXWebWidget/docs/web-widget-display-list.md, H29).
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
    // Boxes with rounded corners, each corner its own ellipse, and borders. The row's own div is
    // the box.
    for (name, style) in [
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
        "round-frac",
        "width:40.5px;height:30.25px;margin:10.75px 0 0 12.25px;border-radius:8px;"
          + "background:rgb(0,0,0)"
      ),
      (
        "round-corners",
        "width:60px;height:30px;margin-top:13px;background:rgb(0,0,255);"
          + "border-radius:0 12px 4px 8px"
      ),
      (
        "round-ellipse",
        "width:120px;height:40px;margin-top:8px;background:rgb(220,20,60);"
          + "border-radius:40px 10px / 20px 6px"
      ),
      (
        "round-percent",
        "width:120px;height:40px;margin-top:8px;background:rgb(20,40,120);border-radius:50%"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: ""))
    }
    // Overflow clips, square and rounded, of a box larger than the clip and of text. The row's
    // own div is the clip.
    let wide =
      "<div style='width:90px;height:40px;margin:-5px 0 0 -10px;background:rgb(220,20,60)'></div>"
    for (name, style, text) in [
      ("clip-plain", "width:60px;height:30px;margin-top:13px;overflow:hidden", wide),
      (
        "clip-round", "width:60px;height:30px;margin-top:13px;overflow:hidden;border-radius:12px",
        wide
      ),
      (
        "clip-round-border",
        "box-sizing:border-box;width:60px;height:30px;margin-top:13px;overflow:hidden;"
          + "border-radius:12px;border:4px solid rgb(0,0,0)", wide
      ),
      (
        "clip-nested",
        "width:80px;height:40px;margin-top:8px;overflow:hidden;border-radius:16px",
        "<div style='width:60px;height:60px;margin-left:30px;overflow:hidden;border-radius:10px'>"
          + wide + "</div>"
      ),
      (
        "clip-text",
        "width:70px;height:30px;margin-top:13px;overflow:hidden;border-radius:10px;"
          + "background:rgb(0,0,0);font:400 24px system-ui;line-height:30px;color:rgb(255,255,255)",
        "Illuminate"
      ),
      // An absolutely positioned box escapes a clip inside its containing block, the row's div.
      (
        "clip-absolute", "",
        "<div style='width:60px;height:30px;margin-top:13px;overflow:hidden;border-radius:12px'>"
          + wide + "<div style='position:absolute;left:40px;top:20px;width:60px;height:20px;"
          + "background:rgb(0,0,255)'></div></div>"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: text))
    }
    // Paintings that Core Graphics paints into textures: borders other than one solid width
    // and color, box shadows and gradient backgrounds. The row's own div is the box.
    let box = "width:100px;height:32px;margin:12px 0 0 12px;"
    for (name, style) in [
      (
        "border-sides",
        box + "border-style:solid;border-width:2px 4px 6px 8px;"
          + "border-color:rgb(220,20,60) rgb(0,0,255) rgb(0,128,0) rgb(0,0,0)"
      ),
      (
        "border-round-sides",
        box + "border:solid rgb(0,0,255);border-width:2px 6px;border-radius:10px"
      ),
      ("border-dashed", box + "border:3px dashed rgb(0,0,0)"),
      ("border-dotted", box + "border:4px dotted rgb(220,20,60)"),
      ("border-double", box + "border:6px double rgb(0,0,0)"),
      ("border-groove", box + "border:6px groove rgb(120,160,200)"),
      ("border-inset", box + "border:4px inset rgb(120,160,200)"),
      ("shadow-hard", box + "background:rgb(255,220,0);box-shadow:6px 4px 0 rgb(0,0,255)"),
      (
        "outline-solid",
        box + "background:rgb(255,220,0);outline:3px solid rgb(0,0,255);outline-offset:2px"
      ),
      ("outline-dashed", box + "outline:2px dashed rgb(220,20,60)"),
      ("outline-double", box + "outline:6px double rgb(0,0,0)"),
      (
        "outline-round",
        box
          + "background:rgb(255,220,0);border-radius:10px;outline:3px solid rgb(0,0,255);outline-offset:2px"
      ),
      ("filter-blur", box + "background:rgb(0,0,255);filter:blur(4px)"),
      ("filter-drop", box + "background:rgb(255,220,0);filter:drop-shadow(rgb(0,0,0) 4px 4px 3px)"),
      ("clip-circle", box + "background:rgb(220,20,60);clip-path:circle(40%)"),
      ("clip-ellipse", box + "background:rgb(220,20,60);clip-path:ellipse(40px 12px at 60% 50%)"),
      ("clip-inset", box + "background:rgb(220,20,60);clip-path:inset(4px 10px round 8px)"),
      (
        "clip-polygon",
        box + "background:rgb(220,20,60);clip-path:polygon(50% 0, 100% 100%, 0 100%)"
      ),
      ("shadow-blur", box + "background:rgb(255,255,255);box-shadow:0 0 8px rgb(0,0,0)"),
      (
        "shadow-round",
        box
          + "background:rgb(20,40,120);border-radius:8px;box-shadow:4px 4px 6px 2px rgba(0,0,0,0.5)"
      ),
      ("shadow-inset", box + "background:rgb(255,255,255);box-shadow:inset 4px 4px 6px rgb(0,0,0)"),
      ("grad-linear", box + "background:linear-gradient(to right,rgb(255,0,0),rgb(0,0,255))"),
      (
        "grad-angle",
        box + "background:linear-gradient(30deg,rgb(255,0,0) 20%,rgb(255,220,0),rgb(0,0,255) 80%)"
      ),
      (
        "grad-corner",
        box + "background:linear-gradient(to bottom right,rgb(0,128,0),rgb(255,255,255))"
      ),
      (
        "grad-radial",
        box + "background:radial-gradient(circle at 30% 40%,rgb(255,220,0),rgb(220,20,60) 30px)"
      ),
      ("grad-ellipse", box + "background:radial-gradient(rgb(255,255,255),rgb(20,40,120))"),
      (
        "grad-conic",
        box
          + "background:conic-gradient(from 45deg,rgb(255,0,0),rgb(255,220,0),rgb(0,0,255),rgb(255,0,0))"
      ),
      (
        "grad-repeating",
        box + "background:repeating-linear-gradient(45deg,rgb(255,0,0) 0 6px,rgb(0,0,255) 6px 12px)"
      ),
      (
        "grad-round",
        box + "background:linear-gradient(rgb(255,220,0),rgb(220,20,60));border-radius:12px;"
          + "border:3px solid rgb(0,0,0)"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: ""))
    }
    // A clip path cuts what the element holds.
    rows.append(
      Row(
        name: "clip-children", style: box + "clip-path:circle(16px at 30px 16px)",
        background: (255, 255, 255),
        text: "<div style='width:80px;height:32px;background:rgb(0,0,255)'></div>"))
    // Text shadows, strokes, decorations and emphasis marks.
    let latin = "font: 400 20px Helvetica;color:rgb(0,0,0)"
    let underline = latin + ";text-decoration-line:underline"
    for (name, style, sample) in [
      ("text-underline", underline, "Typography jumps 123"),
      (
        "text-underline-noskip", underline + ";text-decoration-skip-ink:none",
        "Typography jumps 123"
      ),
      (
        "text-underline-thick", underline + ";text-decoration:underline 3px rgb(220,20,60)",
        "Typography"
      ),
      ("text-overline", latin + ";text-decoration-line:overline", "Overline 123"),
      ("text-through", latin + ";text-decoration-line:line-through", "Line through 123"),
      ("text-double", underline + ";text-decoration-style:double", "Double 123"),
      ("text-dotted", underline + ";text-decoration-style:dotted", "Dotted 123"),
      ("text-dashed", underline + ";text-decoration-style:dashed", "Dashed 123"),
      ("text-wavy", underline + ";text-decoration-style:wavy", "Wavy 123"),
      ("text-shadow-hard", latin + ";text-shadow:2px 2px 0 rgb(220,20,60)", "Shadow 123"),
      ("text-shadow-blur", latin + ";text-shadow:2px 3px 4px rgb(0,0,255)", "Shadow 123"),
      ("text-stroke", latin + ";-webkit-text-stroke:1px rgb(220,20,60)", "Stroke 123"),
      (
        "text-stroke-only",
        "font: 700 32px Helvetica;-webkit-text-stroke:2px rgb(0,0,0);-webkit-text-fill-color:transparent",
        "Outline"
      ),
      (
        "text-emphasis",
        "font: 400 20px \"Hiragino Sans\";color:rgb(0,0,0);-webkit-text-emphasis:filled circle rgb(220,20,60)",
        "文字漢字 東京"
      ),
      (
        "text-emphasis-open",
        "font: 400 20px \"Hiragino Sans\";color:rgb(0,0,0);-webkit-text-emphasis:open dot",
        "文字漢字"
      ),
    ] {
      rows.append(Row(name: name, style: style, background: (255, 255, 255), text: sample))
    }
    return rows
  }

  /// The most rows on one page, whose canvas must fit a Metal texture at the 2x scale.
  nonisolated static let rowsPerPage = 120

  func testCanvasMatchesWebKit() async throws {
    guard ProcessInfo.processInfo.environment["LDTX_WEB_WIDGET_PIXEL_COMPARISON"] != nil
    else { throw XCTSkip("Set LDTX_WEB_WIDGET_PIXEL_COMPARISON to compare with WebKit.") }
    let rows = Self.rows
    func attach(_ data: Data, named name: String) {
      let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.data")
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
    }
    var compared: [(name: String, maximum: Int, pixels: Int)] = []
    for (page, start) in stride(from: 0, to: rows.count, by: Self.rowsPerPage).enumerated() {
      let comparison = try await compare(
        Array(rows[start..<min(start + Self.rowsPerPage, rows.count)]))
      attach(Data(comparison.report.utf8), named: "report-\(page).tsv")
      attach(Data(comparison.diffs.utf8), named: "diffs-\(page).tsv")
      for (name, (ours, theirs)) in comparison.rgb.sorted(by: { $0.key < $1.key }) {
        attach(Data(theirs), named: "\(name).webkit.rgb")
        attach(Data(ours), named: "\(name).ldtx.rgb")
      }
      compared += comparison.rows
    }
    for row in compared {
      let allowed = Self.baseline[row.name] ?? (0, 0)
      XCTAssertLessThanOrEqual(row.maximum, allowed.maximum, "\(row.name): largest difference")
      XCTAssertLessThanOrEqual(row.pixels, allowed.pixels, "\(row.name): pixels that differ")
      if row.maximum < allowed.maximum || row.pixels < allowed.pixels {
        XCTFail(
          "\(row.name) improved to (\(row.maximum), \(row.pixels)); tighten its baseline")
      }
    }
    XCTAssertEqual(Set(Self.baseline.keys).subtracting(compared.map(\.name)), [])
  }

  /// Draws `rows` on one page in WebKit and in LDTX and compares them.
  private func compare(_ rows: [Row]) async throws -> Comparison {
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
    let canvas = try Self.readBack(try XCTUnwrap(renderer.canvas), device: device)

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
