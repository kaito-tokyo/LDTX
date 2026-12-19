// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import LDTXCorelibs
import Testing

#if os(Linux)
  import FoundationEssentials
#else
  import Foundation
#endif

@Suite
struct ProgramComponentPersistenceUnitTestSuite {
  @Test("LUB-1001: Input destination decodes legacy uniform scale")
  func inputDestinationDecodesLegacyUniformScale() throws {
    let data = Data(#"{"x":120,"y":80,"scale":1.5}"#.utf8)

    let destination = try JSONDecoder().decode(InputDeviceDestination.self, from: data)

    expectEqual(destination.x, 120)
    expectEqual(destination.y, 80)
    expectEqual(destination.scaleX, 1.5)
    expectEqual(destination.scaleY, 1.5)
  }

  @Test("LUB-1001: Clock outline color parsing") func clockOutlineColorParsing() {
    expectTrue(ClockOutlineColor.parse("#10203080") != nil)
    expectTrue(ClockOutlineColor.parse("rgba(16, 32, 48, 0.5)") != nil)
    expectEqual(ClockOutlineColor.parse("transparent"), .clear)
    expectTrue(ClockOutlineColor.parse("invalid") == nil)
  }

  @Test("LUB-1072: Web Widget program component round-trips through its codec")
  func webWidgetRoundTrips() throws {
    let component = ProgramComponent.webWidget(
      WebWidgetComponent(
        url: "https://example.com/widget", viewportWidth: 400, viewportHeight: 300,
        frameRate: 24, loopbackFetch: .ports([50021, 8080]), destinationX: 0.25, destinationY: -0.5,
        destinationWidth: 0.4,
        destinationHeight: -0.3))

    let decoded = try JSONDecoder().decode(
      ProgramComponent.self, from: JSONEncoder().encode(component))

    expectEqual(decoded, component)
    expectEqual(component.definition, .webWidget)
    expectTrue(ProgramComponentDefinition.allCases.contains(.webWidget))
    expectEqual(
      ProgramComponent.defaultComponent(for: .webWidget), .webWidget(WebWidgetComponent()))
  }

  @Test("LUB-1072: Web Widget without a frame rate uses the default frame rate")
  func webWidgetDefaultsFrameRate() throws {
    let data = Data(#"{"id":"webWidget","parameters":{"url":"https://example.com"}}"#.utf8)

    let decoded = try JSONDecoder().decode(ProgramComponent.self, from: data)

    guard case .webWidget(let widget) = decoded else {
      Issue.record("Expected a Web Widget component")
      return
    }
    expectEqual(widget.url, "https://example.com")
    expectEqual(widget.frameRate, WebWidgetComponent.defaultFrameRate)
    expectEqual(WebWidgetComponent.defaultFrameRate, 30)
    expectEqual(widget.loopbackFetch, .allPorts)
  }

  @Test("LUB-1002: An unrecognized loopback access mode denies access")
  func unrecognizedLoopbackAccessDenies() {
    var widget = Ldtx_Workspace_V4_WebWidgetComponent()
    widget.loopbackFetchAccess = .unrecognized(99)
    expectEqual(widget.loopbackFetch, .denied)
    widget.loopbackFetchAccess = .unspecified
    expectEqual(widget.loopbackFetch, .allPorts)
    widget.loopbackFetchAccess = nil
    expectEqual(widget.loopbackFetch, .allPorts)
  }

}
