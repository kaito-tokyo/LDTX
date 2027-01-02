// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreMedia
import Foundation
import LDTXCorelibs
import OSLog
import SoundAnalysis
import Speech
import Synchronization

/// The settings of one Live Transcription Vision that its transcription depends on.
public struct WorkspaceLiveTranscriptionConfiguration: Equatable, Sendable {
  public var model: Ldtx_Workspace_V4_LiveTranscriptionVision.Model
  public var locale: String
  public var maximumTextLength: Int

  public init(
    model: Ldtx_Workspace_V4_LiveTranscriptionVision.Model, locale: String, maximumTextLength: Int
  ) {
    self.model = model
    self.locale = locale
    self.maximumTextLength = maximumTextLength
  }

  public init(vision: Ldtx_Workspace_V4_LiveTranscriptionVision) {
    self.init(
      model: vision.resolvedModel, locale: vision.locale ?? "",
      maximumTextLength: vision.resolvedMaximumTextLength)
  }
}

/// One buffer of audio from the transcribed Audio Input Device, copied out of the capture.
public struct WorkspaceLiveTranscriptionAudio: @unchecked Sendable {
  // The buffer is created for this value and never mutated after initialization.
  public let buffer: AVAudioPCMBuffer

  public init(buffer: AVAudioPCMBuffer) {
    self.buffer = buffer
  }

  /// Copies a captured sample buffer; returns nil for an empty or unreadable buffer.
  public init?(sampleBuffer: CMSampleBuffer) {
    guard let description = sampleBuffer.formatDescription else { return nil }
    let format = AVAudioFormat(cmAudioFormatDescription: description)
    let frames = CMSampleBufferGetNumSamples(sampleBuffer)
    guard frames > 0, frames <= Int(Int32.max),
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
    else { return nil }
    buffer.frameLength = AVAudioFrameCount(frames)
    let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
      sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
    guard status == noErr else { return nil }
    self.init(buffer: buffer)
  }
}

/// Transcribes a stream of audio, publishing the transcript text as it changes.
public protocol WorkspaceLiveTranscriptionEngine: Sendable {
  /// Runs until the audio ends, the task is cancelled, or transcription fails.
  ///
  /// - Parameters:
  ///   - ready: Called once the model is prepared and audio is being analyzed.
  ///   - publish: Called with the complete text to publish after each result.
  func run(
    configuration: WorkspaceLiveTranscriptionConfiguration,
    audio: AsyncStream<WorkspaceLiveTranscriptionAudio>,
    ready: @escaping @Sendable () -> Void,
    publish: @escaping @Sendable (String) -> Void
  ) async throws
}

public enum WorkspaceLiveTranscriptionError: Error, LocalizedError, Equatable, Sendable {
  case audioInputDeviceUnassigned
  case audioCaptureFailed
  case unsupportedLocale(String)
  case modelUnavailable
  case audioFormatUnavailable

  public var errorDescription: String? {
    switch self {
    case .audioInputDeviceUnassigned:
      "Choose a device for the transcribed Audio Input Device."
    case .audioCaptureFailed: "The transcribed audio input stopped."
    case .unsupportedLocale(let locale):
      "The transcription model does not support the language ‘\(locale)’."
    case .modelUnavailable: "The transcription model is not available on this Mac."
    case .audioFormatUnavailable: "The transcription model accepts no supported audio format."
    }
  }
}

/// Counts delivered frames independently of capture timestamps, which can jump on restart.
struct WorkspaceSpeechInputClock {
  private var position: AVAudioFramePosition = 0
  private var rate: Double?

  mutating func next(frameCount: AVAudioFrameCount, sampleRate: Double) -> AVAudioTime {
    if let rate, rate != sampleRate {
      // Start on the first new sample boundary at or after the previous buffer's end.
      position = AVAudioFramePosition((Double(position) * sampleRate / rate).rounded(.up))
    }
    rate = sampleRate
    let time = AVAudioTime(sampleTime: position, atRate: sampleRate)
    position += AVAudioFramePosition(frameCount)
    return time
  }
}

/// Transcribes speech on device with the Speech framework's SpeechAnalyzer.
public struct WorkspaceSpeechAnalyzerEngine: WorkspaceLiveTranscriptionEngine {

  public init() {}

  // Audio conversion and the analyzer stay off the main actor.
  @concurrent public func run(
    configuration: WorkspaceLiveTranscriptionConfiguration,
    audio: AsyncStream<WorkspaceLiveTranscriptionAudio>,
    ready: @escaping @Sendable () -> Void,
    publish: @escaping @Sendable (String) -> Void
  ) async throws {
    let module = try await Self.makeModule(configuration)
    // The system downloads the model on first use and shares it between apps.
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
      logger.notice("live transcription model download started")
      try await request.downloadAndInstall()
      logger.notice("live transcription model download finished")
    }
    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
    else { throw WorkspaceLiveTranscriptionError.audioFormatUnavailable }
    let analyzer = SpeechAnalyzer(
      modules: [module], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
    try await analyzer.prepareToAnalyze(in: format)
    let (inputs, inputContinuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
    try await analyzer.start(inputSequence: inputs)
    logger.notice("live transcription started")
    ready()
    let analyzerFormat = SendableAudioFormat(format: format)
    do {
      try await withTaskCancellationHandler {
        try await withThrowingTaskGroup(of: Void.self) { group in
          group.addTask {
            try await Self.publishResults(
              of: module, maximumLength: configuration.maximumTextLength, publish: publish)
          }
          group.addTask {
            defer { inputContinuation.finish() }
            try await Self.feed(
              audio, to: inputContinuation, analyzer: analyzer, format: analyzerFormat.format)
          }
          // Either task ending ends the transcription.
          try await group.next()
          group.cancelAll()
        }
      } onCancel: {
        inputContinuation.finish()
      }
    } catch {
      await analyzer.cancelAndFinishNow()
      throw error
    }
    await analyzer.cancelAndFinishNow()
  }

  private static func makeModule(
    _ configuration: WorkspaceLiveTranscriptionConfiguration
  ) async throws -> any SpeechModule {
    let locale = Locale(identifier: configuration.locale)
    switch configuration.model {
    case .dictationTranscriber:
      guard let resolved = await DictationTranscriber.supportedLocale(equivalentTo: locale) else {
        throw WorkspaceLiveTranscriptionError.unsupportedLocale(configuration.locale)
      }
      return DictationTranscriber(
        locale: resolved, contentHints: [], transcriptionOptions: [.punctuation],
        reportingOptions: [.volatileResults], attributeOptions: [])
    default:
      guard SpeechTranscriber.isAvailable else {
        throw WorkspaceLiveTranscriptionError.modelUnavailable
      }
      guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
        throw WorkspaceLiveTranscriptionError.unsupportedLocale(configuration.locale)
      }
      // Fast results deliver volatile text about once a second instead of in
      // batches many seconds long.
      return SpeechTranscriber(
        locale: resolved, transcriptionOptions: [],
        reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }
  }

  @concurrent private static func publishResults(
    of module: any SpeechModule, maximumLength: Int,
    publish: @escaping @Sendable (String) -> Void
  ) async throws {
    var transcript = WorkspaceLiveTranscript(maximumLength: maximumLength)
    func apply(_ text: AttributedString, isFinal: Bool) {
      let text = String(text.characters)
      if isFinal {
        transcript.finalize(text)
      } else {
        transcript.update(volatile: text)
      }
      publish(transcript.text)
    }
    if let transcriber = module as? SpeechTranscriber {
      for try await result in transcriber.results { apply(result.text, isFinal: result.isFinal) }
    } else if let transcriber = module as? DictationTranscriber {
      for try await result in transcriber.results { apply(result.text, isFinal: result.isFinal) }
    }
  }

  @concurrent private static func feed(
    _ audio: AsyncStream<WorkspaceLiveTranscriptionAudio>,
    to inputs: AsyncStream<AnalyzerInput>.Continuation,
    analyzer: SpeechAnalyzer, format: AVAudioFormat
  ) async throws {
    var converter: AnalyzerInputConverter?
    var inputFormat: AVAudioFormat?
    var endDetector: WorkspaceSpeechEndDetector?
    var clock = WorkspaceSpeechInputClock()
    for await chunk in audio {
      try Task.checkCancellation()
      let buffer = chunk.buffer
      let rate = buffer.format.sampleRate
      guard rate > 0 else { continue }
      if converter == nil || inputFormat != buffer.format {
        converter = AnalyzerInputConverter(analyzerFormat: format) { $0.downmix = true }
        inputFormat = buffer.format
        do {
          endDetector = try WorkspaceSpeechEndDetector(inputFormat: buffer.format)
        } catch {
          // Transcription continues; the module then finalizes on its own schedule.
          endDetector = nil
          logger.error(
            "live transcription speech detection unavailable error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
          )
        }
      }
      let time = clock.next(frameCount: buffer.frameLength, sampleRate: rate)
      for input in try converter?.convert(buffer, at: time) ?? [] {
        inputs.yield(input)
      }
      if endDetector?.analyze(buffer) == true {
        // Finalizing when speech ends corrects each sentence soon after it is spoken.
        try await analyzer.finalize(through: nil)
      }
    }
  }
}

/// Finds the ends of speech in captured audio with the built-in sound classifier.
///
/// Each buffer is downmixed to 16 kHz mono and classified in overlapping windows;
/// `WorkspaceSpeechPauseDetector` turns their speech confidence into finalization requests.
final class WorkspaceSpeechEndDetector {
  private static let analysisFormat = AVAudioFormat(
    commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

  private let converter: AVAudioConverter
  private let analyzer: SNAudioStreamAnalyzer
  private let observer = Observer()
  private var framePosition: AVAudioFramePosition = 0

  init(inputFormat: AVAudioFormat) throws {
    guard let converter = AVAudioConverter(from: inputFormat, to: Self.analysisFormat) else {
      throw WorkspaceLiveTranscriptionError.audioFormatUnavailable
    }
    converter.downmix = true
    self.converter = converter
    analyzer = SNAudioStreamAnalyzer(format: Self.analysisFormat)
    let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
    request.windowDuration = CMTime(
      seconds: WorkspaceSpeechPauseDetector.windowDuration, preferredTimescale: 16_000)
    request.overlapFactor = WorkspaceSpeechPauseDetector.overlapFactor
    try analyzer.add(request, withObserver: observer)
  }

  deinit {
    analyzer.removeAllRequests()
  }

  /// Classifies a buffer and returns whether speech ended since the previous call.
  func analyze(_ buffer: AVAudioPCMBuffer) -> Bool {
    let ratio = Self.analysisFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
    guard
      let output = AVAudioPCMBuffer(pcmFormat: Self.analysisFormat, frameCapacity: capacity)
    else { return observer.takeRequest() }
    var supplied = false
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { _, inputStatus in
      if supplied {
        inputStatus.pointee = .noDataNow
        return nil
      }
      supplied = true
      inputStatus.pointee = .haveData
      return buffer
    }
    if status != .error, output.frameLength > 0 {
      analyzer.analyze(output, atAudioFramePosition: framePosition)
      framePosition += AVAudioFramePosition(output.frameLength)
    }
    // Results may arrive during analysis or later on another thread.
    return observer.takeRequest()
  }

  private final class Observer: NSObject, SNResultsObserving, Sendable {
    private let state = Mutex((detector: WorkspaceSpeechPauseDetector(), requested: false))

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
      guard let result = result as? SNClassificationResult else { return }
      let confidence = result.classification(forIdentifier: "speech")?.confidence ?? 0
      state.withLock { state in
        if state.detector.consume(speechConfidence: confidence) { state.requested = true }
      }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
      logger.error(
        "live transcription speech detection failed error=\(PublicErrorDiagnostic(error).description, privacy: .public)"
      )
    }

    func takeRequest() -> Bool {
      state.withLock { state in
        defer { state.requested = false }
        return state.requested
      }
    }
  }
}

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "LiveTranscription")

private struct SendableAudioFormat: @unchecked Sendable {
  // AVAudioFormat is immutable.
  let format: AVAudioFormat
}
