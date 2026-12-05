// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXCorelibs
import LDTXProgramRuntime
import LDTXVideoComposition
import XCTest

/// Runs a real page through the Workspace's Web Widget pool and a canvas's overlay producer, in
/// the app host where the LDTXWebWidget scripts resolve. Needs a logged-in macOS session with
/// WebKit, like the LDTXWebWidget host tests.
@MainActor
final class WebWidgetOverlayHostedTests: XCTestCase {
  func testSavedPageReachesCanvasAsOverlayTexture() async throws {
    let pool = WebWidgetSessionPool()
    let producer = ProgramOverlayProducer(webWidgets: pool.board)
    defer {
      pool.retireAll()
      producer.stop()
    }
    let html =
      "<body style='margin:0'><div style='width:16px;height:16px;background:rgb(255,0,0)'>"
      + "</div></body>"
    let url =
      "data:text/html," + html.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    let component = WebWidgetComponent(
      url: url, viewportWidth: 32, viewportHeight: 32, frameRate: 30, destinationX: 0,
      destinationY: 0, destinationWidth: 0.5, destinationHeight: 0.5)

    pool.synchronize(["v4-9": component])
    producer.update(
      configuration: ProgramRuntimeConfiguration(
        composite: CompositeProgramDefinition(steps: [
          CompositeProgramStep(id: "v4-9", component: .webWidget(component))
        ]),
        audioChannels: [], canvasWidth: 64, canvasHeight: 64, outputWidth: 64, outputHeight: 64,
        frameRate: 30, timeSeconds: 0, videoPTSMasterCameraID: nil, cameraIDsByInputKey: [:],
        cameraInputColorOverrides: [:], backgroundRemovalInputKeys: []))

    let deadline = ContinuousClock.now + .seconds(15)
    while producer.textures.snapshot()["v4-9"] == nil, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    let texture = try XCTUnwrap(producer.textures.snapshot()["v4-9"])
    XCTAssertEqual(texture.destinationRect, SIMD4<UInt32>(0, 0, 32, 32))
    XCTAssertEqual(texture.colorTexture.width, 32)
  }
}
