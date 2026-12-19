// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import LDTXAudioKit

/// One AAC encoder of an RTMPS output and the audio format it announces.
struct RTMPSAACEncoding {
  let encoder: AACAudioEncoder
  let format: YouTubeRTMPSAudioFormat

  /// Creates the encoder for the format of a track's first sample.
  init(firstSample sampleBuffer: CMSampleBuffer, bitRate: Int) throws {
    guard let format = sampleBuffer.formatDescription else {
      throw YouTubeOutputMediaSampleConverterError.missingFormatDescription
    }
    encoder = try AACAudioEncoder(inputFormatDescription: format, bitRate: bitRate)
    var audioFormat = try YouTubeOutputMediaSampleConverter.rtmpsAudioFormat(
      from: encoder.outputFormatDescription)
    audioFormat.bitRate = bitRate
    self.format = audioFormat
  }

  /// The RTMPS packets of `sampleBuffer`.
  func encode(_ sampleBuffer: CMSampleBuffer) throws -> [YouTubeRTMPSAudioSample] {
    try Self.packets(of: encoder.encode(sampleBuffer))
  }

  /// The packets of the audio the encoder still holds; every output sends them before it stops.
  func finish() throws -> [YouTubeRTMPSAudioSample] {
    try Self.packets(of: encoder.finish())
  }

  private static func packets(of samples: [CMSampleBuffer]) throws -> [YouTubeRTMPSAudioSample] {
    try samples.flatMap(YouTubeOutputMediaSampleConverter.rtmpsAudioSamples(from:))
  }
}

/// The publishing state of an RTMPS output: whether the connection publishes, whether the output
/// has finished, its first failure, and the callers waiting for it to publish.
struct RTMPSPublishingState {
  private(set) var isPublishing = false
  private(set) var isFinished = false
  private(set) var failure: (any Error)?
  private var waiters: [CheckedContinuation<Void, any Error>] = []

  var result: Result<Void, any Error> {
    if let failure { return .failure(failure) }
    return .success(())
  }

  var canAcceptMedia: Bool { !isFinished && failure == nil }

  /// Marks the output finished; false when it already was. Callers still waiting are told
  /// `stopped` unless the output publishes or has failed.
  mutating func finish(stopped: any Error) -> Bool {
    guard !isFinished else { return false }
    isFinished = true
    if !isPublishing, failure == nil { resumeWaiters(throwing: stopped) }
    return true
  }

  /// Marks the connection publishing; false when the output stopped accepting media meanwhile.
  mutating func publish() -> Bool {
    guard canAcceptMedia else { return false }
    isPublishing = true
    resumeWaiters()
    return true
  }

  /// Records the first failure; false for any later one.
  mutating func fail(_ error: any Error) -> Bool {
    guard failure == nil else { return false }
    failure = error
    resumeWaiters(throwing: error)
    return true
  }

  /// True when the output publishes; throws when it never will; false when the caller must wait.
  func checkPublishing(stopped: any Error) throws -> Bool {
    if isPublishing { return true }
    if let failure { throw failure }
    if isFinished { throw stopped }
    return false
  }

  mutating func addWaiter(_ waiter: CheckedContinuation<Void, any Error>) {
    waiters.append(waiter)
  }

  private mutating func resumeWaiters(throwing error: (any Error)? = nil) {
    let waiters = waiters
    self.waiters.removeAll()
    for waiter in waiters {
      if let error { waiter.resume(throwing: error) } else { waiter.resume() }
    }
  }
}
