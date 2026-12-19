// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import LDTXCapture
import LDTXCorelibs
import LDTXMP4
import LDTXRecording
import OSLog

private let sessionRecordServiceLogger = Logger(
  subsystem: "tokyo.kaito.ldtx",
  category: "record-service"
)

public struct SessionRecordAudioTrack: Sendable, Equatable {
  public var key: String
  public var deviceID: String
  public var trackID: String
  public var displayName: String
  public var fileNameStem: String

  public init(
    key: String,
    deviceID: String,
    trackID: String,
    displayName: String,
    fileNameStem: String
  ) {
    self.key = key
    self.deviceID = deviceID
    self.trackID = trackID
    self.displayName = displayName
    self.fileNameStem = fileNameStem
  }

  public static func make(
    deviceIDsByInputKey: [String: String],
    deviceNamesByInputKey: [String: String]
  ) -> [Self] {
    var usedTrackIDs: Set<String> = ["main", "main-mix", "landscape-mix", "portrait-mix"]
    var usedFileNameStems: Set<String> = []
    return
      deviceIDsByInputKey
      .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
      .map { key, deviceID in
        let baseTrackID = sanitizedTrackID(key)
        var trackID = baseTrackID
        var trackSuffix = 2
        while usedTrackIDs.contains(trackID) {
          trackID = "\(baseTrackID)-\(trackSuffix)"
          trackSuffix += 1
        }
        usedTrackIDs.insert(trackID)
        let displayName = deviceNamesByInputKey[key] ?? key
        let encodedName = percentEncodedFileName(displayName)
        var fileNameStem = "InputDevices/\(encodedName)"
        var fileSuffix = 2
        while usedFileNameStems.contains(fileNameStem) {
          fileNameStem = "InputDevices/\(encodedName)~\(fileSuffix)"
          fileSuffix += 1
        }
        usedFileNameStems.insert(fileNameStem)
        return Self(
          key: key,
          deviceID: deviceID,
          trackID: trackID,
          displayName: displayName,
          fileNameStem: fileNameStem)
      }
  }

  public static func make(
    landscapeDeviceIDsByInputKey: [String: String],
    landscapeDeviceNamesByInputKey: [String: String],
    portraitDeviceIDsByInputKey: [String: String],
    portraitDeviceNamesByInputKey: [String: String]
  ) -> [Self] {
    var deviceIDsByInputKey = landscapeDeviceIDsByInputKey
    var deviceNamesByInputKey = landscapeDeviceNamesByInputKey
    var knownDeviceIDs = Set(landscapeDeviceIDsByInputKey.values)
    for (key, deviceID) in portraitDeviceIDsByInputKey.sorted(by: { $0.key < $1.key }) {
      guard knownDeviceIDs.insert(deviceID).inserted else { continue }
      var mergedKey = key
      var suffix = 2
      while deviceIDsByInputKey[mergedKey] != nil {
        mergedKey = "portrait-\(key)-\(suffix)"
        suffix += 1
      }
      deviceIDsByInputKey[mergedKey] = deviceID
      deviceNamesByInputKey[mergedKey] = portraitDeviceNamesByInputKey[key] ?? key
    }
    return make(
      deviceIDsByInputKey: deviceIDsByInputKey,
      deviceNamesByInputKey: deviceNamesByInputKey)
  }

  private static func sanitizedTrackID(_ value: String) -> String {
    let scalars = value.lowercased().unicodeScalars.map { scalar -> UnicodeScalar in
      CharacterSet.alphanumerics.contains(scalar) ? scalar : UnicodeScalar(0x2D)!
    }
    let result = String(String.UnicodeScalarView(scalars))
      .split(separator: "-", omittingEmptySubsequences: true)
      .joined(separator: "-")
    return result.isEmpty ? "audio" : result
  }

  private static func percentEncodedFileName(_ value: String) -> String {
    let encoded = value.utf8.map { byte -> String in
      switch byte {
      case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
        String(UnicodeScalar(byte))
      default: String(format: "%%%02X", byte)
      }
    }.joined()
    return encoded.isEmpty ? "Audio" : encoded
  }
}

public enum SessionRecordFinalizationResult: Sendable {
  case finalized
  /// The package was left in place without being finished.
  case preservedIncomplete
  /// The package held no media, or the record was cancelled, so it was deleted.
  case discarded
  case failed(any Error)
}

/// Canvas video held after its first sync sample until every recorded Canvas has one.
///
/// Dropping the oldest samples would cut the GOP that the sync sample starts, so a window that
/// spans more than `maximumDuration`, the same 60 seconds as the pending audio window, fails the
/// record instead.
struct SessionRecordPendingVideoWindow {
  static let maximumDuration = CMTime(seconds: 60, preferredTimescale: 600)

  private let maximumDuration: CMTime
  private var samples: [CMSampleBuffer] = []
  private var hasOverflowed = false

  init(maximumDuration: CMTime = Self.maximumDuration) {
    self.maximumDuration = maximumDuration
  }

  /// Holds `sampleBuffer`. Returns false once, when the window first overflows; it then lets go
  /// of its samples and ignores later ones, since the record has failed.
  mutating func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
    guard !hasOverflowed else { return true }
    samples.append(sampleBuffer)
    guard let first = samples.first,
      CMTimeCompare(
        CMTimeSubtract(sampleBuffer.presentationTimeStamp, first.presentationTimeStamp),
        maximumDuration) > 0
    else { return true }
    hasOverflowed = true
    samples.removeAll(keepingCapacity: false)
    return false
  }

  mutating func drain() -> [CMSampleBuffer] {
    defer { samples.removeAll(keepingCapacity: false) }
    return samples
  }
}

/// Writes one Output Session record to one `.ldtxrecord` package.
///
/// Capture sessions and subscriptions are owned outside this service. The
/// service is deliberately cheap to replace at a Session Record Cut boundary.
// @unchecked Sendable: Media-path state (`package`, the recording pipelines, the pending windows,
// `sideRecordersByTrackID`, `timelineNormalizer`, `videoCodecString`) is touched only on
// `mediaQueue`, and the lifecycle flags other threads read (`state`, `acceptedFirstVideo`,
// `recordingClockOrigin`, the stop options) are guarded by `stateLock`. `stopHandlers` and
// `finalizationResult` are touched only from `@MainActor` methods.
public final class SessionRecordService: @unchecked Sendable {
  private struct PendingFirstVideo {
    let sampleBuffer: CMSampleBuffer
    let audioFormatDescription: CMAudioFormatDescription?
  }
  // @unchecked Sendable: The `CMSampleBuffer` is only read, and is handed synchronously to a
  // `mediaQueue.sync` block that finishes before the caller returns.
  private struct SendableSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
  }

  private enum State {
    case idle
    case writing
    case stopping
    case stopped
  }

  public let packageDirectory: URL

  private var package: DASHRecordingPackageWriter?
  private var timelineNormalizer: RecordingTimelineNormalizer?
  private let inputRecordingWindow = SessionRecordInputWindow()
  private let mainAudioRecordingWindow = SessionRecordInputWindow()
  private let pendingAudioWindow = SessionRecordPendingAudioWindow()
  private let pendingPortraitAudioWindow = SessionRecordPendingAudioWindow()
  private var recordingPipeline: SessionRecordingPipeline?
  private var portraitRecordingPipeline: SessionRecordingPipeline?
  private let recordID: String
  private let writerConfiguration: SegmentedMP4WriterConfiguration
  private let portraitWriterConfiguration: SegmentedMP4WriterConfiguration
  private let audioTracks: [SessionRecordAudioTrack]
  private let targetSegmentDurationSeconds: Int
  private let failureHandler: @MainActor (Error) -> Void
  private let customFields: [String: String]
  private let recordsLandscape: Bool
  private let recordsPortrait: Bool
  private let mediaQueue = DispatchQueue(label: "tokyo.kaito.ldtx.record-service-media")
  private let stateLock = NSLock()
  private var sideRecordersByTrackID: [String: AudioSideStreamRecorder] = [:]
  private var state: State = .idle
  private var discardsPackageWhenStopped = false
  private var preservesIncompletePackageWhenStopped = false
  private var stopHandlers: [@MainActor @Sendable (SessionRecordFinalizationResult) -> Void] = []
  private var videoCodecString: String?
  private var recordingClockOrigin: ContinuousClock.Instant?
  private var resourcePreparationFailed = false
  private var acceptedFirstVideo = false
  private var acceptedFirstPortraitVideo = false
  private var pendingFirstVideo: PendingFirstVideo?
  private var pendingFirstPortraitVideo: PendingFirstVideo?
  private var pendingLandscapeVideo = SessionRecordPendingVideoWindow()
  private var pendingPortraitVideo = SessionRecordPendingVideoWindow()
  public var hasAcceptedFirstVideo: Bool {
    stateLock.withLock {
      (!recordsLandscape || acceptedFirstVideo)
        && (!recordsPortrait || acceptedFirstPortraitVideo)
    }
  }
  private var hasEstablishedRecordingTimeline: Bool {
    stateLock.withLock {
      (recordsLandscape && acceptedFirstVideo)
        || (recordsPortrait && acceptedFirstPortraitVideo)
    }
  }
  public var recordsLandscapeOutput: Bool { recordsLandscape }
  public var recordsPortraitOutput: Bool { recordsPortrait }
  private var finalizationResult: SessionRecordFinalizationResult?
  private let firstVideoAccepted: @MainActor @Sendable (URL) -> Void

  public init(
    baseDirectory: URL,
    recordID: String,
    writerConfiguration: SegmentedMP4WriterConfiguration,
    portraitWriterConfiguration: SegmentedMP4WriterConfiguration? = nil,
    audioTracks: [SessionRecordAudioTrack],
    recordsLandscape: Bool = true,
    recordsPortrait: Bool = false,
    customFields: [String: String] = [:],
    firstVideoAccepted: @escaping @MainActor @Sendable (URL) -> Void = { _ in },
    failureHandler: @escaping @MainActor (Error) -> Void
  ) throws {
    packageDirectory =
      baseDirectory
      .appendingPathComponent(recordID, isDirectory: true)
      .appendingPathExtension(RecordingPackage.pathExtension)
    // Reserve the package now, not at the first video: track encoders that start on a key
    // frame tick deliver it late, and auxiliary artifacts must not take the name meanwhile.
    try Self.reservePackageDirectory(packageDirectory)
    self.audioTracks = audioTracks
    self.customFields = customFields
    self.firstVideoAccepted = firstVideoAccepted
    self.recordsLandscape = recordsLandscape
    self.recordsPortrait = recordsPortrait
    self.recordID = recordID
    self.writerConfiguration = writerConfiguration
    self.portraitWriterConfiguration = portraitWriterConfiguration ?? writerConfiguration
    targetSegmentDurationSeconds = writerConfiguration.targetSegmentDurationSeconds
    self.failureHandler = failureHandler
  }

  public static func makeRecordID(date: Date = Date()) -> String {
    "LDTX\(makeTimestamp(date: date))"
  }

  /// Calls `body` with record IDs from `date` on, one millisecond later each time a package
  /// with that ID already exists.
  public static func withUniqueRecordID<T>(
    date: Date = Date(), maxAttempts: Int = 1_000, _ body: (String) throws -> T
  ) throws -> T {
    // The formatter rounds to the nearest millisecond, so start from the same one.
    let firstMillisecond = (date.timeIntervalSince1970 * 1_000).rounded()
    var attempt = 0
    while true {
      let candidate = Date(timeIntervalSince1970: (firstMillisecond + Double(attempt)) / 1_000)
      do {
        return try body(makeRecordID(date: candidate))
      } catch SessionRecordServiceError.recordingPackageAlreadyExists
        where attempt + 1 < maxAttempts
      {
        attempt += 1
      }
    }
  }

  public static func makeTimestamp(date: Date = Date()) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions.insert(.withFractionalSeconds)
    formatter.formatOptions.remove(.withDashSeparatorInDate)
    formatter.formatOptions.remove(.withColonSeparatorInTime)
    formatter.formatOptions.remove(.withTimeZone)
    formatter.timeZone = .current
    return formatter.string(from: date)
  }

  @MainActor public func start() throws {
    let started = stateLock.withLock { () -> Bool in
      guard state == .idle else { return false }
      state = .writing
      return true
    }
    guard started else { throw SessionRecordServiceError.alreadyStarted }
  }

  public func appendMainVideo(_ sampleBuffer: CMSampleBuffer) {
    guard recordsLandscape else { return }
    let sample = SendableSampleBuffer(value: sampleBuffer)
    mediaQueue.sync { appendMainVideoOnMediaQueue(sample.value) }
  }

  public func appendPortraitVideo(_ sampleBuffer: CMSampleBuffer) {
    guard recordsPortrait else { return }
    let sample = SendableSampleBuffer(value: sampleBuffer)
    mediaQueue.sync {
      guard isWriting else { return }
      if !hasAcceptedFirstPortraitVideo {
        if pendingFirstPortraitVideo != nil {
          if !pendingPortraitVideo.append(sample.value) { reportPendingVideoOverflow() }
          return
        }
        do {
          try acceptFirstPortraitVideoOnMediaQueue(sample.value)
        } catch {
          Task { @MainActor in failureHandler(error) }
        }
      } else {
        activateRecordingTimelineIfNeeded(at: sample.value.presentationTimeStamp)
        portraitRecordingPipeline?.appendVideo(sample.value)
      }
    }
  }

  private func acceptFirstPortraitVideoOnMediaQueue(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription? = nil
  ) throws {
    guard isWriting else { throw SessionRecordServiceError.notWriting }
    guard !hasAcceptedFirstPortraitVideo, pendingFirstPortraitVideo == nil else {
      throw SessionRecordServiceError.firstVideoAlreadyAccepted
    }
    guard Self.isSyncVideoSample(sampleBuffer) else {
      throw SessionRecordServiceError.firstVideoMustBeSync
    }
    try prepareResourcesIfNeeded()
    try configureVideoCodecIfNeeded(from: sampleBuffer)
    pendingFirstPortraitVideo = PendingFirstVideo(
      sampleBuffer: sampleBuffer,
      audioFormatDescription: mainAudioFormatDescription)
    try commitInitialCanvasesIfReady()
  }

  public func acceptFirstPortraitVideo(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription? = nil
  ) throws {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    try mediaQueue.sync {
      try acceptFirstPortraitVideoOnMediaQueue(
        sample.value, mainAudioFormatDescription: mainAudioFormatDescription)
    }
  }

  private func reportPendingVideoOverflow() {
    Task { @MainActor in
      failureHandler(SessionRecordServiceError.otherCanvasVideoDidNotStart)
    }
  }

  private func appendMainVideoOnMediaQueue(_ sampleBuffer: CMSampleBuffer) {
    guard isWriting else { return }
    if !acceptedFirstVideo {
      if pendingFirstVideo != nil {
        if !pendingLandscapeVideo.append(sampleBuffer) { reportPendingVideoOverflow() }
        return
      }
      do {
        try acceptFirstVideoOnMediaQueue(sampleBuffer)
      } catch {
        Task { @MainActor in failureHandler(error) }
      }
      return
    }
    appendCommittedMainVideo(sampleBuffer)
  }

  /// Atomically prepares a new record package and commits its first sync video sample.
  public func acceptFirstVideo(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription? = nil
  ) throws {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    try mediaQueue.sync {
      try acceptFirstVideoOnMediaQueue(
        sample.value, mainAudioFormatDescription: mainAudioFormatDescription)
    }
  }

  private func acceptFirstVideoOnMediaQueue(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription? = nil
  ) throws {
    guard isWriting else { throw SessionRecordServiceError.notWriting }
    guard !acceptedFirstVideo, pendingFirstVideo == nil else {
      throw SessionRecordServiceError.firstVideoAlreadyAccepted
    }
    guard Self.isSyncVideoSample(sampleBuffer) else {
      throw SessionRecordServiceError.firstVideoMustBeSync
    }
    try prepareResourcesIfNeeded()
    try configureVideoCodecIfNeeded(from: sampleBuffer)
    pendingFirstVideo = PendingFirstVideo(
      sampleBuffer: sampleBuffer,
      audioFormatDescription: mainAudioFormatDescription)
    try commitInitialCanvasesIfReady()
  }

  private func commitInitialCanvasesIfReady() throws {
    guard !recordsLandscape || pendingFirstVideo != nil,
      !recordsPortrait || pendingFirstPortraitVideo != nil
    else { return }
    let starts = [pendingFirstVideo, pendingFirstPortraitVideo].compactMap {
      $0?.sampleBuffer.presentationTimeStamp
    }
    guard let origin = starts.min(by: { CMTimeCompare($0, $1) < 0 }) else {
      throw SessionRecordServiceError.resourcePreparationFailed
    }
    activateRecordingTimelineIfNeeded(at: origin)
    if let pendingFirstVideo {
      guard let recordingPipeline else {
        throw SessionRecordServiceError.resourcePreparationFailed
      }
      try recordingPipeline.appendFirstVideo(
        pendingFirstVideo.sampleBuffer,
        mainAudioFormatDescription: pendingFirstVideo.audioFormatDescription)
    }
    if let pendingFirstPortraitVideo {
      guard let portraitRecordingPipeline else {
        throw SessionRecordServiceError.resourcePreparationFailed
      }
      try portraitRecordingPipeline.appendFirstVideo(
        pendingFirstPortraitVideo.sampleBuffer,
        mainAudioFormatDescription: pendingFirstPortraitVideo.audioFormatDescription)
    }
    stateLock.withLock {
      acceptedFirstVideo = pendingFirstVideo != nil
      acceptedFirstPortraitVideo = pendingFirstPortraitVideo != nil
    }
    Task { @MainActor [firstVideoAccepted, packageDirectory] in
      firstVideoAccepted(packageDirectory)
    }
    let landscapeStart = pendingFirstVideo?.sampleBuffer.presentationTimeStamp
    for pending in pendingAudioWindow.drain(startingAt: origin) {
      switch pending {
      case .main(let audio):
        if let landscapeStart,
          CMTimeCompare(audio.presentationTimeStamp, landscapeStart) >= 0
        {
          appendCommittedMainAudioMix(audio)
        }
      case .input(let audio, let trackID):
        appendCommittedInputAudio(audio, trackID: trackID)
      }
    }
    if let pendingFirstPortraitVideo, let portraitRecordingPipeline {
      for pending in pendingPortraitAudioWindow.drain(
        startingAt: pendingFirstPortraitVideo.sampleBuffer.presentationTimeStamp)
      {
        guard case .main(let audio) = pending else { continue }
        portraitRecordingPipeline.appendAudio(audio)
      }
    }
    for sample in pendingLandscapeVideo.drain() { appendCommittedMainVideo(sample) }
    for sample in pendingPortraitVideo.drain() { portraitRecordingPipeline?.appendVideo(sample) }
    pendingFirstVideo = nil
    pendingFirstPortraitVideo = nil
  }

  private func appendCommittedMainVideo(_ sampleBuffer: CMSampleBuffer) {
    if videoCodecString == nil {
      do {
        try configureVideoCodecIfNeeded(from: sampleBuffer)
      } catch {
        Task { @MainActor in failureHandler(error) }
        return
      }
    }
    activateRecordingTimelineIfNeeded(at: sampleBuffer.presentationTimeStamp)
    recordingPipeline?.appendVideo(sampleBuffer)
  }

  public func appendMainAudioMix(_ sampleBuffer: CMSampleBuffer) {
    guard recordsLandscape else { return }
    let sample = SendableSampleBuffer(value: sampleBuffer)
    mediaQueue.sync { appendMainAudioMixOnMediaQueue(sample.value) }
  }

  public func appendPortraitAudioMix(_ sampleBuffer: CMSampleBuffer) {
    guard recordsPortrait else { return }
    let sample = SendableSampleBuffer(value: sampleBuffer)
    mediaQueue.sync {
      guard isWriting else { return }
      guard hasAcceptedFirstPortraitVideo else {
        pendingPortraitAudioWindow.append(.main(sample.value))
        return
      }
      portraitRecordingPipeline?.appendAudio(sample.value)
    }
  }

  private func appendMainAudioMixOnMediaQueue(_ sampleBuffer: CMSampleBuffer) {
    guard isWriting else { return }
    guard acceptedFirstVideo else {
      bufferPendingAudio(.main(sampleBuffer))
      return
    }
    appendCommittedMainAudioMix(sampleBuffer)
  }

  public func appendInputAudio(_ sampleBuffer: CMSampleBuffer, trackID: String) {
    let sample = SendableSampleBuffer(value: sampleBuffer)
    mediaQueue.sync { appendInputAudioOnMediaQueue(sample.value, trackID: trackID) }
  }

  private func appendInputAudioOnMediaQueue(_ sampleBuffer: CMSampleBuffer, trackID: String) {
    guard isWriting else { return }
    guard hasEstablishedRecordingTimeline else {
      bufferPendingAudio(.input(sampleBuffer, trackID: trackID))
      return
    }
    appendCommittedInputAudio(sampleBuffer, trackID: trackID)
  }

  /// Closes the raw-input side of this recording at the Output Session's stop
  /// boundary. Main-stream encoders may still flush already accepted samples.
  public func sealInputAudio() {
    mediaQueue.sync { inputRecordingWindow.seal() }
  }

  @MainActor public func stop(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void = {
      _ in
    }
  ) {
    finalizeStop(completionHandler: completionHandler)
  }

  /// Finalizes a completed record at a Cut boundary.  A Cut ends only this
  /// record package; the Output Session itself remains active.
  @MainActor public func finishAfterCut(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void = {
      _ in
    }
  ) {
    stop(completionHandler: completionHandler)
  }

  @MainActor private func finalizeStop(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void
  ) {
    if let finalizationResult {
      Task { @MainActor in completionHandler(finalizationResult) }
      return
    }
    stopHandlers.append(completionHandler)
    let beganStopping = stateLock.withLock { () -> Bool in
      guard state != .stopping && state != .stopped else { return false }
      let previousState = state
      state = .stopping
      discardsPackageWhenStopped =
        discardsPackageWhenStopped || previousState == .idle
      return true
    }
    guard beganStopping else { return }
    mediaQueue.async { [weak self] in self?.beginStoppingOnMediaQueue() }
  }

  private func beginStoppingOnMediaQueue() {
    inputRecordingWindow.seal()
    mainAudioRecordingWindow.seal()
    pendingAudioWindow.seal()
    pendingPortraitAudioWindow.seal()
    guard let timelineNormalizer else {
      finishPackage()
      return
    }
    let recorders = Array(sideRecordersByTrackID.values)
    let recordingEnd = timelineNormalizer.finish()
    finishSideRecorders(recorders, at: 0, endingAt: recordingEnd)
  }

  /// Stops writers after an abnormal Session termination while deliberately
  /// leaving the recording package incomplete.
  @MainActor public func stopPreservingIncompletePackage(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void = {
      _ in
    }
  ) {
    stateLock.withLock { preservesIncompletePackageWhenStopped = true }
    stop(completionHandler: completionHandler)
  }

  /// Abandons lifecycle ownership without waiting for a media callback that
  /// exceeded the bounded drain deadline. The incomplete package is left in
  /// place and the stalled media executor is deliberately not re-entered.
  @MainActor public func abandonAfterMediaDrainTimeout() {
    let handlers = stopHandlers
    stopHandlers = []
    stateLock.withLock {
      preservesIncompletePackageWhenStopped = true
      state = .stopped
      finalizationResult = .preservedIncomplete
    }
    for handler in handlers { handler(.preservedIncomplete) }
  }

  /// Cancels a replacement service whose first video commit failed.
  @MainActor public func cancelBeforeFirstVideo(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void = {
      _ in
    }
  ) {
    guard !hasAcceptedFirstVideo else {
      stopPreservingIncompletePackage(completionHandler: completionHandler)
      return
    }
    stateLock.withLock { discardsPackageWhenStopped = true }
    stop(completionHandler: completionHandler)
  }

  /// Approximate time on the recording bundle timeline for auxiliary artifacts.
  /// This clock is monotonic but is not synchronized to media presentation timestamps.
  public func recordingTimelineMilliseconds() -> UInt64? {
    guard
      let recordingClockOrigin = stateLock.withLock({
        state == .writing ? self.recordingClockOrigin : nil
      })
    else { return nil }
    let components = recordingClockOrigin.duration(to: .now).components
    guard components.seconds >= 0 else { return nil }
    let seconds = UInt64(components.seconds)
    let milliseconds = UInt64(max(components.attoseconds, 0) / 1_000_000_000_000_000)
    let (scaledSeconds, overflow) = seconds.multipliedReportingOverflow(by: 1_000)
    guard !overflow else { return UInt64.max }
    let (result, additionOverflow) = scaledSeconds.addingReportingOverflow(milliseconds)
    return additionOverflow ? UInt64.max : result
  }

  private func prepareResourcesIfNeeded() throws {
    if package != nil { return }
    if resourcePreparationFailed { throw SessionRecordServiceError.resourcePreparationFailed }
    do {
      try RecordingCustomFieldsFile.write(customFields, to: packageDirectory)
      let recordingAudioTracks = audioTracks.map {
        DASHRecordingAudioTrack(
          id: $0.trackID,
          displayName: $0.displayName,
          fileNameStem: $0.fileNameStem)
      }
      let package = try DASHRecordingPackageWriter(
        configuration: DASHRecordingPackageConfiguration(
          directory: packageDirectory,
          recordID: recordID,
          targetDurationSeconds: writerConfiguration.targetSegmentDurationSeconds,
          videoCodecs: "",
          audioCodecs: "mp4a.40.2",
          bandwidth: writerConfiguration.videoBitRate + writerConfiguration.audioBitRate,
          landscapeBandwidth: writerConfiguration.videoBitRate + writerConfiguration.audioBitRate,
          portraitBandwidth: portraitWriterConfiguration.videoBitRate
            + portraitWriterConfiguration.audioBitRate,
          audioTracks: recordingAudioTracks,
          recordsLandscape: recordsLandscape,
          recordsPortrait: recordsPortrait),
        directoryIsReserved: true)
      let timelineNormalizer = RecordingTimelineNormalizer()
      let pipelineFailureHandler: @Sendable (Error) -> Void = { [failureHandler] error in
        Task { @MainActor in
          failureHandler(
            ProgramOutputFlowInterruptionError.recordingWriterFailed(
              error.localizedDescription))
        }
      }
      let recordingPipeline =
        try recordsLandscape
        ? SessionRecordingPipeline(
          package: package,
          canvas: .landscape,
          targetSegmentDurationSeconds: writerConfiguration.targetSegmentDurationSeconds,
          startNumber: writerConfiguration.startNumber,
          timelineNormalizer: timelineNormalizer,
          failureHandler: pipelineFailureHandler)
        : nil
      let portraitRecordingPipeline =
        try recordsPortrait
        ? SessionRecordingPipeline(
          package: package,
          canvas: .portrait,
          targetSegmentDurationSeconds: writerConfiguration.targetSegmentDurationSeconds,
          startNumber: writerConfiguration.startNumber,
          timelineNormalizer: timelineNormalizer,
          failureHandler: pipelineFailureHandler)
        : nil
      var sideRecorders: [String: AudioSideStreamRecorder] = [:]
      for track in audioTracks {
        guard let trackRecorder = package.audioTracks[track.trackID] else {
          throw SessionRecordServiceError.missingAudioTrack(track.trackID)
        }
        sideRecorders[track.trackID] = try AudioSideStreamRecorder(
          trackRecorder: trackRecorder,
          targetSegmentDurationSeconds: writerConfiguration.targetSegmentDurationSeconds,
          timelineNormalizer: timelineNormalizer,
          timelineTrackID: track.trackID,
          failureHandler: { [failureHandler] error in
            // Keep the original NSError and underlying cause for #279.
            Task { @MainActor in failureHandler(error) }
          })
      }
      self.package = package
      self.timelineNormalizer = timelineNormalizer
      self.recordingPipeline = recordingPipeline
      self.portraitRecordingPipeline = portraitRecordingPipeline
      sideRecordersByTrackID = sideRecorders
      logPackageCreation()
    } catch {
      resourcePreparationFailed = true
      if let error = error as? SessionRecordServiceError { throw error }
      throw ProgramOutputFlowInterruptionError.recordingWriterFailed(error.localizedDescription)
    }
  }

  private static func reservePackageDirectory(_ packageDirectory: URL) throws {
    let fileManager = FileManager.default
    try fileManager.createDirectory(
      at: packageDirectory.deletingLastPathComponent(),
      withIntermediateDirectories: true)
    do {
      try fileManager.createDirectory(at: packageDirectory, withIntermediateDirectories: false)
    } catch {
      if fileManager.fileExists(atPath: packageDirectory.path) {
        throw SessionRecordServiceError.recordingPackageAlreadyExists(packageDirectory)
      }
      throw error
    }
  }

  private func configureVideoCodecIfNeeded(from sampleBuffer: CMSampleBuffer) throws {
    guard videoCodecString == nil else { return }
    let codecString = try H264VideoEncoder.codecString(from: sampleBuffer)
    videoCodecString = codecString
    package?.setVideoCodecs(codecString)
  }

  private static func isSyncVideoSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return false }
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
      as? [[CFString: Any]]
    return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
  }

  private func bufferPendingAudio(_ sample: SessionRecordPendingAudioWindow.Sample) {
    pendingAudioWindow.append(sample)
  }

  private var hasAcceptedFirstPortraitVideo: Bool {
    stateLock.withLock { acceptedFirstPortraitVideo }
  }

  private func appendCommittedMainAudioMix(_ sampleBuffer: CMSampleBuffer) {
    guard let recordingPipeline else { return }
    mainAudioRecordingWindow.submit(sampleBuffer) { recordingPipeline.appendAudio($0) }
  }

  private func appendCommittedInputAudio(_ sampleBuffer: CMSampleBuffer, trackID: String) {
    guard let recorder = sideRecordersByTrackID[trackID] else { return }
    inputRecordingWindow.submit(sampleBuffer) { recorder.append($0) }
  }

  private func activateRecordingTimelineIfNeeded(at presentationTime: CMTime) {
    guard let origin = timelineNormalizer?.activate(at: presentationTime) else { return }
    stateLock.withLock {
      if recordingClockOrigin == nil { recordingClockOrigin = .now }
    }
    inputRecordingWindow.activate(at: origin)
    mainAudioRecordingWindow.activate(at: origin)
  }

  private let finalizationID = UUID()

  private func finishSideRecorders(
    _ recorders: [AudioSideStreamRecorder], at index: Int, endingAt: CMTime?
  ) {
    guard index < recorders.count else {
      finishRecordingPipelines(
        [recordingPipeline, portraitRecordingPipeline].compactMap { $0 },
        at: 0)
      return
    }
    sessionRecordServiceLogger.notice(
      "recording finalization id=\(self.finalizationID, privacy: .public) phase=side-audio index=\(index) completed=false"
    )
    recorders[index].finish(at: endingAt) { [weak self] in
      self?.mediaQueue.async { [weak self] in
        guard let self else { return }
        sessionRecordServiceLogger.notice(
          "recording finalization id=\(self.finalizationID, privacy: .public) phase=side-audio index=\(index) completed=true"
        )
        self.finishSideRecorders(recorders, at: index + 1, endingAt: endingAt)
      }
    }
  }

  private func finishRecordingPipelines(
    _ pipelines: [SessionRecordingPipeline],
    at index: Int
  ) {
    guard index < pipelines.count else {
      finishPackage()
      return
    }
    sessionRecordServiceLogger.notice(
      "recording finalization id=\(self.finalizationID, privacy: .public) phase=canvas index=\(index) completed=false"
    )
    pipelines[index].finish { [weak self] in
      self?.mediaQueue.async { [weak self] in
        guard let self else { return }
        sessionRecordServiceLogger.notice(
          "recording finalization id=\(self.finalizationID, privacy: .public) phase=canvas index=\(index) completed=true"
        )
        self.finishRecordingPipelines(pipelines, at: index + 1)
      }
    }
  }

  private func finishPackage() {
    let stopOptions = stateLock.withLock {
      () -> (
        discardsPackage: Bool, preservesIncompletePackage: Bool,
        acceptedFirstVideo: Bool, resourcePreparationFailed: Bool
      ) in
      let options = (
        discardsPackageWhenStopped,
        preservesIncompletePackageWhenStopped,
        acceptedFirstVideo || acceptedFirstPortraitVideo,
        resourcePreparationFailed
      )
      return options
    }
    if stopOptions.discardsPackage {
      discardCancelledPackage()
      completeStop(.discarded)
      return
    }
    if stopOptions.preservesIncompletePackage {
      if stopOptions.acceptedFirstVideo {
        completeStop(.preservedIncomplete)
      } else {
        discardCancelledPackage()
        completeStop(.discarded)
      }
      return
    }
    do {
      guard let package else {
        if !stopOptions.acceptedFirstVideo && !stopOptions.resourcePreparationFailed {
          // The package holds no media; release the name reserved at creation.
          discardCancelledPackage()
          completeStop(.discarded)
          return
        }
        completeStop(
          .failed(
            ProgramOutputFlowInterruptionError.recordingFinalizationFailed(
              "No video sample was accepted before recording stopped.")))
        return
      }
      sessionRecordServiceLogger.notice(
        "recording finalization id=\(self.finalizationID, privacy: .public) phase=package completed=false"
      )
      try package.finish()
      sessionRecordServiceLogger.notice(
        "recording finalization id=\(self.finalizationID, privacy: .public) phase=package completed=true"
      )
      completeStop(.finalized)
    } catch {
      sessionRecordServiceLogger.error(
        "Record package finalization failed id=\(self.finalizationID, privacy: .public) error=\(PublicErrorDiagnostic(error).description, privacy: .public): \(error.localizedDescription, privacy: .private)"
      )
      // The owner may observe finalization before its asynchronous failure task.
      // Keep the same cause at both boundaries, including NSError userInfo.
      completeStop(.failed(error))
    }
  }

  private func discardCancelledPackage() {
    do {
      if FileManager.default.fileExists(atPath: packageDirectory.path) {
        try FileManager.default.removeItem(at: packageDirectory)
      }
    } catch {
      sessionRecordServiceLogger.error(
        "Cancelled record package cleanup failed: error=\(PublicErrorDiagnostic(error).description, privacy: .public) domain=\((error as NSError).domain, privacy: .private) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .private)"
      )
    }
  }

  private func completeStop(_ result: SessionRecordFinalizationResult) {
    Task { @MainActor [weak self] in self?.completeStopOnMainActor(result) }
  }

  @MainActor private func completeStopOnMainActor(_ result: SessionRecordFinalizationResult) {
    guard finalizationResult == nil else { return }
    finalizationResult = result
    stateLock.withLock { state = .stopped }
    let handlers = stopHandlers
    stopHandlers.removeAll()
    for handler in handlers { handler(result) }
  }

  private var isWriting: Bool { stateLock.withLock { state == .writing } }

  private func logPackageCreation() {
    sessionRecordServiceLogger.notice(
      "Record package created id=\(self.finalizationID, privacy: .public) audioTrackCount=\(self.audioTracks.count, privacy: .public)"
    )
  }
}

final class SessionRecordPendingAudioWindow {
  enum Sample {
    case main(CMSampleBuffer)
    case input(CMSampleBuffer, trackID: String)

    var presentationTimeStamp: CMTime {
      switch self {
      case .main(let sampleBuffer), .input(let sampleBuffer, _):
        sampleBuffer.presentationTimeStamp
      }
    }
  }

  private var samples: [Sample] = []
  private var latestPresentationTime: CMTime?
  private var isSealed = false

  func append(_ sample: Sample) {
    guard !isSealed, sample.presentationTimeStamp.isNumeric else { return }
    samples.append(sample)
    if latestPresentationTime.map({
      CMTimeCompare(sample.presentationTimeStamp, $0) > 0
    }) ?? true {
      latestPresentationTime = sample.presentationTimeStamp
    }
    guard let latestPresentationTime else { return }
    let earliest = CMTimeSubtract(
      latestPresentationTime,
      CMTime(seconds: 60, preferredTimescale: 600))
    samples.removeAll {
      CMTimeCompare($0.presentationTimeStamp, earliest) < 0
    }
  }

  func drain(startingAt presentationTime: CMTime) -> [Sample] {
    guard !isSealed else { return [] }
    let accepted = samples.filter {
      CMTimeCompare($0.presentationTimeStamp, presentationTime) >= 0
    }
    samples.removeAll(keepingCapacity: false)
    latestPresentationTime = nil
    return accepted
  }

  func seal() {
    isSealed = true
    samples.removeAll(keepingCapacity: false)
    latestPresentationTime = nil
  }
}

// @unchecked Sendable: All mutable state is read and written only while holding `lock`, including
// the `output` callbacks that drain pending samples.
final class SessionRecordInputWindow: @unchecked Sendable {
  private struct PendingSample {
    var sampleBuffer: CMSampleBuffer
    var output: @Sendable (CMSampleBuffer) -> Void
  }

  private let lock = NSLock()
  private var startPresentationTime: CMTime?
  private var latestPendingPresentationTime: CMTime?
  private var isSealed = false
  private var pendingSamples: [PendingSample] = []

  func activate(at presentationTime: CMTime) {
    guard presentationTime.isNumeric else { return }
    lock.lock()
    defer { lock.unlock() }
    guard !isSealed, startPresentationTime == nil else { return }
    startPresentationTime = presentationTime
    let accepted = pendingSamples.filter {
      CMTimeCompare($0.sampleBuffer.presentationTimeStamp, presentationTime) >= 0
    }
    pendingSamples.removeAll(keepingCapacity: false)
    latestPendingPresentationTime = nil
    // Keep the lock while draining so a newly arriving sample cannot overtake
    // an older buffered sample from the same capture callback queue.
    for sample in accepted {
      sample.output(sample.sampleBuffer)
    }
  }

  func submit(
    _ sampleBuffer: CMSampleBuffer,
    output: @escaping @Sendable (CMSampleBuffer) -> Void
  ) {
    let presentationTime = sampleBuffer.presentationTimeStamp
    guard presentationTime.isNumeric else { return }
    lock.lock()
    defer { lock.unlock() }
    guard !isSealed else { return }
    guard let startPresentationTime else {
      pendingSamples.append(PendingSample(sampleBuffer: sampleBuffer, output: output))
      if latestPendingPresentationTime.map({
        CMTimeCompare(presentationTime, $0) > 0
      }) ?? true {
        latestPendingPresentationTime = presentationTime
      }
      trimPendingSamples()
      return
    }
    guard CMTimeCompare(presentationTime, startPresentationTime) >= 0 else { return }
    output(sampleBuffer)
  }

  private func trimPendingSamples() {
    guard let latestPendingPresentationTime else { return }
    let earliest = CMTimeSubtract(
      latestPendingPresentationTime, CMTime(seconds: 60, preferredTimescale: 600))
    pendingSamples.removeAll {
      CMTimeCompare($0.sampleBuffer.presentationTimeStamp, earliest) < 0
    }
  }

  func seal() {
    lock.withLock {
      isSealed = true
      pendingSamples.removeAll(keepingCapacity: false)
      latestPendingPresentationTime = nil
    }
  }
}

public enum SessionRecordServiceError: Error, LocalizedError {
  case alreadyStarted
  case recordingPackageAlreadyExists(URL)
  case missingAudioTrack(String)
  case notWriting
  case firstVideoAlreadyAccepted
  case firstVideoMustBeSync
  case resourcePreparationFailed
  /// One Canvas started while the other produced no sync sample for the pending video window.
  case otherCanvasVideoDidNotStart

  public var errorDescription: String? {
    switch self {
    case .alreadyStarted: "The record service can only be started once."
    case .recordingPackageAlreadyExists(let url):
      "A recording with the same date and time ID already exists: \(url.lastPathComponent)"
    case .missingAudioTrack(let id):
      "The recording package is missing audio track \(id)."
    case .notWriting: "The record service is not accepting media."
    case .firstVideoAlreadyAccepted: "The first video sample was already accepted."
    case .firstVideoMustBeSync: "A Session Record must begin with a sync video sample."
    case .resourcePreparationFailed: "Recording resources could not be prepared."
    case .otherCanvasVideoDidNotStart:
      "One Canvas did not start its video within 60 seconds of the other, so the recording stopped."
    }
  }
}
