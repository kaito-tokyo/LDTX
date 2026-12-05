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

    #expect(destination.x == 120)
    #expect(destination.y == 80)
    #expect(destination.scaleX == 1.5)
    #expect(destination.scaleY == 1.5)
  }

  @Test("LUB-1001: Clock outline color parsing") func clockOutlineColorParsing() {
    #expect(ClockOutlineColor.parse("#10203080") != nil)
    #expect(ClockOutlineColor.parse("rgba(16, 32, 48, 0.5)") != nil)
    #expect(ClockOutlineColor.parse("transparent") == .clear)
    #expect(ClockOutlineColor.parse("invalid") == nil)
  }

  @Test("LUB-1072: Web Widget program component round-trips through its codec")
  func webWidgetRoundTrips() throws {
    let component = ProgramComponent.webWidget(
      WebWidgetComponent(
        url: "https://example.com/widget", viewportWidth: 400, viewportHeight: 300,
        frameRate: 24, destinationX: 0.25, destinationY: -0.5, destinationWidth: 0.4,
        destinationHeight: -0.3))

    let decoded = try JSONDecoder().decode(
      ProgramComponent.self, from: JSONEncoder().encode(component))

    #expect(decoded == component)
    #expect(component.definition == .webWidget)
    #expect(ProgramComponentDefinition.allCases.contains(.webWidget))
    #expect(
      ProgramComponent.defaultComponent(for: .webWidget) == .webWidget(WebWidgetComponent()))
  }

  @Test("LUB-1072: Web Widget without a frame rate uses the default frame rate")
  func webWidgetDefaultsFrameRate() throws {
    let data = Data(#"{"id":"webWidget","parameters":{"url":"https://example.com"}}"#.utf8)

    let decoded = try JSONDecoder().decode(ProgramComponent.self, from: data)

    guard case .webWidget(let widget) = decoded else {
      Issue.record("Expected a Web Widget component")
      return
    }
    #expect(widget.url == "https://example.com")
    #expect(widget.frameRate == WebWidgetComponent.defaultFrameRate)
    #expect(WebWidgetComponent.defaultFrameRate == 30)
  }

}
