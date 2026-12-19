// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LDTXInternalProtocols
import LDTXVideoRendering
import Metal
import Testing

@Suite("Metal bundle library", .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct MetalBundleLibraryIntegrationTestSuite {
  @Test("LUB-1021.5: A framework loads its compiled shaders")
  func frameworkLoadsCompiledShaders() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    _ = try PreviewRegionPipeline.make(device: device)
  }

  @Test("LUB-1021.5: A bundle without compiled shaders is reported by name")
  func missingLibraryIsReportedByName() throws {
    let device = try require(MTLCreateSystemDefaultDevice())
    let error = #expect(throws: MetalBundleLibraryError.self) {
      try MetalBundleLibrary.make(device: device, bundleOf: NSString.self)
    }
    expectEqual(error?.bundle, Bundle(for: NSString.self).bundleURL.lastPathComponent)
    expectTrue(error?.cause.isEmpty == false)
  }
}
