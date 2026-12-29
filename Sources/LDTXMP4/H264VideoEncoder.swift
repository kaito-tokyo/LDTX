// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation
import OSLog
import VideoToolbox

/// Bounds the frames an encoder has in flight, and keeps the statistics the encoder logs.
///
/// Every frame in flight holds its Canvas pixel buffer, so an encoder that cannot keep up must
/// not queue frames without limit: an unbounded queue once grew to 33 GB of IOSurfaces before
/// rendering and encoding failed. As with the media hub's channel backlog, exceeding the limit
/// fails the output once, so the user is told and the output stops; frames are never dropped
/// silently. The limit is one second of frames, and at least 8. Measured on an M2 Pro, healthy
/// sessions under load peaked at 12 frames in flight at 60 fps and 6 at 30 fps, so only an
/// encoder that has fallen behind for a sustained period reaches it.
struct H264VideoEncoderAdmission: Sendable {
  enum Outcome: Equatable, Sendable {
    case accepted
    /// The frame exceeds the limit; `reportsFailure` is true for the first such frame only.
    case rejected(reportsFailure: Bool)
  }

  struct Statistics: Equatable, Sendable {
    var inFlight = 0
    var maximumInFlight = 0
    var encodedFrames = 0
    var latencyTotal: Duration = .zero
    var maximumLatency: Duration = .zero

    var averageLatency: Duration {
      encodedFrames > 0 ? latencyTotal / encodedFrames : .zero
    }
  }

  let maximumFramesInFlight: Int
  private(set) var statistics = Statistics()
  private(set) var hasExceededLimit = false

  init(maximumFramesInFlight: Int) {
    precondition(maximumFramesInFlight > 0)
    self.maximumFramesInFlight = maximumFramesInFlight
  }

  init(frameRate: Int) {
    self.init(maximumFramesInFlight: max(8, frameRate))
  }

  mutating func admit() -> Outcome {
    guard !hasExceededLimit, statistics.inFlight < maximumFramesInFlight else {
      defer { hasExceededLimit = true }
      return .rejected(reportsFailure: !hasExceededLimit)
    }
    statistics.inFlight += 1
    statistics.maximumInFlight = max(statistics.maximumInFlight, statistics.inFlight)
    return .accepted
  }

  /// Records a frame VideoToolbox returned, or `latency: nil` for one it never accepted.
  mutating func complete(latency: Duration?) {
    statistics.inFlight = max(statistics.inFlight - 1, 0)
    guard let latency else { return }
    statistics.encodedFrames += 1
    statistics.latencyTotal += latency
    statistics.maximumLatency = max(statistics.maximumLatency, latency)
  }

  /// Returns the statistics since the previous call and starts a new period, keeping the
  /// frames still in flight.
  mutating func takeStatistics() -> Statistics {
    let taken = statistics
    statistics = Statistics(inFlight: taken.inFlight, maximumInFlight: taken.inFlight)
    return taken
  }
}

/// The H.264 profile of an encoder. Both are encoded at level 4.2.
public enum H264VideoEncoderProfile: Equatable, Sendable {
  case high
  case main

  var profileLevel: CFString {
    switch self {
    case .high: kVTProfileLevel_H264_High_4_2
    case .main: kVTProfileLevel_H264_Main_4_2
    }
  }

  /// `profile_idc` of the SPS.
  var profileIDC: UInt8 {
    switch self {
    case .high: 0x64
    case .main: 0x4D
    }
  }

  var maximumBitRate: Int {
    switch self {
    case .main: 50_000_000
    case .high: 62_500_000
    }
  }

  var displayName: String {
    switch self {
    case .high: "High@L4.2"
    case .main: "Main@L4.2"
    }
  }
}

public struct H264VideoEncoderConfiguration: Equatable, Sendable {
  static let maximumMacroblocksPerFrame = 8_704
  static let maximumMacroblocksPerSecond = 522_240

  public var width: Int
  public var height: Int
  public var frameRate: Int
  public var bitRate: Int
  /// The key frame interval, counted in frames of `frameRate`.
  public var keyFrameIntervalSeconds: Int
  public var requiresHardwareAcceleration: Bool
  public var profile: H264VideoEncoderProfile
  /// The size of the pixel buffers passed to `encode`. When it is larger than the encoded size,
  /// VideoToolbox scales each frame down inside the compression session.
  public var sourceWidth: Int
  public var sourceHeight: Int
  /// Whether frames in flight are bounded (see `H264VideoEncoderAdmission`). Every encoder in
  /// the app keeps the bound; only test fixtures that encode a finite clip faster than real time
  /// turn it off, through `withUnboundedBacklog()`.
  private(set) var boundsBacklog = true

  public init(
    width: Int,
    height: Int,
    frameRate: Int,
    bitRate: Int,
    keyFrameIntervalSeconds: Int = 2,
    requiresHardwareAcceleration: Bool = true,
    profile: H264VideoEncoderProfile = .main,
    sourceWidth: Int? = nil,
    sourceHeight: Int? = nil
  ) {
    self.width = width
    self.height = height
    self.frameRate = frameRate
    self.bitRate = bitRate
    self.keyFrameIntervalSeconds = keyFrameIntervalSeconds
    self.requiresHardwareAcceleration = requiresHardwareAcceleration
    self.profile = profile
    self.sourceWidth = sourceWidth ?? width
    self.sourceHeight = sourceHeight ?? height
  }

  /// This configuration without the bound on frames in flight, for test fixtures only.
  func withUnboundedBacklog() -> Self {
    var configuration = self
    configuration.boundsBacklog = false
    return configuration
  }

  var keyFrameIntervalFrames: Int { frameRate * keyFrameIntervalSeconds }

  /// The longest time between key frames when frames are missing. VideoToolbox applies the frame
  /// count and this limit together. Presentation times vary by a millisecond or so, so a limit of
  /// exactly the interval would sometimes end a GOP one frame early, or put a second key frame
  /// right before a forced one. The margin keeps the frame count in charge.
  var keyFrameIntervalLimitSeconds: Double { Double(keyFrameIntervalSeconds) + 0.5 }

  var scalesSource: Bool { sourceWidth != width || sourceHeight != height }

  func validate() throws {
    guard width > 0, height > 0,
      width.isMultiple(of: 2), height.isMultiple(of: 2),
      frameRate > 0, bitRate > 0, bitRate <= profile.maximumBitRate,
      keyFrameIntervalSeconds > 0,
      sourceWidth >= width, sourceHeight >= height,
      sourceWidth.isMultiple(of: 2), sourceHeight.isMultiple(of: 2)
    else {
      throw H264VideoEncoderError.invalidConfiguration
    }
    let macroblocksPerFrame = ((width + 15) / 16) * ((height + 15) / 16)
    let macroblocksPerSecond = macroblocksPerFrame.multipliedReportingOverflow(by: frameRate)
    guard macroblocksPerFrame <= Self.maximumMacroblocksPerFrame,
      !macroblocksPerSecond.overflow,
      macroblocksPerSecond.partialValue <= Self.maximumMacroblocksPerSecond
    else {
      throw H264VideoEncoderError.invalidConfiguration
    }
  }
}

public enum H264VideoEncoderError: Error, LocalizedError {
  case invalidConfiguration
  case videoToolbox(operation: String, status: OSStatus)
  case finished
  case unsupportedProperty(String)
  case configurationMismatch(property: String, expected: String, actual: String)
  case unexpectedBitstreamProfile(String)
  case unexpectedFullRangeStream
  case invalidPixelBuffer
  case backlogLimitExceeded(width: Int, height: Int, frameRate: Int)

  public var errorDescription: String? {
    switch self {
    case .invalidConfiguration:
      "The H.264 encoder configuration is invalid."
    case .videoToolbox(let operation, let status):
      "VideoToolbox \(operation) failed with status \(status)."
    case .finished:
      "The H.264 encoder has already finished."
    case .unsupportedProperty(let property):
      "The H.264 encoder does not support required property \(property)."
    case .configurationMismatch(let property, let expected, let actual):
      "The H.264 encoder applied \(property)=\(actual), not required \(expected)."
    case .unexpectedBitstreamProfile(let codec):
      "The H.264 encoder produced \(codec), not the required H.264 profile and level."
    case .unexpectedFullRangeStream:
      "The H.264 encoder produced a full-range stream, not required video range."
    case .invalidPixelBuffer:
      "The H.264 encoder requires a video-range NV12 pixel buffer of its source size."
    case .backlogLimitExceeded(let width, let height, let frameRate):
      "The \(width)x\(height) \(frameRate) fps H.264 encoder fell more than a second behind. "
        + "The Mac's hardware encoder cannot keep up with the outputs; send fewer or smaller "
        + "streams."
    }
  }
}

// @unchecked Sendable: `compressionSession`, `forceNextKeyFrame` and `isFinished` are used
// only on the serial `queue` (or in `init`/`deinit`, which have exclusive access);
// `admission` and `lastStatisticsReport` only under `admissionLock`. The VideoToolbox output
// callback touches only those and the immutable `outputHandler`.
public final class H264VideoEncoder: @unchecked Sendable {
  public typealias OutputHandler = @Sendable (Result<CMSampleBuffer, any Error>) -> Void

  private static let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "H264VideoEncoder")
  private static let statisticsInterval: Duration = .seconds(5)
  private let admissionLock = NSLock()
  private var admission: H264VideoEncoderAdmission
  private let maximumFramesInFlight: Int
  private var lastStatisticsReport = ContinuousClock.now

  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.H264VideoEncoder")
  private let configuration: H264VideoEncoderConfiguration
  private let outputHandler: OutputHandler
  private var compressionSession: VTCompressionSession?
  private var forceNextKeyFrame = false
  private var isFinished = false

  public init(
    configuration: H264VideoEncoderConfiguration,
    outputHandler: @escaping OutputHandler
  ) throws {
    try configuration.validate()
    self.configuration = configuration
    self.outputHandler = outputHandler
    admission =
      configuration.boundsBacklog
      ? H264VideoEncoderAdmission(frameRate: configuration.frameRate)
      : H264VideoEncoderAdmission(maximumFramesInFlight: .max)
    maximumFramesInFlight = admission.maximumFramesInFlight

    var session: VTCompressionSession?
    let encoderSpecification: CFDictionary? =
      configuration.requiresHardwareAcceleration
      ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue]
        as CFDictionary
      : nil
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault,
      width: Int32(configuration.width),
      height: Int32(configuration.height),
      codecType: kCMVideoCodecType_H264,
      encoderSpecification: encoderSpecification,
      imageBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String:
          kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      ] as CFDictionary,
      compressedDataAllocator: nil,
      outputCallback: Self.outputCallback,
      refcon: Unmanaged.passUnretained(self).toOpaque(),
      compressionSessionOut: &session
    )
    guard status == noErr, let session else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "VTCompressionSessionCreate",
        status: status
      )
    }
    compressionSession = session
    #if LDTX_TWITCH_KEY_QUERY_AUDIT
      Self.logger.notice(
        "VTCompressionSession created width=\(configuration.width, privacy: .public) height=\(configuration.height, privacy: .public) fps=\(configuration.frameRate, privacy: .public) bps=\(configuration.bitRate, privacy: .public)"
      )
    #endif

    do {
      try Self.setProperty(session, key: kVTCompressionPropertyKey_RealTime, value: true)
      try Self.setProperty(
        session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: false)
      try Self.requireSupported(session, key: kVTCompressionPropertyKey_ConstantBitRate)
      try Self.setProperty(
        session, key: kVTCompressionPropertyKey_ConstantBitRate, value: configuration.bitRate)
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_ExpectedFrameRate,
        value: configuration.frameRate
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
        value: configuration.keyFrameIntervalFrames
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
        value: configuration.keyFrameIntervalLimitSeconds
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_ProfileLevel,
        value: configuration.profile.profileLevel
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_ColorPrimaries,
        value: kCVImageBufferColorPrimaries_ITU_R_709_2
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_TransferFunction,
        value: kCVImageBufferTransferFunction_ITU_R_709_2
      )
      try Self.setProperty(
        session,
        key: kVTCompressionPropertyKey_YCbCrMatrix,
        value: kCVImageBufferYCbCrMatrix_ITU_R_709_2
      )
      try Self.requireSupported(session, key: kVTCompressionPropertyKey_AllowOpenGOP)
      try Self.setProperty(session, key: kVTCompressionPropertyKey_AllowOpenGOP, value: false)
      if configuration.scalesSource {
        try Self.setProperty(
          session,
          key: kVTCompressionPropertyKey_PixelTransferProperties,
          value: [
            kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Normal,
            kVTPixelTransferPropertyKey_DownsamplingMode: kVTDownsamplingMode_Average,
          ] as CFDictionary
        )
      }
      let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
      guard prepareStatus == noErr else {
        throw H264VideoEncoderError.videoToolbox(
          operation: "VTCompressionSessionPrepareToEncodeFrames",
          status: prepareStatus
        )
      }
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_RealTime, expected: true)
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_AllowFrameReordering, expected: false)
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_ConstantBitRate, expected: configuration.bitRate)
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_ExpectedFrameRate, expected: configuration.frameRate
      )
      try Self.requirePropertyValue(
        session,
        key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
        expected: configuration.keyFrameIntervalFrames)
      try Self.requirePropertyValue(
        session,
        key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
        expected: configuration.keyFrameIntervalLimitSeconds)
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_ProfileLevel,
        expected: configuration.profile.profileLevel)
      try Self.requirePropertyValue(
        session,
        key: kVTCompressionPropertyKey_ColorPrimaries,
        expected: kCVImageBufferColorPrimaries_ITU_R_709_2)
      try Self.requirePropertyValue(
        session,
        key: kVTCompressionPropertyKey_TransferFunction,
        expected: kCVImageBufferTransferFunction_ITU_R_709_2)
      try Self.requirePropertyValue(
        session,
        key: kVTCompressionPropertyKey_YCbCrMatrix,
        expected: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
      try Self.requirePropertyValue(
        session, key: kVTCompressionPropertyKey_AllowOpenGOP, expected: false)
      if configuration.requiresHardwareAcceleration {
        try Self.requirePropertyValue(
          session,
          key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
          expected: true)
      }
    } catch {
      VTCompressionSessionInvalidate(session)
      compressionSession = nil
      throw error
    }
  }

  deinit {
    if let compressionSession {
      VTCompressionSessionInvalidate(compressionSession)
    }
  }

  /// Encodes one frame. `forceKeyFrame` makes this frame an IDR frame, as does a pending
  /// `requestKeyFrame()`.
  public func encode(
    pixelBuffer: CVPixelBuffer,
    presentationTime: CMTime,
    duration: CMTime = .invalid,
    forceKeyFrame: Bool = false
  ) {
    guard
      CVPixelBufferGetPixelFormatType(pixelBuffer)
        == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      CVPixelBufferGetWidth(pixelBuffer) == configuration.sourceWidth,
      CVPixelBufferGetHeight(pixelBuffer) == configuration.sourceHeight
    else {
      outputHandler(.failure(H264VideoEncoderError.invalidPixelBuffer))
      return
    }
    switch admissionLock.withLock({ admission.admit() }) {
    case .accepted: break
    case .rejected(let reportsFailure):
      if reportsFailure {
        Self.logger.error(
          "encoder backlog limit exceeded size=\(self.configuration.width, privacy: .public)x\(self.configuration.height, privacy: .public) fps=\(self.configuration.frameRate, privacy: .public) limit=\(self.maximumFramesInFlight, privacy: .public)"
        )
        outputHandler(
          .failure(
            H264VideoEncoderError.backlogLimitExceeded(
              width: configuration.width, height: configuration.height,
              frameRate: configuration.frameRate)))
      }
      return
    }
    let pixelBuffer = SendablePixelBuffer(value: pixelBuffer)
    let submittedAt = ContinuousClock.now
    queue.async { [self] in
      guard !isFinished, let compressionSession else {
        admissionLock.withLock { admission.complete(latency: nil) }
        outputHandler(.failure(H264VideoEncoderError.finished))
        return
      }
      let frameProperties: CFDictionary? =
        if forceNextKeyFrame || forceKeyFrame {
          [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        } else {
          nil
        }
      forceNextKeyFrame = false
      let submission = Unmanaged.passRetained(SubmissionTime(submittedAt))
      let status = VTCompressionSessionEncodeFrame(
        compressionSession,
        imageBuffer: pixelBuffer.value,
        presentationTimeStamp: presentationTime,
        duration: duration,
        frameProperties: frameProperties,
        sourceFrameRefcon: submission.toOpaque(),
        infoFlagsOut: nil
      )
      if status != noErr {
        // VideoToolbox never calls back for a frame it did not accept.
        submission.release()
        admissionLock.withLock { admission.complete(latency: nil) }
        outputHandler(
          .failure(
            H264VideoEncoderError.videoToolbox(
              operation: "VTCompressionSessionEncodeFrame",
              status: status
            )))
      }
    }
  }

  public func requestKeyFrame() {
    queue.async { [self] in
      guard !isFinished else { return }
      forceNextKeyFrame = true
    }
  }

  public func finish(
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    queue.async { [self] in
      guard !isFinished else {
        completionHandler(.success(()))
        return
      }
      isFinished = true
      guard let compressionSession else {
        completionHandler(.success(()))
        return
      }
      let status = VTCompressionSessionCompleteFrames(
        compressionSession,
        untilPresentationTimeStamp: .invalid
      )
      VTCompressionSessionInvalidate(compressionSession)
      self.compressionSession = nil
      guard status == noErr else {
        completionHandler(
          .failure(
            H264VideoEncoderError.videoToolbox(
              operation: "VTCompressionSessionCompleteFrames",
              status: status
            )))
        return
      }
      completionHandler(.success(()))
    }
  }

  private func didEncode(
    submittedAt: ContinuousClock.Instant?,
    status: OSStatus,
    infoFlags: VTEncodeInfoFlags,
    sampleBuffer: CMSampleBuffer?
  ) {
    recordCompletion(submittedAt: submittedAt)
    guard status == noErr else {
      outputHandler(
        .failure(
          H264VideoEncoderError.videoToolbox(
            operation: "compression output callback",
            status: status
          )))
      return
    }
    guard !infoFlags.contains(.frameDropped),
      let sampleBuffer,
      CMSampleBufferDataIsReady(sampleBuffer)
    else {
      return
    }
    do {
      let codec = try Self.codecString(from: sampleBuffer)
      guard Self.isCodecString(codec, matching: configuration.profile) else {
        outputHandler(
          .failure(H264VideoEncoderError.unexpectedBitstreamProfile(codec)))
        return
      }
      guard !Self.isFullRangeStream(sampleBuffer) else {
        outputHandler(.failure(H264VideoEncoderError.unexpectedFullRangeStream))
        return
      }
    } catch {
      outputHandler(.failure(error))
      return
    }
    outputHandler(.success(sampleBuffer))
  }

  private func recordCompletion(submittedAt: ContinuousClock.Instant?) {
    let now = ContinuousClock.now
    let report: H264VideoEncoderAdmission.Statistics? = admissionLock.withLock {
      admission.complete(latency: submittedAt.map { now - $0 })
      guard now - lastStatisticsReport >= Self.statisticsInterval else { return nil }
      lastStatisticsReport = now
      return admission.takeStatistics()
    }
    guard let statistics = report else { return }
    let latencyAverage = Self.milliseconds(statistics.averageLatency)
    let latencyMaximum = Self.milliseconds(statistics.maximumLatency)
    Self.logger.info(
      "encoder stats size=\(self.configuration.width, privacy: .public)x\(self.configuration.height, privacy: .public) fps=\(self.configuration.frameRate, privacy: .public) bitRate=\(self.configuration.bitRate, privacy: .public) encoded=\(statistics.encodedFrames, privacy: .public) inFlight=\(statistics.inFlight, privacy: .public) maxInFlight=\(statistics.maximumInFlight, privacy: .public) limit=\(self.maximumFramesInFlight, privacy: .public) latencyAvgMs=\(latencyAverage, privacy: .public) latencyMaxMs=\(latencyMaximum, privacy: .public)"
    )
  }

  private static func milliseconds(_ duration: Duration) -> Int {
    Int(duration / .milliseconds(1))
  }

  /// RFC 6381 AVC codec identifier derived from the first SPS in an AVCC sample.
  public static func codecString(from sampleBuffer: CMSampleBuffer) throws -> String {
    guard let formatDescription = sampleBuffer.formatDescription,
      CMFormatDescriptionGetMediaSubType(formatDescription) == kCMVideoCodecType_H264
    else {
      throw H264VideoEncoderError.unexpectedBitstreamProfile("non-H.264")
    }
    var pointer: UnsafePointer<UInt8>?
    var size = 0
    let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
      formatDescription,
      parameterSetIndex: 0,
      parameterSetPointerOut: &pointer,
      parameterSetSizeOut: &size,
      parameterSetCountOut: nil,
      nalUnitHeaderLengthOut: nil
    )
    guard status == noErr, let pointer, size >= 4, pointer[0] & 0x1F == 7 else {
      throw H264VideoEncoderError.unexpectedBitstreamProfile("missing SPS")
    }
    return String(format: "avc1.%02x%02x%02x", pointer[1], pointer[2], pointer[3])
  }

  /// Whether the sample's format description declares full-range video.
  static func isFullRangeStream(_ sampleBuffer: CMSampleBuffer) -> Bool {
    guard let formatDescription = sampleBuffer.formatDescription else { return false }
    return CMFormatDescriptionGetExtension(
      formatDescription, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
      as? Bool == true
  }

  static func isHigh42CodecString(_ codec: String) -> Bool {
    isCodecString(codec, matching: .high)
  }

  /// Whether an RFC 6381 AVC codec identifier has the profile's `profile_idc` and level 4.2.
  /// The constraint flags in the middle byte are not checked.
  static func isCodecString(_ codec: String, matching profile: H264VideoEncoderProfile) -> Bool {
    guard codec.count == 11, codec.hasPrefix("avc1."),
      let profileIDC = UInt8(codec.dropFirst(5).prefix(2), radix: 16),
      let level = UInt8(codec.suffix(2), radix: 16)
    else { return false }
    return profileIDC == profile.profileIDC && level == 0x2A
  }

  private static let outputCallback: VTCompressionOutputCallback = {
    outputCallbackRefCon,
    sourceFrameRefCon,
    status,
    infoFlags,
    sampleBuffer in
    let submittedAt = sourceFrameRefCon.map {
      Unmanaged<SubmissionTime>.fromOpaque($0).takeRetainedValue().instant
    }
    guard let outputCallbackRefCon else { return }
    let encoder = Unmanaged<H264VideoEncoder>
      .fromOpaque(outputCallbackRefCon)
      .takeUnretainedValue()
    encoder.didEncode(
      submittedAt: submittedAt,
      status: status,
      infoFlags: infoFlags,
      sampleBuffer: sampleBuffer
    )
  }

  private static func setProperty(
    _ session: VTCompressionSession,
    key: CFString,
    value: Any
  ) throws {
    let status = VTSessionSetProperty(
      session,
      key: key,
      value: value as CFTypeRef
    )
    guard status == noErr else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "VTSessionSetProperty(\(key))",
        status: status
      )
    }
  }

  private static func requireSupported(_ session: VTCompressionSession, key: CFString) throws {
    var properties: CFDictionary?
    let status = VTSessionCopySupportedPropertyDictionary(
      session, supportedPropertyDictionaryOut: &properties)
    guard status == noErr, let properties,
      CFDictionaryContainsKey(properties, Unmanaged.passUnretained(key).toOpaque())
    else {
      throw H264VideoEncoderError.unsupportedProperty(key as String)
    }
  }

  private static func requirePropertyValue(
    _ session: VTCompressionSession,
    key: CFString,
    expected: some Any
  ) throws {
    var copiedValue: Unmanaged<CFTypeRef>?
    let status = VTSessionCopyProperty(
      session,
      key: key,
      allocator: kCFAllocatorDefault,
      valueOut: &copiedValue)
    guard status == noErr, let copiedValue else {
      throw H264VideoEncoderError.videoToolbox(
        operation: "VTSessionCopyProperty(\(key))",
        status: status)
    }
    let actual = copiedValue.takeRetainedValue()
    let expected = expected as CFTypeRef
    guard CFEqual(actual, expected) else {
      throw H264VideoEncoderError.configurationMismatch(
        property: key as String,
        expected: String(describing: expected),
        actual: String(describing: actual))
    }
  }
}

/// The time a frame was handed to the encoder, passed through VideoToolbox as the frame's
/// `sourceFrameRefcon`.
private final class SubmissionTime: Sendable {
  let instant: ContinuousClock.Instant
  init(_ instant: ContinuousClock.Instant) { self.instant = instant }
}

// @unchecked Sendable: The `CVPixelBuffer` is a finished frame handed once from
// `encode(pixelBuffer:presentationTime:duration:)` to `queue`, where it is only read by
// VideoToolbox; callers do not write to it after submitting it.
private struct SendablePixelBuffer: @unchecked Sendable {
  var value: CVPixelBuffer
}
