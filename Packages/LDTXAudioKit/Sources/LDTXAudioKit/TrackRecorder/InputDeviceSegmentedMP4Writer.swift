// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import AVFoundation
import CoreMedia
import Foundation

// @unchecked Sendable: Every mutable member (`pending`, `pendingAAC`, `nextSegmentNumber`,
// `didStartSession`, `isFinishing`, `storedFailure`, `finishHandler`, `finishCallers` and the non-thread-safe
// `pcmNormalizer`, `aacEncoder` and `recordingClock`) and the `AVAssetWriter` are used only on the
// serial `queue`: `append`, `finish`, `cancel(with:)` and the segment delegate callback hop onto it
// with `queue.async` (or `queue.sync`), and all other members are `let`s set in `init`.
public final class InputDeviceSegmentedMP4Writer: NSObject, AVAssetWriterDelegate,
  @unchecked Sendable
{
  public typealias SegmentHandler = @Sendable (InputDeviceSegmentedMP4Segment) -> Void

  private let assetWriter: AVAssetWriter
  private let audioInput: AVAssetWriterInput
  private let audioReceiver: AVAssetWriterInput.SampleBufferReceiver
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.InputDeviceSegmentedMP4Writer")
  private let onSegment: SegmentHandler
  private let onFailure: @Sendable (any Error) -> Void
  private var pending: [CMSampleBuffer] = []
  private var pendingAAC: [CMSampleBuffer] = []
  private var didFinishEncoder = false
  private var nextSegmentNumber: Int
  private var didStartSession = false
  private var isFinishing = false
  private var isDrainScheduled = false
  private var storedFailure: Error?
  private var nextPresentationTime: CMTime?
  private var lastFormat: CMAudioFormatDescription?
  private var finishTime: CMTime?
  // Recording-only silence written while the input stays idle, so that stopping
  // does not have to synthesize the whole missing span at once.
  private var liveSilenceTarget: CMTime?
  private var lastAppendUptimeNanoseconds: UInt64?
  // True while the cursor ends on synthesized silence rather than captured PCM.
  private var cursorIsSynthesized = false
  private let initialFormat: CMAudioFormatDescription
  private let pcmNormalizer: InputDeviceAudioSampleBufferNormalizer
  private let aacEncoder: InputDeviceAACAudioEncoder
  private let recordingClock: InputDeviceRecordingAudioClock
  private var finishHandler: (@Sendable (Result<Void, any Error>) -> Void)?
  private var finishCallers = SegmentedMP4FinishCallers()
  /// The pending media bounds of LDTXMP4's `SegmentedMP4PendingMediaLimit`, which this package
  /// cannot import.
  static let maximumPendingDuration = CMTime(seconds: 30, preferredTimescale: 600)
  static let maximumPendingCount = 10_000

  public init(
    formatDescription: CMAudioFormatDescription,
    bitRate: Int = 128_000,
    targetSegmentDurationSeconds: Int,
    startNumber: Int = 1,
    onFailure: @escaping @Sendable (any Error) -> Void = { _ in },
    onSegment: @escaping SegmentHandler
  ) throws {
    guard
      let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?
        .pointee,
      description.mSampleRate > 0,
      description.mChannelsPerFrame > 0,
      bitRate > 0,
      targetSegmentDurationSeconds > 0,
      startNumber > 0
    else {
      throw InputDeviceSegmentedMP4WriterError.invalidConfiguration
    }
    self.onSegment = onSegment
    pcmNormalizer = try InputDeviceAudioSampleBufferNormalizer(
      sampleRate: description.mSampleRate, channelCount: description.mChannelsPerFrame)
    guard
      let recordingFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: description.mSampleRate,
        channels: description.mChannelsPerFrame, interleaved: true)
    else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
    initialFormat = recordingFormat.formatDescription
    recordingClock = try InputDeviceRecordingAudioClock(formatDescription: initialFormat)
    aacEncoder = try InputDeviceAACAudioEncoder(
      inputFormatDescription: initialFormat, bitRate: bitRate)
    self.onFailure = onFailure
    nextSegmentNumber = startNumber
    assetWriter = AVAssetWriter(contentType: .mpeg4Movie)
    assetWriter.outputFileTypeProfile = .mpeg4AppleHLS
    assetWriter.preferredOutputSegmentInterval = CMTime(
      seconds: Double(targetSegmentDurationSeconds), preferredTimescale: 1)
    assetWriter.initialSegmentStartTime = .zero
    audioInput = AVAssetWriterInput(
      // Keep PCM-to-AAC conversion outside the segmented writer, as in the
      // main recording pipeline. The writer only receives compressed samples.
      mediaType: .audio,
      outputSettings: nil,
      sourceFormatHint: aacEncoder.outputFormatDescription
    )
    guard assetWriter.canAdd(audioInput) else {
      throw InputDeviceSegmentedMP4WriterError.cannotAddInput
    }
    audioReceiver = assetWriter.inputReceiver(for: audioInput)
    super.init()
    assetWriter.delegate = InputDeviceAVAssetWriterSegmentDelegate.shared
    InputDeviceAVAssetWriterSegmentDelegate.shared.register(assetWriter) {
      [weak self] data, type, report in
      guard let self else { return }
      self.assetWriter(
        self.assetWriter, didOutputSegmentData: data, segmentType: type, segmentReport: report)
    }
  }

  public func append(_ sampleBuffer: CMSampleBuffer) {
    let sampleBuffer = InputDeviceSendablePCMSampleBuffer(value: sampleBuffer)
    let arrival = DispatchTime.now().uptimeNanoseconds
    queue.async { [self] in
      guard !isFinishing, storedFailure == nil else { return }
      lastAppendUptimeNanoseconds = arrival
      if !didStartSession {
        do {
          try AVAssetWriterLifecycleGate.start { try assetWriter.start() }
        } catch {
          fail(error)
          return
        }
        assetWriter.startSession(atSourceTime: .zero)
        didStartSession = true
      }
      do {
        // AVAssetWriter retains its initial PCM interpretation across format
        // changes. Convert explicitly while keeping the source presentation time.
        if let normalized = try pcmNormalizer.normalize(sampleBuffer.value) {
          pending.append(normalized)
        }
      } catch {
        fail(error)
        return
      }
      if let first = pending.first, let last = pending.last,
        pending.count > Self.maximumPendingCount
          || last.presentationTimeStamp - first.presentationTimeStamp
            > Self.maximumPendingDuration
      {
        fail(InputDeviceSegmentedMP4WriterError.pendingSamplesExceededLimit)
        return
      }
      drain()
      scheduleDrainIfNeeded()
    }
  }

  public func finish(
    at presentationTime: CMTime? = nil,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    queue.async { [self] in
      guard !isFinishing else {
        finishCallers.join(completionHandler)
        return
      }
      isFinishing = true
      // The finish boundary supersedes any live target; silence never runs past it.
      liveSilenceTarget = nil
      finishTime = presentationTime?.isNumeric == true ? presentationTime : nil
      if let storedFailure {
        finishCallers.complete(.failure(storedFailure))
        completionHandler(.failure(storedFailure))
        return
      }
      finishHandler = { [self] result in
        completionHandler(result)
        queue.async { self.finishCallers.complete(result) }
      }
      if !didStartSession, let finishTime, CMTimeCompare(finishTime, .zero) > 0 {
        do {
          try AVAssetWriterLifecycleGate.start { try assetWriter.start() }
          assetWriter.startSession(atSourceTime: .zero)
          didStartSession = true
          nextPresentationTime = .zero
          lastFormat = initialFormat
        } catch {
          fail(error)
          return
        }
      }
      finishWhenDrained()
    }
  }

  /// Writes recording-only silence up to `presentationTime` while no captured
  /// PCM is pending and none has arrived for `idleNanoseconds`. Captured PCM that
  /// later overlaps the synthesized span is trimmed so the timeline stays monotonic.
  public func advanceSilence(
    to presentationTime: CMTime, ifIdleForNanoseconds idleNanoseconds: UInt64
  ) {
    let now = DispatchTime.now().uptimeNanoseconds
    queue.async { [self] in
      guard !isFinishing, storedFailure == nil, pending.isEmpty, presentationTime.isNumeric,
        CMTimeCompare(presentationTime, .zero) > 0
      else { return }
      if let lastAppendUptimeNanoseconds,
        now < lastAppendUptimeNanoseconds || now - lastAppendUptimeNanoseconds < idleNanoseconds
      {
        return
      }
      if !didStartSession {
        do {
          try AVAssetWriterLifecycleGate.start { try assetWriter.start() }
        } catch {
          fail(error)
          return
        }
        assetWriter.startSession(atSourceTime: .zero)
        didStartSession = true
        nextPresentationTime = .zero
        lastFormat = initialFormat
      }
      guard let cursor = nextPresentationTime, CMTimeCompare(presentationTime, cursor) > 0
      else { return }
      liveSilenceTarget = presentationTime
      drain()
      scheduleDrainIfNeeded()
    }
  }

  func cancel(with error: any Error) {
    queue.async { [self] in fail(error) }
  }

  public func assetWriter(
    _ writer: AVAssetWriter,
    didOutputSegmentData segmentData: Data,
    segmentType: AVAssetSegmentType,
    segmentReport: AVAssetSegmentReport?
  ) {
    queue.async { [self] in
      guard storedFailure == nil else { return }
      do {
        switch segmentType {
        case .initialization:
          onSegment(
            try recordingClock.retime(
              InputDeviceSegmentedMP4Segment(kind: .initialization, data: segmentData))
          )
        case .separable:
          let number = nextSegmentNumber
          nextSegmentNumber += 1
          var segment = InputDeviceSegmentedMP4Segment(
            kind: .media(number: number),
            data: segmentData,
            durationSeconds: Self.durationSeconds(from: segmentReport),
            earliestPresentationTimeSeconds: Self.earliestPresentationTimeSeconds(
              from: segmentReport))
          segment.trackTimings =
            segmentReport?.trackReports.map {
              InputDeviceSegmentedMP4TrackTiming(
                trackID: $0.trackID, start: $0.earliestPresentationTimeStamp, duration: $0.duration)
            } ?? []
          onSegment(try recordingClock.retime(segment))
        @unknown default:
          break
        }
      } catch { fail(error) }
    }
  }

  private func drain() {
    guard assetWriter.status == .writing else { return }
    while true {
      if !pendingAAC.isEmpty {
        let sample = pendingAAC[0]
        do {
          let readySample = CMReadySampleBuffer(unsafeBuffer: sample)
          guard try audioReceiver.appendImmediately(readySample) else {
            return
          }
        } catch {
          fail(error)
          return
        }
        pendingAAC.removeFirst()
        continue
      }
      if pending.isEmpty {
        guard let target = finishTime ?? liveSilenceTarget, let cursor = nextPresentationTime,
          let format = lastFormat,
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
        else { return }
        let remaining = CMTimeConvertScale(
          CMTimeSubtract(target, cursor), timescale: Int32(asbd.mSampleRate),
          method: .roundHalfAwayFromZero)
        guard remaining.isNumeric && remaining.value > 0 else {
          if finishTime != nil { finishTime = nil } else { liveSilenceTarget = nil }
          return
        }
        do {
          guard
            encodePCM(
              try makeSilence(
                format: format, at: cursor, frames: Int(min(remaining.value, 1_024))))
          else { return }
          cursorIsSynthesized = true
        } catch {
          fail(error)
          return
        }
        continue
      }
      liveSilenceTarget = nil
      if cursorIsSynthesized {
        do {
          guard let trimmed = try trimmingSynthesizedOverlap(pending[0]) else {
            pending.removeFirst()
            continue
          }
          pending[0] = trimmed
        } catch {
          fail(error)
          return
        }
      }
      let next = pending[0]
      if let cursor = nextPresentationTime,
        let format = next.formatDescription,
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee
      {
        let gap = CMTimeConvertScale(
          CMTimeSubtract(next.presentationTimeStamp, cursor),
          timescale: Int32(asbd.mSampleRate), method: .roundHalfAwayFromZero)
        if gap.isNumeric && gap.value > 1 {
          do {
            let silence = try makeSilence(
              format: format, at: cursor, frames: Int(min(gap.value, 1_024)))
            guard encodePCM(silence) else { return }
            continue
          } catch {
            fail(error)
            return
          }
        }
      }
      guard encodePCM(pending.removeFirst()) else { return }
      cursorIsSynthesized = false
    }
  }

  /// Drops the leading frames of captured PCM that the synthesized silence
  /// already covers. Returns nil when the whole buffer is covered.
  private func trimmingSynthesizedOverlap(_ sample: CMSampleBuffer) throws -> CMSampleBuffer? {
    guard let cursor = nextPresentationTime, let format = sample.formatDescription,
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
      asbd.mSampleRate > 0
    else { return sample }
    let sampleRate = Int32(asbd.mSampleRate)
    let overlap = CMTimeConvertScale(
      CMTimeSubtract(cursor, sample.presentationTimeStamp), timescale: sampleRate,
      method: .roundHalfAwayFromZero)
    guard overlap.isNumeric, overlap.value > 0 else { return sample }
    let count = CMSampleBufferGetNumSamples(sample)
    guard overlap.value < count else { return nil }
    let remainingFrames = count - Int(overlap.value)
    guard let audioFormat = AVAudioFormat(formatDescription: format),
      let buffer = AVAudioPCMBuffer(
        pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(remainingFrames))
    else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
    buffer.frameLength = AVAudioFrameCount(remainingFrames)
    let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
      sample, at: Int32(overlap.value), frameCount: Int32(remainingFrames),
      into: buffer.mutableAudioBufferList)
    guard status == noErr else {
      throw InputDeviceSegmentedMP4WriterError.writerFailed("could not trim overlapping audio")
    }
    return try makePCMSample(
      buffer, format: format,
      at: CMTimeAdd(
        sample.presentationTimeStamp, CMTime(value: overlap.value, timescale: sampleRate)))
  }

  private func encodePCM(_ sample: CMSampleBuffer) -> Bool {
    do {
      pendingAAC.append(contentsOf: try aacEncoder.encode(recordingClock.converterSample(sample)))
    } catch {
      fail(error)
      return false
    }
    nextPresentationTime = CMTimeAdd(sample.presentationTimeStamp, sample.duration)
    lastFormat = sample.formatDescription
    return true
  }

  private func makeSilence(
    format: CMAudioFormatDescription, at time: CMTime, frames: Int
  ) throws -> CMSampleBuffer {
    guard let audioFormat = AVAudioFormat(formatDescription: format) else {
      throw InputDeviceSegmentedMP4WriterError.invalidConfiguration
    }
    guard
      let buffer = AVAudioPCMBuffer(
        pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(frames))
    else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
    buffer.frameLength = AVAudioFrameCount(frames)
    for plane in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
      if let data = plane.mData {
        memset(data, 0, Int(plane.mDataByteSize))
      }
    }
    return try makePCMSample(buffer, format: format, at: time)
  }

  private func makePCMSample(
    _ buffer: AVAudioPCMBuffer, format: CMAudioFormatDescription, at time: CMTime
  ) throws -> CMSampleBuffer {
    let audioFormat = buffer.format
    let frames = Int(buffer.frameLength)
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: Int32(audioFormat.sampleRate)),
      presentationTimeStamp: time, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: nil, formatDescription: format,
        sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr,
      let sample,
      CMSampleBufferSetDataBufferFromAudioBufferList(
        sample, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0,
        bufferList: buffer.audioBufferList) == noErr
    else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
    return sample
  }

  private func scheduleDrainIfNeeded() {
    guard !pending.isEmpty || !pendingAAC.isEmpty || needsSilenceFill,
      !isDrainScheduled, storedFailure == nil
    else {
      return
    }
    isDrainScheduled = true
    queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
      guard let self else { return }
      self.isDrainScheduled = false
      self.drain()
      self.finishWhenDrained()
      self.scheduleDrainIfNeeded()
    }
  }

  private func finishWhenDrained() {
    guard isFinishing, let finishHandler else { return }
    if assetWriter.status == .failed || assetWriter.status == .cancelled {
      fail(
        assetWriter.error
          ?? InputDeviceSegmentedMP4WriterError.writerFailed(
            "writer stopped before pending media drained"))
      return
    }
    drain()
    guard storedFailure == nil else { return }
    guard pending.isEmpty && !needsSilenceFill else {
      scheduleDrainIfNeeded()
      return
    }
    guard didStartSession else {
      self.finishHandler = nil
      if assetWriter.status == .writing {
        AVAssetWriterLifecycleGate.cancel { assetWriter.cancelWriting() }
      }
      finishHandler(.success(()))
      return
    }
    if !didFinishEncoder {
      do {
        pendingAAC.append(contentsOf: try aacEncoder.finish())
        didFinishEncoder = true
      } catch {
        fail(error)
        return
      }
    }
    drain()
    guard storedFailure == nil else { return }
    guard pendingAAC.isEmpty else {
      scheduleDrainIfNeeded()
      return
    }
    self.finishHandler = nil
    audioReceiver.finish()
    AVAssetWriterLifecycleGate.finish(
      { [self] in
        await self.assetWriter.finishWriting()
      },
      completion: { [self] in
        InputDeviceAVAssetWriterSegmentDelegate.shared.unregister(self.assetWriter)
        queue.async {
          if let storedFailure = self.storedFailure {
            finishHandler(.failure(storedFailure))
          } else if self.assetWriter.status == .failed {
            let error =
              self.assetWriter.error
              ?? InputDeviceSegmentedMP4WriterError.writerFailed("finish failed")
            self.fail(error)
            finishHandler(.failure(error))
          } else {
            finishHandler(.success(()))
          }
        }
      })
  }

  private func fail(_ error: Error) {
    guard storedFailure == nil else { return }
    storedFailure = error
    InputDeviceAVAssetWriterSegmentDelegate.shared.unregister(assetWriter)
    pending.removeAll()
    pendingAAC.removeAll()
    if assetWriter.status == .writing {
      AVAssetWriterLifecycleGate.cancel { assetWriter.cancelWriting() }
    }
    onFailure(error)
    finishHandler?(.failure(error))
    finishHandler = nil
  }

  private var needsSilenceFill: Bool {
    guard let target = finishTime ?? liveSilenceTarget, let nextPresentationTime else {
      return false
    }
    return CMTimeCompare(target, nextPresentationTime) > 0
  }

  private static func durationSeconds(from report: AVAssetSegmentReport?) -> Double? {
    report?.trackReports.map(\.duration.seconds).filter { $0.isFinite && $0 > 0 }.max()
  }

  private static func earliestPresentationTimeSeconds(
    from report: AVAssetSegmentReport?
  ) -> Double? {
    report?.trackReports.map(\.earliestPresentationTimeStamp.seconds).filter(\.isFinite).min()
  }
}

public enum InputDeviceSegmentedMP4WriterError: Error, LocalizedError {
  case invalidConfiguration
  case cannotAddInput
  case pendingSamplesExceededLimit
  case writerFailed(String)

  public var errorDescription: String? {
    switch self {
    case .invalidConfiguration: "The PCM audio writer configuration is invalid."
    case .cannotAddInput: "The PCM audio writer cannot add its input."
    case .pendingSamplesExceededLimit:
      "The PCM audio writer exceeded its pending media limit."
    case .writerFailed(let reason): "The PCM audio writer failed: \(reason)"
    }
  }
}

// @unchecked Sendable: The PCM `CMSampleBuffer` is handed once from `append(_:)` to `queue`, where
// it is only read (normalized into a new buffer); callers do not mutate it after handing it over.
private struct InputDeviceSendablePCMSampleBuffer: @unchecked Sendable {
  var value: CMSampleBuffer
}
