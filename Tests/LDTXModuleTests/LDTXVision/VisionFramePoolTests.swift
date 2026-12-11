// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import CoreVideo
import LDTXVision
import Testing

@Suite(.tags(.medium))
struct VisionFramePoolUnitTestSuite {
  @Test("LUB-1023: OCR copy uses configured subsampling and one slot")
  func ocrCopyUsesConfiguredSubsamplingAndOneSlot() throws {
    let copier = VisionOCRFrameCopier()
    let image = CIImage(color: .white)
      .cropped(to: CGRect(x: 0, y: 0, width: 1_920, height: 1_080))

    var first = copier.copy(image: image, subsamplingRate: 2)
    expectEqual(CVPixelBufferGetWidth(try #require(first).pixelBuffer), 960)
    expectEqual(CVPixelBufferGetHeight(try #require(first).pixelBuffer), 540)
    expectTrue(copier.copy(image: image, subsamplingRate: 1) == nil)

    first = nil
    let second = try require(copier.copy(image: image, subsamplingRate: 4))
    expectEqual(CVPixelBufferGetWidth(second.pixelBuffer), 480)
    expectEqual(CVPixelBufferGetHeight(second.pixelBuffer), 270)
  }
}
