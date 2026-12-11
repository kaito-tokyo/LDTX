// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LDTXCorelibs
@testable import LDTXWorkspaceAppletUI
import SwiftUI
import Testing

@Suite("Extended sRGB color conversion", .tags(.medium))
struct ExtendedSRGBColorUnitTestSuite {
  @Test("Uses defaults for missing components", arguments: [0, 1, 2, 3])
  func usesDefaultsForMissingComponents(component: Int) throws {
    var color = Ldtx_Workspace_V4_Color.with {
      $0.red = 0
      $0.green = 0
      $0.blue = 0
      $0.alpha = 0
    }
    switch component {
    case 0: color.red = nil
    case 1: color.green = nil
    case 2: color.blue = nil
    default: color.alpha = nil
    }
    let converted = try require(color.extendedSRGBNSColor)
    expectEqual(converted.redComponent, 0)
    expectEqual(converted.greenComponent, 0)
    expectEqual(converted.blueComponent, 0)
    expectEqual(converted.alphaComponent, 0)
    expectTrue(color.extendedSRGBSwiftUIColor != nil)
  }

  @Test("Uses defaults for opaque black")
  func usesDefaultsForOpaqueBlack() throws {
    let color = Ldtx_Workspace_V4_Color.with { $0.alpha = 1 }
    let converted = try require(color.extendedSRGBNSColor)
    expectTrue(
      converted.redComponent == 0 && converted.greenComponent == 0 && converted.blueComponent == 0)
    expectEqual(converted.alphaComponent, 1)
    expectTrue((color.red == nil) && (color.green == nil) && (color.blue == nil))
  }

  @Test("Preserves explicit zero and extended components")
  func preservesExplicitZeroAndExtendedComponents() throws {
    let source = Ldtx_Workspace_V4_Color.with {
      $0.red = -0.25
      $0.green = 1.5
      $0.blue = 0
      $0.alpha = 0
    }
    let nsColor = try require(source.extendedSRGBNSColor)
    expectEqual(nsColor.colorSpace, .extendedSRGB)
    let restored = try require(Ldtx_Workspace_V4_Color(extendedSRGBNSColor: nsColor))
    expectTrue(
      (restored.red != nil) && (restored.green != nil) && (restored.blue != nil)
        && (restored.alpha != nil))
    expectEqual(restored.red, source.red)
    expectEqual(restored.green, source.green)
    expectEqual(restored.blue, 0)
    expectEqual(restored.alpha, 0)
  }

  @Test("Converts other color spaces")
  func convertsOtherColorSpaces() throws {
    let source = NSColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 0.8)
    let value = try require(Ldtx_Workspace_V4_Color(extendedSRGBNSColor: source))
    expectTrue(abs(try #require(value.red) - 0.2) < 0.00001)
    expectTrue(abs(try #require(value.green) - 0.4) < 0.00001)
    expectTrue(abs(try #require(value.blue) - 0.6) < 0.00001)
    expectTrue(abs(try #require(value.alpha) - 0.8) < 0.00001)
  }

  @Test("SwiftUI bridge uses extended sRGB")
  func swiftUIBridgeUsesExtendedSRGB() throws {
    let source = Ldtx_Workspace_V4_Color.with {
      $0.red = -0.25
      $0.green = 1.5
      $0.blue = 0.3
      $0.alpha = 0.8
    }
    let color = try require(source.extendedSRGBSwiftUIColor)
    let restored = try require(Ldtx_Workspace_V4_Color(extendedSRGBSwiftUIColor: color))
    expectTrue(abs(try #require(restored.red) - (#require(source.red))) < 0.00001)
    expectTrue(abs(try #require(restored.green) - (#require(source.green))) < 0.00001)
    expectTrue(abs(try #require(restored.blue) - (#require(source.blue))) < 0.00001)
    expectTrue(abs(try #require(restored.alpha) - (#require(source.alpha))) < 0.00001)
  }
}
