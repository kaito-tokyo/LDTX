// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreMedia
import Foundation
import LDTXCorelibs
import LDTXWorkspaceAppletModel
@testable import LDTXWorkspaceAppletService
import Synchronization
import Testing

@Suite(.tags(.easy))
struct WorkspaceLiveTranscriptUnitTestSuite {
  @Test("Successive speech inputs start exactly at the preceding buffer's end")
  func continuousSpeechInput() {
    var clock = WorkspaceSpeechInputClock()
    for index in 0..<100 {
      let time = clock.next(frameCount: 512, sampleRate: 48_000)
      #expect(time.sampleTime == AVAudioFramePosition(index * 512))
    }
  }

  @Test("Changing sample rate rounds forward and continues at the new rate")
  func speechInputRateChange() {
    var clock = WorkspaceSpeechInputClock()
    _ = clock.next(frameCount: 512, sampleRate: 48_000)
    let time = clock.next(frameCount: 128, sampleRate: 44_100)
    #expect(time.sampleRate == 44_100)
    #expect(time.sampleTime == 471)
    #expect(clock.next(frameCount: 256, sampleRate: 44_100).sampleTime == 599)
  }

  enum ResultKind: Sendable { case volatile, final }

  struct Case: Sendable, CustomTestStringConvertible {
    let finalized: String
    let result: String
    let kind: ResultKind
    let published: String
    var testDescription: String { "\(finalized) + \(result) → \(published)" }
  }

  @Test(
    "LUB-1084: Show recognized words at once and correct them when finalized",
    arguments: [
      Case(finalized: "今日は", result: "ランク", kind: .volatile, published: "今日はランク"),
      Case(finalized: "今日は", result: "ランクマッチ。", kind: .final, published: "今日はランクマッチ。"),
      Case(finalized: "配信は", result: "LDTX で", kind: .volatile, published: "配信はLDTXで"),
      Case(finalized: "Hello", result: " world", kind: .final, published: "Hello world"),
    ])
  func showAndCorrect(_ testCase: Case) {
    var transcript = WorkspaceLiveTranscript(maximumLength: 60)
    transcript.finalize(testCase.finalized)
    transcript.update(volatile: "仮の文字")
    switch testCase.kind {
    case .volatile: transcript.update(volatile: testCase.result)
    case .final: transcript.finalize(testCase.result)
    }
    #expect(transcript.text == testCase.published)
  }

  @Test("LUB-1084: Keep only the most recent characters")
  func keepRecentCharacters() {
    var transcript = WorkspaceLiveTranscript(maximumLength: 5)
    transcript.finalize("あいうえお、")
    transcript.update(volatile: "かきくけ")
    #expect(transcript.text == "かきくけ")
    transcript.update(volatile: "かきくけこ")
    #expect(transcript.text == "かきくけこ")
    for _ in 0..<100 { transcript.finalize("さしすせそ。") }
    #expect(transcript.text == "しすせそ。")
    #expect(transcript.finalized.count < 100)
  }

  @Test("LUB-1084: Declare the text variable of a Live Transcription Vision")
  func declareTextVariable() {
    let definition = Ldtx_Workspace_V4_WorkspaceDefinitionV4.with {
      $0.visions = [WorkspaceLiveTranscriptionFeatureIntegrationTestSuite.vision(id: 31)]
    }
    let store = [LDTXVariableKey: String](definition: definition)
    #expect(store == [LDTXVariableKey(visionID: 31, item: .text): ""])
  }

  @Test(
    "LUB-1084: Request finalization when speech ends",
    arguments: [
      ([0.9, 0.8, 0.2], [false, false, true]),
      ([0.9, 0.2, 0.1, 0.9, 0.3], [false, true, false, false, true]),
      ([0.2, 0.4, 0.1], [false, false, false]),
      ([0.5, 0.49], [false, true]),
    ])
  func requestFinalizationWhenSpeechEnds(confidences: [Double], requests: [Bool]) {
    var detector = WorkspaceSpeechPauseDetector()
    #expect(confidences.map { detector.consume(speechConfidence: $0) } == requests)
  }
}

@Suite(.tags(.hard), .timeLimit(.minutes(1)))
struct WorkspaceSpeechEndDetectorIntegrationTestSuite {
  @Test("LUB-1084: Classify captured audio to find the end of speech")
  func classifyCapturedAudio() throws {
    // Interleaved stereo Float32 at 48 kHz, as the capture delivers it.
    let format = try #require(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
    let detector = try WorkspaceSpeechEndDetector(inputFormat: format)
    var requested = false
    for _ in 0..<200 {
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
      buffer.frameLength = 480
      requested = detector.analyze(buffer) || requested
    }
    // Two seconds of silence contain no speech, so no end of speech is reported.
    #expect(!requested)
  }
}

@MainActor
@Suite(.tags(.easy), .timeLimit(.minutes(1)))
struct WorkspaceLiveTranscriptionFeatureIntegrationTestSuite {
  /// Publishes the texts it is given once the audio subscription starts, then waits.
  final class ScriptedEngine: WorkspaceLiveTranscriptionEngine {
    let texts: [String]
    let error: (any Error)?
    let runs = Mutex<[WorkspaceLiveTranscriptionConfiguration]>([])

    init(texts: [String] = [], error: (any Error)? = nil) {
      self.texts = texts
      self.error = error
    }

    func run(
      configuration: WorkspaceLiveTranscriptionConfiguration,
      audio: AsyncStream<WorkspaceLiveTranscriptionAudio>,
      ready: @escaping @Sendable () -> Void,
      publish: @escaping @Sendable (String) -> Void
    ) async throws {
      runs.withLock { $0.append(configuration) }
      if let error { throw error }
      ready()
      for text in texts { publish(text) }
      for await _ in audio {}
    }
  }

  final class Recorder {
    var texts: [Int64: [String]] = [:]
    var failures: [Int64: String] = [:]
    var subscriptions: [String] = []
    var cancellations = 0
  }

  nonisolated static func vision(
    id: Int64 = 21, device: Int64? = 7, locale: String = "ja-JP"
  ) -> Ldtx_Workspace_V4_VisionWrapper {
    .with {
      $0.vision = .liveTranscriptionVision(
        .with {
          $0.internalID = id
          $0.displayName = "Transcript"
          $0.audioInputDeviceInternalIDIfPresent = device
          $0.locale = locale
        })
    }
  }

  static func context(
    _ recorder: Recorder, uid: String? = "mic"
  ) -> WorkspaceLiveTranscriptionContext {
    WorkspaceLiveTranscriptionContext(
      audioDeviceUID: { $0 == 7 ? uid : nil },
      subscribeAudio: { uid, _, _ in
        recorder.subscriptions.append(uid)
        return .init { recorder.cancellations += 1 }
      },
      reportText: { id, text in recorder.texts[id, default: []].append(text) },
      reportFailure: { id, error in recorder.failures[id] = error.localizedDescription })
  }

  @Test("LUB-1084: Publish transcription to the Vision text variable")
  func publishToTextVariable() async throws {
    let recorder = Recorder()
    let engine = ScriptedEngine(texts: ["今", "今日", "今日は"])
    let feature = WorkspaceV4LiveTranscriptionFeature(engine: engine)
    feature.synchronize(visions: [Self.vision()], context: Self.context(recorder))
    #expect(recorder.subscriptions == ["mic"])
    try await waitUntil { recorder.texts[21]?.last == "今日は" }
    // Updates within one publishing interval are coalesced.
    #expect((recorder.texts[21]?.count ?? 0) < 3)
    #expect(engine.runs.withLock { $0 }.first?.locale == "ja-JP")
    await feature.stop()
    #expect(recorder.cancellations == 1)
  }

  @Test("LUB-1084: Report a transcription failure as a Vision issue")
  func reportFailure() async throws {
    let recorder = Recorder()
    let feature = WorkspaceV4LiveTranscriptionFeature(
      engine: ScriptedEngine(error: WorkspaceLiveTranscriptionError.unsupportedLocale("xx")))
    feature.synchronize(visions: [Self.vision()], context: Self.context(recorder))
    try await waitUntil { recorder.failures[21] != nil }
    #expect(recorder.cancellations == 1)
    await feature.stop()
  }

  @Test("LUB-1084: Restart transcription when its definition or device changes")
  func restartOnChanges() async throws {
    let recorder = Recorder()
    let engine = ScriptedEngine()
    let feature = WorkspaceV4LiveTranscriptionFeature(engine: engine)
    let context = Self.context(recorder)
    feature.synchronize(visions: [Self.vision()], context: context)
    feature.synchronize(visions: [Self.vision()], context: context)
    #expect(recorder.subscriptions.count == 1)
    feature.synchronize(visions: [Self.vision(locale: "en-US")], context: context)
    #expect(recorder.subscriptions.count == 2)
    #expect(recorder.cancellations == 1)
    feature.synchronize(visions: [Self.vision(device: nil)], context: context)
    #expect(recorder.subscriptions.count == 2)
    #expect(recorder.failures[21] != nil)
    feature.synchronize(visions: [], context: context)
    #expect(feature.sessionVisionIDs.isEmpty)
    await feature.stop()
    #expect(recorder.cancellations == 2)
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Condition was not met.")
  }
}
