// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@testable import LDTXBackgroundSegmentation
import Testing

@Suite(.tags(.easy))
struct BackgroundRemovalMaskRefinerUnitTestSuite {
  @Test("LUB-1010: Refinement gives each texel the foreground share of its 5x5 window")
  func refinementGivesEachTexelTheForegroundShareOfItsWindow() {
    // One foreground texel in the middle of a 9x9 background.
    var probability = [Float16](repeating: 0, count: 81)
    probability[4 * 9 + 4] = 1
    let share = refine(probability, width: 9, height: 9)

    for y in 0..<9 {
      for x in 0..<9 {
        let insideWindow = abs(x - 4) <= 2 && abs(y - 4) <= 2
        expectEqual(share[y * 9 + x], insideWindow ? 10 : 0, "x=\(x) y=\(y)")
      }
    }
  }

  @Test("LUB-1010: Refinement counts only texels inside the mask")
  func refinementCountsOnlyTexelsInsideTheMask() {
    // A corner texel sees a 3x3 window, an edge texel 3x5 and an inner texel 5x5.
    var probability = [Float16](repeating: 0, count: 81)
    probability[0] = 1
    let share = refine(probability, width: 9, height: 9)

    expectEqual(share[0], BackgroundRemovalMaskRefiner.unorm8(count: 1, inside: 9))
    expectEqual(share[2], BackgroundRemovalMaskRefiner.unorm8(count: 1, inside: 15))
    expectEqual(share[2 * 9 + 2], BackgroundRemovalMaskRefiner.unorm8(count: 1, inside: 25))
    expectEqual(share[3], 0)

    let foreground = refine([Float16](repeating: 1, count: 3), width: 3, height: 1)
    expectEqual(foreground, [255, 255, 255])
  }

  @Test("LUB-1010: Refinement treats the threshold as foreground and not-a-number as background")
  func refinementTreatsTheThresholdAsForegroundAndNotANumberAsBackground() {
    let share = refine([0.5, 0.4995, .nan, -.infinity, .infinity], width: 1, height: 5)

    // Only 0.5 and +infinity are foreground; the ends of the 1x5 mask see three texels each.
    expectEqual(share[0], BackgroundRemovalMaskRefiner.unorm8(count: 1, inside: 3))
    expectEqual(share[2], BackgroundRemovalMaskRefiner.unorm8(count: 2, inside: 5))
    expectEqual(share[4], BackgroundRemovalMaskRefiner.unorm8(count: 1, inside: 3))
  }

  @Test("LUB-1010: Refinement reads the probability through its strides")
  func refinementReadsTheProbabilityThroughItsStrides() {
    // A 2x3 probability stored column-major with padding: x stride 4, y stride 1.
    var stored = [Float16](repeating: .nan, count: 8)
    stored[0 * 4 + 1] = 1  // x = 0, y = 1
    stored[1 * 4 + 2] = 1  // x = 1, y = 2
    let refiner = BackgroundRemovalMaskRefiner(width: 2, height: 3)
    stored.withUnsafeBufferPointer {
      refiner.refine(probability: $0.baseAddress!, yStride: 1, xStride: 4)
    }

    expectEqual(
      refiner.share,
      [UInt8](repeating: BackgroundRemovalMaskRefiner.unorm8(count: 2, inside: 6), count: 6))
  }

  @Test("LUB-1010: An even share rounds up to the foreground")
  func anEvenShareRoundsUpToTheForeground() {
    expectEqual(BackgroundRemovalMaskRefiner.unorm8(count: 10, inside: 20), 128)
    expectEqual(BackgroundRemovalMaskRefiner.unorm8(count: 12, inside: 25), 122)
    expectEqual(BackgroundRemovalMaskRefiner.unorm8(count: 13, inside: 25), 133)
    expectEqual(BackgroundRemovalMaskRefiner.unorm8(count: 0, inside: 9), 0)
    expectEqual(BackgroundRemovalMaskRefiner.unorm8(count: 25, inside: 25), 255)
  }

  private func refine(_ probability: [Float16], width: Int, height: Int) -> [UInt8] {
    let refiner = BackgroundRemovalMaskRefiner(width: width, height: height)
    probability.withUnsafeBufferPointer {
      refiner.refine(probability: $0.baseAddress!, yStride: width, xStride: 1)
    }
    return refiner.share
  }
}
