// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreImage
import Foundation
@testable import LDTXVision
import Testing
import Vision

@Suite(.tags(.hard))
struct VisionOCRConfigurationUnitTestSuite {
  @Test("LUB-1023: Explicit languages and recognition options are preserved")
  func explicitLanguagesAndRecognitionOptionsArePreserved() async {
    let service = VisionOCRService()
    let request = service.makeRequest(
      configuration: .init(
        recognitionLanguages: ["en-US", "ja-JP"],
        usesLanguageCorrection: true, customWords: ["LDTX"], minimumTextHeight: 0.1))
    expectEqual(request.recognitionLevel, .accurate)
    expectEqual(
      request.recognitionLanguages,
      [
        Locale.Language(identifier: "en-US"), Locale.Language(identifier: "ja-JP"),
      ])
    expectTrue(request.usesLanguageCorrection)
    expectEqual(request.customWords, ["LDTX"])
    expectEqual(request.minimumTextHeightFraction, 0.1)
  }

  @Test("LUB-1023: Automatic languages use accurate recognition")
  func automaticLanguagesUseAccurateRecognition() async {
    let request = VisionOCRService().makeRequest(
      configuration: .init(
        recognitionLanguages: [], usesLanguageCorrection: false))
    expectTrue(request.automaticallyDetectsLanguage)
    expectEqual(request.recognitionLevel, .accurate)
    expectTrue(!request.usesLanguageCorrection)
  }

  @Test("LUB-1023: Cancelled task rejects recognition before vision runs")
  func cancelledTaskRejectsRecognitionBeforeVisionRuns() async {
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      try await VisionOCRService().recognizeText(
        in: CIImage.empty(),
        configuration: .init(
          recognitionLanguages: [], usesLanguageCorrection: false)
      )
    }
    await #expect(throws: CancellationError.self) { try await task.value }
  }
}
