// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import Darwin
public import Foundation
import OSLog
import WebKit

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "WebWidgetAudio")

/// A run of a web widget audio stream: interleaved stereo samples at the stream's own rate.
public struct WebWidgetAudioChunk: Sendable, Equatable {
  /// The stream's name, chosen by the page. Unique among the streams of one host.
  public var stream: String
  public var sampleRate: Double
  /// The index of the first frame on the stream's own sample clock. Frames of a stream are
  /// contiguous until a chunk is marked discontinuous.
  public var firstFrame: Int64
  /// Interleaved left and right samples, finite and clamped to ±4.
  public var samples: [Float]
  /// The estimated host time of the first frame, in nanoseconds of `CLOCK_UPTIME_RAW` (the
  /// timebase of `mach_absolute_time`).
  public var hostTime: UInt64
  /// Whether this chunk starts a new run: its frames do not follow the previous chunk, the
  /// stream's clock was re-estimated, or its host time jumps from where the previous chunk ended.
  public var isDiscontinuous: Bool

  public var frameCount: Int { samples.count / 2 }

  public init(
    stream: String, sampleRate: Double, firstFrame: Int64, samples: [Float], hostTime: UInt64,
    isDiscontinuous: Bool
  ) {
    self.stream = stream
    self.sampleRate = sampleRate
    self.firstFrame = firstFrame
    self.samples = samples
    self.hostTime = hostTime
    self.isDiscontinuous = isDiscontinuous
  }
}

/// What a web widget host reports about the audio its page plays.
public enum WebWidgetAudioEvent: Sendable, Equatable {
  case chunk(WebWidgetAudioChunk)
  /// The stream was closed, went silent for too long, or its page went away.
  case ended(stream: String)
}

/// A message from `audio-capture.js`, checked for shape on the main actor before decoding.
enum WebWidgetAudioMessage: Sendable, Equatable {
  case chunk(stream: String, firstFrame: Int64, sampleRate: Double, samples: String)
  case ended(stream: String)
  case failed(stream: String, reason: String)

  static let maximumStreamNameLength = 64
  static let sampleRates: ClosedRange<Double> = 8000...192_000
  static let maximumFramesPerChunk = 4096
  /// Base64 of a full chunk: four bytes per sample, two samples per frame.
  static let maximumEncodedLength = (maximumFramesPerChunk * 8 + 2) / 3 * 4

  init?(_ body: Any) {
    guard let body = body as? [String: Any], let stream = body["stream"] as? String,
      !stream.isEmpty, stream.utf8.count <= Self.maximumStreamNameLength
    else { return nil }
    if body["ended"] as? Bool == true {
      self = .ended(stream: stream)
      return
    }
    if let reason = body["failed"] as? String {
      self = .failed(stream: stream, reason: String(reason.prefix(32)))
      return
    }
    guard let first = body["first"] as? Double, first.isFinite, first >= 0,
      first < 0x1p53, first == first.rounded(),
      let rate = body["rate"] as? Double, Self.sampleRates.contains(rate),
      let samples = body["samples"] as? String, !samples.isEmpty,
      samples.utf8.count <= Self.maximumEncodedLength
    else { return nil }
    self = .chunk(stream: stream, firstFrame: Int64(first), sampleRate: rate, samples: samples)
  }

  /// Decodes base64 Float32 samples into whole stereo frames, replacing non-finite values with
  /// silence and clamping the rest to ±4. Returns nil for anything that is not whole frames.
  static func decode(_ encoded: String) -> [Float]? {
    guard let data = Data(base64Encoded: encoded), !data.isEmpty,
      data.count % (2 * MemoryLayout<Float>.size) == 0,
      data.count / (2 * MemoryLayout<Float>.size) <= maximumFramesPerChunk
    else { return nil }
    return data.withUnsafeBytes { raw in
      raw.bindMemory(to: Float.self).map { $0.isFinite ? min(max($0, -4), 4) : 0 }
    }
  }
}

/// Estimates when each chunk of a stream was rendered, on the host clock, from the stream's own
/// frame numbers and the host times its chunks arrived.
///
/// Arrival times jitter by tens of milliseconds, so they are not used directly. A least-squares
/// line through the last `window` of arrivals against frame numbers gives the stream clock's rate
/// against the host clock, and the line is moved down to the earliest arrival, which had the
/// least delay. The estimate starts again when frames are not contiguous, when a chunk arrives
/// earlier than the line allows, or when chunks keep arriving late for a second, which is what a
/// stalled or throttled stream looks like.
///
/// The line moves a little with every arrival, by up to a few tenths of a millisecond. The audio
/// engine treats a contiguous input whose host times move against its frames as clock drift and
/// repeats or drops a frame for every frame of it, which is an audible click. So each chunk
/// follows the previous one of its run by its nominal duration, and the times move toward the
/// line only when the line strays beyond `tolerance` from them.
///
/// During the first `settling` of a run the line still finds the least delayed arrivals, and a
/// late first chunk leaves the times a few milliseconds behind it. Followed as drift, that is a
/// click every few hundredths of a second for several seconds, so the times jump to the line at
/// once instead and the chunk is marked discontinuous: the engine starts a new run there, with
/// one splice. After settling, the times move by at most `maximumSlew` of each chunk's duration,
/// which follows real drift between the stream's clock and the host clock.
struct WebWidgetAudioClock {
  let sampleRate: Double
  /// How much arrival history the line is fitted to, in frames.
  let windowFrames: Int64
  /// The furthest the rate may stray from nominal, as a fraction.
  var maximumRateError = 200e-6
  /// How far before the line a chunk may arrive, and after it chunks may keep arriving, in
  /// nanoseconds, before the estimate starts again.
  var reanchorThreshold: Double = 50_000_000
  /// How far above the earliest arrival, in nanoseconds, an arrival still counts as undelayed
  /// for fitting the rate.
  var envelopeBand: Double = 5_000_000
  /// How long after a run starts its times may move toward the line without a slew limit, in
  /// frames.
  let settlingFrames: Int64
  /// How far the line may stray from the contiguous times, in nanoseconds, before they follow it.
  var tolerance: Double = 2_000_000
  /// How fast contiguous times may move toward the line, as a fraction of elapsed time.
  var maximumSlew = 500e-6

  private var points: [(frame: Int64, arrival: UInt64)] = []
  private var start = 0
  private var nextFrame: Int64?
  private var lateFrames: Int64 = 0
  /// The host time of `nextFrame` in the current run, in nanoseconds, and how many frames the
  /// run has placed.
  private var nextTime: Double = 0
  private var runFrames: Int64 = 0

  init(sampleRate: Double, window: Double = 10, settling: Double = 2) {
    self.sampleRate = sampleRate
    windowFrames = Int64(sampleRate * window)
    settlingFrames = Int64(sampleRate * settling)
  }

  /// Returns the host time of the chunk's first frame and whether the chunk starts a new run.
  mutating func place(firstFrame: Int64, frameCount: Int, arrival: UInt64)
    -> (hostTime: UInt64, isDiscontinuous: Bool)
  {
    let end = firstFrame + Int64(frameCount)
    var isDiscontinuous = nextFrame != firstFrame
    if !isDiscontinuous, let line = fit() {
      let residual = Double(Int64(bitPattern: arrival &- line.origin.arrival)) - line.at(end)
      lateFrames = residual > reanchorThreshold ? lateFrames + Int64(frameCount) : 0
      if residual < -reanchorThreshold || lateFrames >= Int64(sampleRate) {
        isDiscontinuous = true
      }
    }
    if isDiscontinuous {
      points.removeAll(keepingCapacity: true)
      start = 0
      lateFrames = 0
      runFrames = 0
    }
    nextFrame = end
    points.append((end, arrival))
    while points[start].frame < end - windowFrames { start += 1 }
    if start > 256 {
      points.removeFirst(start)
      start = 0
    }
    let line = fit()!
    let target = Double(line.origin.arrival) + line.at(firstFrame)
    let nominal = Double(frameCount) * 1e9 / sampleRate
    var time = target
    if runFrames > 0 {
      time = nextTime
      let error = target - time
      if runFrames < settlingFrames {
        if abs(error) > tolerance {
          time = target
          isDiscontinuous = true
        }
      } else {
        let excess =
          error > tolerance ? error - tolerance : error < -tolerance ? error + tolerance : 0
        let limit = nominal * maximumSlew
        time += min(max(excess, -limit), limit)
      }
    }
    nextTime = time + nominal
    runFrames += Int64(frameCount)
    return (UInt64(max(0, time.rounded())), isDiscontinuous)
  }

  /// The line through the current points, relative to the oldest one, already moved to the
  /// earliest arrival.
  private func fit() -> Line? {
    guard start < points.count else { return nil }
    let origin = points[start]
    let nominal = 1e9 / sampleRate
    let xs = points[start...].map { Double($0.frame - origin.frame) }
    let ys = points[start...].map { Double(Int64(bitPattern: $0.arrival &- origin.arrival)) }
    // Delayed arrivals pull a plain fit toward them, so the line is fitted again through only
    // the arrivals near the lowest one.
    var (slope, intercept) = fitLine(xs, ys, nominal: nominal)
    var residuals = zip(xs, ys).map { $1 - (intercept + slope * $0) }
    let lowest = residuals.min() ?? 0
    let near = residuals.indices.filter { residuals[$0] <= lowest + envelopeBand }
    (slope, intercept) = fitLine(near.map { xs[$0] }, near.map { ys[$0] }, nominal: nominal)
    residuals = zip(xs, ys).map { $1 - (intercept + slope * $0) }
    intercept += residuals.min() ?? 0
    return Line(origin: origin, slope: slope, intercept: intercept)
  }

  /// A least-squares line with its slope kept within `maximumRateError` of `nominal`.
  private func fitLine(_ xs: [Double], _ ys: [Double], nominal: Double) -> (Double, Double) {
    let meanX = xs.reduce(0, +) / Double(xs.count)
    let meanY = ys.reduce(0, +) / Double(ys.count)
    var sxx = 0.0
    var sxy = 0.0
    for (x, y) in zip(xs, ys) {
      sxx += (x - meanX) * (x - meanX)
      sxy += (x - meanX) * (y - meanY)
    }
    var slope = nominal
    if sxx > 0 {
      slope = min(
        max(sxy / sxx, nominal * (1 - maximumRateError)), nominal * (1 + maximumRateError))
    }
    return (slope, meanY - slope * meanX)
  }

  private struct Line {
    var origin: (frame: Int64, arrival: UInt64)
    var slope: Double
    var intercept: Double

    /// Nanoseconds after the origin's arrival at which `frame` arrives on this line.
    func at(_ frame: Int64) -> Double { intercept + slope * Double(frame - origin.frame) }
  }
}

/// Receives the audio streams of a host's page, validates them, places them on the host clock
/// and hands them to `output` on one serial queue, in the order they arrived.
///
/// The page is untrusted: messages that are malformed, too large, faster than real time or from
/// more than `maximumStreams` streams are dropped.
@MainActor
final class WebWidgetAudioCapture: NSObject, WKScriptMessageHandler {
  nonisolated static let maximumStreams = 8
  /// How much faster than real time a stream may send, over about a second, before chunks drop.
  nonisolated static let realTimeAllowance = 1.1
  /// A stream that sends nothing for this long has ended.
  nonisolated static let staleInterval: UInt64 = 5_000_000_000

  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.web-widget-audio")
  private let streams: StreamTable

  init(output: @escaping @Sendable (WebWidgetAudioEvent) -> Void) {
    streams = StreamTable(output: output)
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    let arrival = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    guard let parsed = WebWidgetAudioMessage(message.body) else {
      logger.debug("Web widget audio message refused")
      return
    }
    let streams = streams
    queue.async { streams.receive(parsed, arrival: arrival) }
  }

  /// Ends every stream, as when the page goes away.
  func endAll() {
    let streams = streams
    queue.async { streams.endAll() }
  }

  /// Runs on `queue` only.
  final class StreamTable: @unchecked Sendable {
    private struct Stream {
      var sampleRate: Double
      var clock: WebWidgetAudioClock
      var budget: Double
      var lastArrival: UInt64
      var dropped = 0
    }

    private let output: @Sendable (WebWidgetAudioEvent) -> Void
    private var streams: [String: Stream] = [:]

    init(output: @escaping @Sendable (WebWidgetAudioEvent) -> Void) {
      self.output = output
    }

    func receive(_ message: WebWidgetAudioMessage, arrival: UInt64) {
      endStale(now: arrival)
      switch message {
      case .ended(let name):
        if streams.removeValue(forKey: name) != nil { output(.ended(stream: name)) }
      case .failed(let name, let reason):
        logger.info("Web widget audio stream could not start: \(reason, privacy: .public)")
        if streams.removeValue(forKey: name) != nil { output(.ended(stream: name)) }
      case .chunk(let name, let firstFrame, let sampleRate, let encoded):
        guard let samples = WebWidgetAudioMessage.decode(encoded) else {
          logger.debug("Web widget audio chunk refused: malformed samples")
          return
        }
        receive(
          name: name, firstFrame: firstFrame, sampleRate: sampleRate, samples: samples,
          arrival: arrival)
      }
    }

    private func receive(
      name: String, firstFrame: Int64, sampleRate: Double, samples: [Float], arrival: UInt64
    ) {
      let frames = samples.count / 2
      var stream: Stream
      if let existing = streams[name], existing.sampleRate == sampleRate {
        stream = existing
      } else {
        if streams[name] != nil {
          streams[name] = nil
          output(.ended(stream: name))
        }
        guard streams.count < WebWidgetAudioCapture.maximumStreams else {
          logger.debug("Web widget audio stream refused: too many streams")
          return
        }
        stream = Stream(
          sampleRate: sampleRate, clock: WebWidgetAudioClock(sampleRate: sampleRate),
          budget: sampleRate * WebWidgetAudioCapture.realTimeAllowance, lastArrival: arrival)
      }
      // A token bucket holding about a second of frames, refilled slightly faster than real time.
      let allowance = sampleRate * WebWidgetAudioCapture.realTimeAllowance
      let elapsed = Double(arrival &- stream.lastArrival) / 1e9
      stream.budget = min(allowance, stream.budget + elapsed * allowance)
      stream.lastArrival = arrival
      guard stream.budget >= Double(frames) else {
        stream.dropped += 1
        if stream.dropped == 1 || stream.dropped % 100 == 0 {
          logger.info(
            "Web widget audio dropped \(stream.dropped) chunks sent faster than real time")
        }
        streams[name] = stream
        return
      }
      stream.budget -= Double(frames)
      let placed = stream.clock.place(firstFrame: firstFrame, frameCount: frames, arrival: arrival)
      streams[name] = stream
      output(
        .chunk(
          WebWidgetAudioChunk(
            stream: name, sampleRate: sampleRate, firstFrame: firstFrame, samples: samples,
            hostTime: placed.hostTime, isDiscontinuous: placed.isDiscontinuous)))
    }

    func endAll() {
      let names = streams.keys.sorted()
      streams.removeAll()
      for name in names { output(.ended(stream: name)) }
    }

    private func endStale(now: UInt64) {
      for (name, stream) in streams
      where now &- stream.lastArrival > WebWidgetAudioCapture.staleInterval {
        streams[name] = nil
        output(.ended(stream: name))
      }
    }
  }
}
