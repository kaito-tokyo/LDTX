// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import LDTXVision
import Testing

@Suite(.tags(.easy)) struct VisionClassificationResultUnitTestSuite {
  @Test("LUB-1071: Chooses highest confidence and preserves first tie")
  func choosesHighestConfidenceAndPreservesFirstTie() {
    let result = VisionClassificationResult(candidates: [
      .init(label: "low", confidence: 0.1),
      .init(label: "first", confidence: 0.8),
      .init(label: "second", confidence: 0.8),
    ])
    expectEqual(result.topCandidate?.label, "first")
    expectEqual(result.topCandidate?.confidence, 0.8)
    expectEqual(result.displayText, "low: 10.0%\nfirst: 80.0%\nsecond: 80.0%")
    expectTrue(VisionClassificationResult(candidates: []).topCandidate == nil)
    expectEqual(VisionClassificationResult(candidates: []).displayText, "")
  }
}
