// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import LDTXAudioKit
import LDTXCorelibs
import LDTXMP4
import LDTXRecording
import OSLog

private let hlsByteRangeRecordingLogger = Logger(
  subsystem: "tokyo.kaito.ldtx",
  category: "HLSByteRangeRecording"
)

struct HLSByteRangeRecordingAudioTrack: Sendable {
  var id: String
  var displayName: String
  var fileNameStem: String
}

struct HLSByteRangeRecordingPackageConfiguration: Sendable {
  var directory: URL
  var recordID: String
  var targetDurationSeconds: Int
  var videoCodecs: String
  var audioCodecs: String
  var bandwidth: Int
  var landscapeBandwidth: Int
  var portraitBandwidth: Int
  var includesMainAudioTrack: Bool
  var audioTracks: [HLSByteRangeRecordingAudioTrack]
  var formatVersion: Int
  var recordsLandscape: Bool
  var recordsPortrait: Bool

  init(
    directory: URL,
    recordID: String,
    targetDurationSeconds: Int,
    videoCodecs: String,
    audioCodecs: String,
    bandwidth: Int,
    landscapeBandwidth: Int? = nil,
    portraitBandwidth: Int? = nil,
    includesMainAudioTrack: Bool,
    audioTracks: [HLSByteRangeRecordingAudioTrack],
    formatVersion: Int = 2,
    recordsLandscape: Bool = true,
    recordsPortrait: Bool = false
  ) {
    self.directory = directory
    self.recordID = recordID
    self.targetDurationSeconds = targetDurationSeconds
    self.videoCodecs = videoCodecs
    self.audioCodecs = audioCodecs
    self.bandwidth = bandwidth
    self.landscapeBandwidth = landscapeBandwidth ?? bandwidth
    self.portraitBandwidth = portraitBandwidth ?? bandwidth
    self.includesMainAudioTrack = includesMainAudioTrack
    self.audioTracks = audioTracks
    self.formatVersion = formatVersion
    self.recordsLandscape = recordsLandscape
    self.recordsPortrait = recordsPortrait
  }
}

// @unchecked Sendable: The mutable `configuration` is read and written only inside
// `configurationLock`; every other member is an immutable `let` and the track recorders are
// themselves lock-protected.
final class HLSByteRangeRecordingPackage: @unchecked Sendable {
  static let fragmentedMainMediaFileName = "main.fragmented.mp4"
  static let landscapeMediaFileName = "landscape.fragmented.mp4"
  static let portraitMediaFileName = "portrait.fragmented.mp4"
  let directory: URL
  let recordID: String
  let mainTrack: HLSByteRangeTrackRecorder
  let canvasTracks: [RecordingCanvas: HLSByteRangeTrackRecorder]
  let audioTracks: [String: HLSByteRangeTrackRecorder]
  private let configurationLock = NSLock()
  private var configuration: HLSByteRangeRecordingPackageConfiguration
  private let finalizedMarkerURL: URL

  init(
    configuration: HLSByteRangeRecordingPackageConfiguration,
    directoryIsReserved: Bool = false
  ) throws {
    directory = configuration.directory
    recordID = configuration.recordID
    self.configuration = configuration
    if !directoryIsReserved {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    finalizedMarkerURL = directory.appendingPathComponent(
      RecordingPackage.finalizedMarkerFileName
    )
    if FileManager.default.fileExists(atPath: finalizedMarkerURL.path) {
      try FileManager.default.removeItem(at: finalizedMarkerURL)
    }
    let infoAudioTracks = configuration.audioTracks.map { track in
      RecordingPackageInfoAudioTrack(
        identifier: track.id,
        name: track.displayName,
        mediaFile: "\(track.fileNameStem).m4a"
      )
    }
    let infoData =
      if configuration.formatVersion == 3 {
        try RecordingPackageInfo.v3Data(
          identifier: configuration.recordID,
          landscapeMediaFile: configuration.recordsLandscape ? Self.landscapeMediaFileName : nil,
          portraitMediaFile: configuration.recordsPortrait ? Self.portraitMediaFileName : nil,
          audioTracks: infoAudioTracks)
      } else {
        try RecordingPackageInfo.data(
          identifier: configuration.recordID,
          mainMediaFile: Self.fragmentedMainMediaFileName,
          audioTracks: infoAudioTracks)
      }
    try infoData.write(
      to: directory.appendingPathComponent(RecordingPackageInfo.fileName),
      options: .atomic
    )
    try RecordingPackage.remuxReadme.write(
      to: directory.appendingPathComponent(RecordingPackage.readmeFileName),
      atomically: true,
      encoding: .utf8
    )

    var canvasTracks: [RecordingCanvas: HLSByteRangeTrackRecorder] = [:]
    if configuration.formatVersion == 3 {
      if configuration.recordsLandscape {
        canvasTracks[.landscape] = try HLSByteRangeTrackRecorder(
          directory: directory, mediaFileName: Self.landscapeMediaFileName)
      }
      if configuration.recordsPortrait {
        canvasTracks[.portrait] = try HLSByteRangeTrackRecorder(
          directory: directory, mediaFileName: Self.portraitMediaFileName)
      }
    } else {
      canvasTracks[.landscape] = try HLSByteRangeTrackRecorder(
        directory: directory, mediaFileName: Self.fragmentedMainMediaFileName)
    }
    guard let primaryTrack = canvasTracks[.landscape] ?? canvasTracks[.portrait] else {
      throw HLSByteRangeRecordingPackageError.missingTrack("canvas")
    }
    self.canvasTracks = canvasTracks
    mainTrack = primaryTrack

    var audioTracks: [String: HLSByteRangeTrackRecorder] = [:]
    for audioTrack in configuration.audioTracks {
      audioTracks[audioTrack.id] = try HLSByteRangeTrackRecorder(
        directory: directory,
        mediaFileName: "\(audioTrack.fileNameStem).m4a",
        playlistFileName: "\(audioTrack.fileNameStem).m3u8"
      )
    }
    self.audioTracks = audioTracks

  }

  func setVideoCodecs(_ codecs: String) {
    configurationLock.withLock {
      configuration.videoCodecs = codecs
    }
  }

  func finish(beforeFinalizedMarker: () throws -> Void = {}) throws {
    for recorder in canvasTracks.values { try recorder.finish() }
    for recorder in audioTracks.values {
      try recorder.finish()
    }
    for recorder in canvasTracks.values { try recorder.validateForFinalization() }
    let finalConfiguration: HLSByteRangeRecordingPackageConfiguration =
      configurationLock.withLock { self.configuration }
    let audioSnapshots = try finalConfiguration.audioTracks.map { track in
      guard let recorder = audioTracks[track.id] else {
        throw HLSByteRangeRecordingPackageError.missingTrack(track.id)
      }
      try recorder.validateForFinalization()
      return (track, try recorder.playlistSnapshot())
    }
    try MPEGDASHManifestWriter.write(
      configuration: finalConfiguration,
      videos: canvasTracks.sorted { $0.key.rawValue < $1.key.rawValue }.map {
        ($0.key, $0.value.snapshot())
      },
      audio: audioSnapshots
    )
    try beforeFinalizedMarker()
    try Data().write(to: finalizedMarkerURL, options: .atomic)
  }
}

struct MP4ByteRange: Equatable, Sendable {
  var offset: Int
  var length: Int

  var dashRange: String { "\(offset)-\(offset + length - 1)" }
}

struct MP4MediaSegmentReference: Equatable, Sendable {
  var range: MP4ByteRange
  var durationSeconds: Double
  var earliestPresentationTimeSeconds: Double
}

struct MP4TrackSnapshot: Equatable, Sendable {
  var mediaFileName: String
  var initialization: MP4ByteRange?
  var segments: [MP4MediaSegmentReference]
  var audioPresentationStartNanoseconds: Int64?
}

// @unchecked Sendable: All mutable state (byte offsets, segments, presentation starts,
// `isFinished`, `storedFailure`) and every use of `playlist` and the media file happen only inside
// `lock`; the other members are immutable `let`s.
final class HLSByteRangeTrackRecorder: @unchecked Sendable {
  private let mediaURL: URL
  private let mediaFileName: String
  private let playlist: InputDeviceHLSPlaylist?
  private let playlistURL: URL?
  private let lock = NSLock()

  private var byteOffset = 0
  private var initialization: MP4ByteRange?
  private var segments: [MP4MediaSegmentReference] = []
  private var presentationStartSeconds: Double?
  private var audioPresentationStartNanoseconds: Int64?
  private var isFinished = false
  private var storedFailure: (any Error)?

  init(
    directory: URL,
    mediaFileName: String,
    playlistFileName: String? = nil
  ) throws {
    self.mediaFileName = mediaFileName
    let resolvedMediaURL = directory.appendingPathComponent(mediaFileName)
    mediaURL = resolvedMediaURL
    let resolvedPlaylistURL = playlistFileName.map { directory.appendingPathComponent($0) }
    playlistURL = resolvedPlaylistURL
    if let resolvedPlaylistURL {
      playlist = InputDeviceHLSPlaylist(
        mediaURL: resolvedMediaURL,
        playlistURL: resolvedPlaylistURL)
    } else {
      playlist = nil
    }

    try FileManager.default.createDirectory(
      at: mediaURL.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    FileManager.default.createFile(atPath: mediaURL.path, contents: nil)
  }

  func write(_ segment: SegmentedMP4Segment) throws {
    try lock.withLock {
      guard !isFinished else { return }
      if let storedFailure { throw storedFailure }

      let offset = byteOffset
      do {
        try append(segment.data)
      } catch {
        if storedFailure == nil { storedFailure = error }
        throw error
      }
      byteOffset += segment.data.count

      switch segment.kind {
      case .initialization:
        let range = MP4ByteRange(offset: offset, length: segment.data.count)
        initialization = range
        try playlist?.appendInitialization(
          InputDeviceHLSByteRange(offset: range.offset, length: range.length))

      case .media:
        let previousEnd =
          segments.last.map {
            $0.earliestPresentationTimeSeconds + $0.durationSeconds
          } ?? 0
        let range = MP4ByteRange(offset: offset, length: segment.data.count)
        let duration = max(segment.durationSeconds ?? 0.001, 0.001)
        segments.append(
          MP4MediaSegmentReference(
            range: range,
            durationSeconds: duration,
            earliestPresentationTimeSeconds: segment.earliestPresentationTimeSeconds
              ?? previousEnd
          ))
        try playlist?.append(
          InputDeviceHLSSegment(
            byteRange: InputDeviceHLSByteRange(offset: range.offset, length: range.length),
            duration: duration))
      }
    }
  }

  func finish() throws {
    try lock.withLock {
      if isFinished {
        return
      }
      isFinished = true
      try playlist?.finish()
    }
  }

  func markFailed(_ error: any Error) {
    lock.withLock {
      if storedFailure == nil { storedFailure = error }
    }
  }

  func validateForFinalization() throws {
    try lock.withLock {
      if let storedFailure { throw storedFailure }
      guard initialization != nil, !segments.isEmpty else {
        throw HLSByteRangeRecordingPackageError.incompleteTrack(mediaFileName)
      }
    }
  }

  func notePresentationStart(_ presentationTime: CMTime) {
    guard presentationTime.isNumeric, presentationTime.seconds.isFinite else { return }
    lock.withLock {
      if presentationStartSeconds == nil {
        presentationStartSeconds = presentationTime.seconds
      }
    }
  }

  func snapshot() -> MP4TrackSnapshot {
    lock.withLock {
      let writerStart = segments.first?.earliestPresentationTimeSeconds ?? 0
      let timelineOffset = (presentationStartSeconds ?? writerStart) - writerStart
      return MP4TrackSnapshot(
        mediaFileName: mediaFileName,
        initialization: initialization,
        segments: segments.map { segment in
          var adjusted = segment
          adjusted.earliestPresentationTimeSeconds += timelineOffset
          return adjusted
        },
        audioPresentationStartNanoseconds: audioPresentationStartNanoseconds
      )
    }
  }

  /// InputDevices tracks use their retained HLS playlist as the final byte-range source of truth.
  func playlistSnapshot() throws -> MP4TrackSnapshot {
    guard let playlistURL else {
      return snapshot()
    }
    let playlist = try InputDeviceHLSPlaylist.read(from: playlistURL)
    guard playlist.isVOD, !playlist.segments.isEmpty else {
      throw HLSByteRangeRecordingPackageError.incompleteTrack(mediaFileName)
    }
    var earliestPresentationTimeSeconds = 0.0
    let segments = playlist.segments.map { segment in
      defer { earliestPresentationTimeSeconds += segment.duration }
      return MP4MediaSegmentReference(
        range: MP4ByteRange(
          offset: segment.byteRange.offset,
          length: segment.byteRange.length),
        durationSeconds: segment.duration,
        earliestPresentationTimeSeconds: earliestPresentationTimeSeconds)
    }
    // Match snapshot(): without a noted presentation start, keep the writer's own timeline.
    let timelineOffset = lock.withLock {
      presentationStartSeconds ?? self.segments.first?.earliestPresentationTimeSeconds ?? 0
    }
    return MP4TrackSnapshot(
      mediaFileName: mediaFileName,
      initialization: MP4ByteRange(
        offset: playlist.initialization.offset,
        length: playlist.initialization.length),
      segments: segments.map { segment in
        var adjusted = segment
        adjusted.earliestPresentationTimeSeconds += timelineOffset
        return adjusted
      },
      audioPresentationStartNanoseconds: lock.withLock { self.audioPresentationStartNanoseconds })
  }

  func noteAudioPresentationStart(_ time: CMTime) {
    guard time.isNumeric else { return }
    lock.withLock {
      if audioPresentationStartNanoseconds == nil {
        audioPresentationStartNanoseconds =
          CMTimeConvertScale(
            time, timescale: 1_000_000_000, method: .roundHalfAwayFromZero
          ).value
      }
    }
  }

  private func append(_ data: Data) throws {
    let handle = try FileHandle(forWritingTo: mediaURL)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }
}

private enum MPEGDASHManifestWriter {
  private static let timescale: Int64 = 1_000_000_000

  static func write(
    configuration: HLSByteRangeRecordingPackageConfiguration,
    videos: [(RecordingCanvas, MP4TrackSnapshot)],
    audio: [(HLSByteRangeRecordingAudioTrack, MP4TrackSnapshot)]
  ) throws {
    let snapshots = videos.map { $0.1 } + audio.map { $0.1 }
    let presentationOrigin =
      snapshots.compactMap {
        $0.segments.first?.earliestPresentationTimeSeconds
      }.min() ?? 0
    let presentationDuration =
      snapshots.compactMap { snapshot in
        snapshot.segments.last.map {
          $0.earliestPresentationTimeSeconds + $0.durationSeconds - presentationOrigin
        }
      }.max().map { max($0, 0.001) } ?? 0.001

    var lines = [
      "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
      "<MPD xmlns=\"urn:mpeg:dash:schema:mpd:2011\" profiles=\"urn:mpeg:dash:profile:isoff-live:2011\" type=\"static\" minBufferTime=\"PT1S\" mediaPresentationDuration=\"\(duration(presentationDuration))\">",
      "  <Period id=\"recording\" start=\"PT0S\">",
    ]
    for (index, entry) in videos.enumerated() {
      let (canvas, snapshot) = entry
      lines += [
        "    <AdaptationSet id=\"\(index)\" mimeType=\"video/mp4\" segmentAlignment=\"true\" startWithSAP=\"1\">",
        "      <Label>\(canvas.rawValue.capitalized)</Label>",
        "      <ContentComponent id=\"1\" contentType=\"video\"/>",
        "      <ContentComponent id=\"2\" contentType=\"audio\"/>",
        "      <Representation id=\"\(canvas.rawValue)\" bandwidth=\"\(max(canvas == .portrait ? configuration.portraitBandwidth : configuration.landscapeBandwidth, 1))\" codecs=\"\(xml(configuration.videoCodecs)),\(xml(configuration.audioCodecs))\">",
      ]
      if let start = snapshot.audioPresentationStartNanoseconds {
        lines.append(
          "        <SupplementalProperty schemeIdUri=\"\(RecordingDASHTimeline.audioStartScheme)\" value=\"\(start)\"/>"
        )
      }
      appendSegmentList(
        snapshot: snapshot,
        presentationOrigin: presentationOrigin,
        indentation: "        ",
        to: &lines)
      lines += ["      </Representation>", "    </AdaptationSet>"]
    }

    for (index, entry) in audio.enumerated() {
      let (track, snapshot) = entry
      lines += [
        "    <AdaptationSet id=\"\(videos.count + index)\" contentType=\"audio\" mimeType=\"audio/mp4\" segmentAlignment=\"true\" startWithSAP=\"1\">",
        "      <Label>\(xml(track.displayName))</Label>",
        "      <Representation id=\"\(xml(track.id))\" bandwidth=\"128000\" codecs=\"\(xml(configuration.audioCodecs))\">",
      ]
      appendSegmentList(
        snapshot: snapshot,
        presentationOrigin: presentationOrigin,
        indentation: "        ",
        to: &lines
      )
      lines += [
        "      </Representation>",
        "    </AdaptationSet>",
      ]
    }

    lines += [
      "  </Period>",
      "</MPD>",
      "",
    ]
    try lines.joined(separator: "\n").write(
      to: configuration.directory.appendingPathComponent(RecordingPackage.manifestFileName),
      atomically: true,
      encoding: .utf8
    )
  }

  private static func appendSegmentList(
    snapshot: MP4TrackSnapshot,
    presentationOrigin: Double,
    indentation: String,
    to lines: inout [String]
  ) {
    let sourceURL = xml(uriPath(snapshot.mediaFileName))
    // SegmentTimeline uses the same media timeline as the fragments' tfdt values.
    // presentationTimeOffset maps the shared native origin to Period time zero while
    // preserving the relative start offset between independently written tracks.
    lines.append(
      "\(indentation)<SegmentList timescale=\"\(timescale)\" presentationTimeOffset=\"\(ticks(presentationOrigin))\">"
    )
    if let initialization = snapshot.initialization {
      lines.append(
        "\(indentation)  <Initialization sourceURL=\"\(sourceURL)\" range=\"\(initialization.dashRange)\"/>"
      )
    }
    lines.append("\(indentation)  <SegmentTimeline>")
    for segment in snapshot.segments {
      lines.append(
        "\(indentation)    <S t=\"\(ticks(segment.earliestPresentationTimeSeconds))\" d=\"\(max(ticks(segment.durationSeconds), 1))\"/>"
      )
    }
    lines.append("\(indentation)  </SegmentTimeline>")
    for segment in snapshot.segments {
      lines.append(
        "\(indentation)  <SegmentURL media=\"\(sourceURL)\" mediaRange=\"\(segment.range.dashRange)\"/>"
      )
    }
    lines.append("\(indentation)</SegmentList>")
  }

  private static func ticks(_ seconds: Double) -> Int64 {
    Int64((seconds * Double(timescale)).rounded())
  }

  private static func duration(_ seconds: Double) -> String {
    String(format: "PT%.6fS", seconds)
  }

  private static func uriPath(_ path: String) -> String {
    path.replacingOccurrences(of: "%", with: "%25")
  }

  private static func xml(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }
}

protocol AudioSideStreamWriting: Sendable {
  func append(_ sampleBuffer: CMSampleBuffer)
  func advanceSilence(to presentationTime: CMTime, ifIdleForNanoseconds idleNanoseconds: UInt64)
  func finish(
    at presentationTime: CMTime?,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void)
}

extension AudioSideStreamWriting {
  func advanceSilence(to presentationTime: CMTime, ifIdleForNanoseconds idleNanoseconds: UInt64) {}
}

extension PCMAudioSegmentedMP4Writer: AudioSideStreamWriting {}

struct AudioSideStreamWriterCallbacks: Sendable {
  let onFailure: @Sendable (any Error) -> Void
  let onSegment: @Sendable (SegmentedMP4Segment) -> Void
}

private final class InputDeviceSegmentedMP4WriterAdapter: AudioSideStreamWriting,
  Sendable
{
  private let writer: InputDeviceSegmentedMP4Writer

  init(
    formatDescription: CMAudioFormatDescription,
    targetSegmentDurationSeconds: Int,
    callbacks: AudioSideStreamWriterCallbacks
  ) throws {
    writer = try InputDeviceSegmentedMP4Writer(
      formatDescription: formatDescription,
      targetSegmentDurationSeconds: targetSegmentDurationSeconds,
      onFailure: callbacks.onFailure,
      onSegment: { segment in
        let kind: SegmentedMP4SegmentKind
        switch segment.kind {
        case .initialization:
          kind = .initialization
        case .media(let number):
          kind = .media(number: number)
        }
        callbacks.onSegment(
          SegmentedMP4Segment(
            kind: kind,
            data: segment.data,
            durationSeconds: segment.durationSeconds,
            earliestPresentationTimeSeconds: segment.earliestPresentationTimeSeconds))
      })
  }

  func append(_ sampleBuffer: CMSampleBuffer) {
    writer.append(sampleBuffer)
  }

  func advanceSilence(to presentationTime: CMTime, ifIdleForNanoseconds idleNanoseconds: UInt64) {
    writer.advanceSilence(to: presentationTime, ifIdleForNanoseconds: idleNanoseconds)
  }

  func finish(
    at presentationTime: CMTime?,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    writer.finish(at: presentationTime, completionHandler: completionHandler)
  }
}

// @unchecked Sendable: `writer`, `receivedSample`, `state`, `finishHandlers` and
// `liveSilenceTimer` are read and written only on the serial `queue` (the timer is also set in
// `init` and cancelled in `deinit`, when no other reference exists), and the other members are
// immutable `let`s whose types are themselves thread-safe.
final class AudioSideStreamRecorder: @unchecked Sendable {
  typealias WriterFactory =
    @Sendable (
      CMAudioFormatDescription, Int, AudioSideStreamWriterCallbacks
    ) throws -> any AudioSideStreamWriting

  // State and finish waiters belong to this queue. Failure callbacks never run
  // under a recorder lock, and may safely request a Session stop immediately.
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.AudioSideStreamRecorder")
  private let targetSegmentDurationSeconds: Int
  private let onInitializationSegment: @Sendable (Data) -> Void
  private let segmentPipeline: AudioSideStreamSegmentPipeline
  private let timelineNormalizer: RecordingTimelineNormalizer?
  private let timelineTrackID: String
  private let trackRecorder: HLSByteRangeTrackRecorder
  private let writerFactory: WriterFactory
  private var writer: (any AudioSideStreamWriting)?
  private var receivedSample = false
  private enum State { case accepting, finishingWriter, drainingSegments, finished }
  private var state = State.accepting
  private var finishHandlers: [@Sendable () -> Void] = []
  private var liveSilenceTimer: DispatchSourceTimer?

  /// How far behind the recording timeline live silence stays, so a device that
  /// resumes with ordinary capture latency is not trimmed.
  static let liveSilenceLag = CMTime(value: 2, timescale: 1)
  /// How long a track must go without captured PCM before live silence is written.
  static let liveSilenceIdleNanoseconds: UInt64 = 2_000_000_000
  static let liveSilenceInterval = DispatchTimeInterval.seconds(1)

  init(
    trackRecorder: HLSByteRangeTrackRecorder,
    targetSegmentDurationSeconds: Int,
    timelineNormalizer: RecordingTimelineNormalizer? = nil,
    timelineTrackID: String = "audio",
    failureHandler: @escaping @Sendable (any Error) -> Void,
    onInitializationSegment: @escaping @Sendable (Data) -> Void = { _ in },
    writerFactory: @escaping WriterFactory = { format, duration, callbacks in
      try InputDeviceSegmentedMP4WriterAdapter(
        formatDescription: format,
        targetSegmentDurationSeconds: duration,
        callbacks: callbacks)
    }
  ) throws {
    self.trackRecorder = trackRecorder
    self.targetSegmentDurationSeconds = targetSegmentDurationSeconds
    self.timelineNormalizer = timelineNormalizer
    self.timelineTrackID = timelineTrackID
    self.onInitializationSegment = onInitializationSegment
    self.writerFactory = writerFactory
    segmentPipeline = AudioSideStreamSegmentPipeline { error in
      trackRecorder.markFailed(error)
      failureHandler(error)
    }
    segmentPipeline.start { [weak self] segment in
      guard let self else { return }
      try self.trackRecorder.write(segment)
      if case .initialization = segment.kind {
        self.onInitializationSegment(segment.data)
      }
    }
    if timelineNormalizer != nil {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(
        deadline: .now() + Self.liveSilenceInterval, repeating: Self.liveSilenceInterval)
      timer.setEventHandler { [weak self] in self?.advanceLiveSilence() }
      liveSilenceTimer = timer
      timer.resume()
    }
  }

  deinit {
    liveSilenceTimer?.cancel()
  }

  /// Runs one live-silence step synchronously, as the periodic timer would.
  func advanceLiveSilenceNow() {
    queue.sync { advanceLiveSilence() }
  }

  /// Keeps a silent or disconnected input's track filled up to shortly behind the
  /// recording timeline, so stopping only has to write the last few seconds.
  /// Runs on `queue`.
  private func advanceLiveSilence() {
    guard state == .accepting, !segmentPipeline.hasFailed,
      let end = timelineNormalizer?.latestPresentationEndTime
    else { return }
    let target = CMTimeSubtract(end, Self.liveSilenceLag)
    guard target.isNumeric, CMTimeCompare(target, .zero) > 0 else { return }
    if writer == nil {
      guard !receivedSample else { return }
      do {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
        else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
        writer = try makeWriter(format: format.formatDescription)
        trackRecorder.notePresentationStart(.zero)
        hlsByteRangeRecordingLogger.notice(
          "No input samples received yet; writing recording-only 48 kHz stereo silence while waiting"
        )
      } catch {
        segmentPipeline.fail(error)
        return
      }
    }
    writer?.advanceSilence(to: target, ifIdleForNanoseconds: Self.liveSilenceIdleNanoseconds)
  }

  func append(_ sampleBuffer: CMSampleBuffer) {
    guard !segmentPipeline.hasFailed else { return }
    guard let timelineNormalizer else {
      appendNormalized(sampleBuffer)
      return
    }
    timelineNormalizer.submit(sampleBuffer, trackID: timelineTrackID) { [weak self] normalized in
      self?.appendNormalized(normalized)
    }
  }

  private func appendNormalized(_ sampleBuffer: CMSampleBuffer) {
    let sample = SendableAudioSideStreamSample(value: sampleBuffer)
    queue.async { [self] in
      guard state == .accepting, !segmentPipeline.hasFailed else { return }
      receivedSample = true
      trackRecorder.notePresentationStart(sample.value.presentationTimeStamp)
      do {
        if writer == nil {
          guard let format = sample.value.formatDescription else {
            throw InputDeviceSegmentedMP4WriterError.invalidConfiguration
          }
          writer = try makeWriter(format: format)
        }
        guard !segmentPipeline.hasFailed else { return }
        writer?.append(sample.value)
      } catch {
        segmentPipeline.fail(error)
      }
    }
  }

  private func makeWriter(format: CMAudioFormatDescription) throws -> any AudioSideStreamWriting {
    let pipeline = segmentPipeline
    return try writerFactory(
      format, targetSegmentDurationSeconds,
      AudioSideStreamWriterCallbacks(
        onFailure: { pipeline.fail($0) }, onSegment: { pipeline.yield($0) }))
  }

  func finish(
    at presentationTime: CMTime? = nil, completionHandler: @escaping @Sendable () -> Void = {}
  ) {
    queue.async { [self] in
      if state == .finished {
        completionHandler()
        return
      }
      finishHandlers.append(completionHandler)
      guard state == .accepting else { return }
      state = .finishingWriter
      liveSilenceTimer?.cancel()
      liveSilenceTimer = nil
      if writer == nil, !receivedSample, !segmentPipeline.hasFailed, let presentationTime,
        presentationTime.isNumeric, CMTimeCompare(presentationTime, .zero) > 0
      {
        do {
          guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)
          else { throw InputDeviceSegmentedMP4WriterError.invalidConfiguration }
          writer = try makeWriter(format: format.formatDescription)
          trackRecorder.notePresentationStart(.zero)
          hlsByteRangeRecordingLogger.notice(
            "No input samples received; synthesizing recording-only 48 kHz stereo silence")
        } catch {
          segmentPipeline.fail(error)
        }
      }
      guard let writer else {
        finishWriter(.success(()))
        return
      }
      writer.finish(at: presentationTime) { [self] result in
        queue.async { [self] in finishWriter(result) }
      }
    }
  }

  private func finishWriter(_ result: Result<Void, any Error>) {
    guard state == .finishingWriter else { return }
    if case .failure(let error) = result { segmentPipeline.fail(error) }
    state = .drainingSegments
    segmentPipeline.finish { [self] in
      queue.async { [self] in
        guard state == .drainingSegments else { return }
        do {
          try trackRecorder.finish()
        } catch {
          segmentPipeline.fail(error)
        }
        writer = nil
        state = .finished
        let handlers = finishHandlers
        finishHandlers.removeAll()
        for handler in handlers { handler() }
      }
    }
  }
}

// @unchecked Sendable: The `CMSampleBuffer` is never mutated after it is created and is handed once
// from the capture path to the recorder `queue`, where it is only read.
private struct SendableAudioSideStreamSample: @unchecked Sendable {
  let value: CMSampleBuffer
}

enum HLSByteRangeRecordingPackageError: Error, LocalizedError {
  case missingTrack(String)
  case incompleteTrack(String)
  /// Segments waited to be written for longer than the media writers may hold media.
  case segmentWritesFellBehind

  var errorDescription: String? {
    switch self {
    case .segmentWritesFellBehind:
      "Recording could not write audio segments as fast as they were produced."
    case .missingTrack(let identifier):
      "Recording package is missing track \(identifier)."
    case .incompleteTrack(let mediaFileName):
      "Recording track did not produce initialization and media segments: \(mediaFileName)"
    }
  }
}

// @unchecked Sendable: All mutable state (`write`, `isFinishing`, `storedFailure`,
// `failureReported`, `isFinished`, `pendingSeconds`) is read and written only inside `lock`; segment writes and
// failure reports run serially on `queue` and never while `lock` is held.
final class AudioSideStreamSegmentPipeline: @unchecked Sendable {
  typealias Write = @Sendable (SegmentedMP4Segment) throws -> Void

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.AudioSideStreamSegmentPipeline")
  private var write: Write?
  private var isFinishing = false
  private var storedFailure: (any Error)?
  private var failureReported = false
  private var isFinished = false
  /// The media duration of the segments queued or being written.
  private var pendingSeconds = 0.0
  private let failureHandler: @Sendable (any Error) -> Void

  init(failureHandler: @escaping @Sendable (any Error) -> Void) {
    self.failureHandler = failureHandler
  }

  var hasFailed: Bool { lock.withLock { storedFailure != nil } }

  func fail(_ error: any Error) {
    lock.withLock {
      guard storedFailure == nil, !isFinished else { return }
      storedFailure = error
      write = nil
      // Serialize notification with writes and finish barriers. A finish marker
      // already queued before this fault also reports it before its completion.
      queue.async { [self] in reportFailure(finishing: false) }
    }
  }

  private func reportFailure(finishing: Bool) {
    let error = lock.withLock { () -> (any Error)? in
      if finishing {
        isFinished = true
        write = nil
      }
      guard let storedFailure, !failureReported else { return nil }
      failureReported = true
      return storedFailure
    }
    guard let error else { return }
    let nsError = error as NSError
    hlsByteRangeRecordingLogger.error(
      "Audio side stream failed error=\(PublicErrorDiagnostic(error).description, privacy: .public) errorDomain=\(nsError.domain, privacy: .private) errorCode=\(nsError.code)"
    )
    failureHandler(error)
  }

  func start(write: @escaping Write) {
    lock.withLock {
      guard self.write == nil, !isFinishing, storedFailure == nil else { return }
      self.write = write
    }
  }

  func yield(_ segment: SegmentedMP4Segment) {
    let seconds = segment.durationSeconds ?? 0
    let exceeded = lock.withLock { () -> Bool in
      guard !isFinishing, storedFailure == nil else { return false }
      pendingSeconds += seconds
      guard pendingSeconds <= SegmentedMP4PendingMediaLimit.maximumDuration.seconds else {
        return true
      }
      queue.async { [self] in
        let operation = lock.withLock { storedFailure == nil ? write : nil }
        do {
          try operation?(segment)
        } catch {
          fail(error)
        }
        lock.withLock { pendingSeconds -= seconds }
      }
      return false
    }
    if exceeded { fail(HLSByteRangeRecordingPackageError.segmentWritesFellBehind) }
  }

  func drain(completionHandler: @escaping @Sendable () -> Void) {
    queue.async { [self] in
      reportFailure(finishing: false)
      completionHandler()
    }
  }

  func perform(_ operation: @escaping @Sendable () throws -> Void) throws {
    try queue.sync(execute: operation)
  }

  func finish(completionHandler: @escaping @Sendable () -> Void = {}) {
    lock.withLock {
      isFinishing = true
      queue.async { [self] in
        reportFailure(finishing: true)
        completionHandler()
      }
    }
  }
}
