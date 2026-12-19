// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import Foundation
import LDTXProgramRuntime
import Synchronization

extension WorkspaceRecordMediaCore {
  /// First-video preparation may block in a writer. It must never occupy the
  /// recording queue, which owns rollback and continues buffering both canvases.
  func enqueueCommit(
    boundaryID: UUID,
    operationID: UUID,
    replacement: any SessionRecordServicing,
    preparationTimeout: Duration = .seconds(10),
    completionHandler: @escaping @MainActor @Sendable (Result<CommitResult?, Error>) -> Void
  ) {
    let preparation = ReplacementPreparation(
      replacement: replacement, completion: completionHandler)
    let admitted = preparationLock.withLock {
      guard admittedPreparation == nil else { return false }
      admittedPreparation = preparation
      return true
    }
    guard admitted else {
      Task { @MainActor in completionHandler(.success(nil)) }
      return
    }
    // Start the deadline before entering the recording queue: it may already be
    // stalled in an active writer or in rollback delivery.
    let timeout = Task { [self] in
      do { try await Task.sleep(for: preparationTimeout) } catch { return }
      preparation.abandon()
      queue.async { [self] in
        if self.boundary?.id == boundaryID { rollbackBoundary() }
        clearAdmittedPreparation(preparation)
      }
    }
    queue.async { [self] in
      guard !preparation.isCancelled else {
        timeout.cancel()
        clearAdmittedPreparation(preparation)
        return
      }
      guard let boundary, boundary.id == boundaryID,
        boundary.operationID == operationID, activeService === boundary.previous,
        replacementPreparation == nil
      else {
        timeout.cancel()
        clearAdmittedPreparation(preparation)
        if preparation.claimCompletion() {
          Task { @MainActor in completionHandler(.success(nil)) }
        }
        return
      }
      replacementPreparation = preparation
      preparation.timeout = timeout
      // Each attempt owns an executor: a stalled previous attempt cannot hold up
      // a later cut. Its closure retains the abandoned writer until it returns.
      DispatchQueue(label: "tokyo.kaito.ldtx.record-replacement").async { [self] in
        let result = Result { try Self.prepareReplacement(boundary, preparation: preparation) }
        queue.async { [self] in
          guard replacementPreparation === preparation else { return }
          replacementPreparation = nil
          timeout.cancel()
          clearAdmittedPreparation(preparation)
          guard preparation.claimCompletion() else {
            rollbackBoundary()
            return
          }
          switch result {
          case .failure(let error):
            Task { @MainActor in completionHandler(.failure(error)) }
            rollbackBoundary()
          case .success:
            guard let currentBoundary = self.boundary,
              currentBoundary.id == boundaryID, activeService === boundary.previous
            else {
              Task { @MainActor in completionHandler(.success(nil)) }
              return
            }
            commitPreparedReplacement(currentBoundary, replacement: replacement) { result in
              // Ownership is settled before buffered delivery, which can itself
              // stall in the old writer. Finalization has its own bounded fence.
              Task { @MainActor in completionHandler(.success(result)) }
            }
          }
        }
      }
    }
  }

  func clearAdmittedPreparation(_ preparation: ReplacementPreparation) {
    preparationLock.withLock {
      if admittedPreparation === preparation { admittedPreparation = nil }
    }
  }

  private static func prepareReplacement(
    _ boundary: Boundary, preparation: ReplacementPreparation
  ) throws {
    let replacement = preparation.replacement
    var firstVideos: [(CMSampleBuffer, () throws -> Void)] = []
    if boundary.previous.recordsLandscapeOutput {
      guard let video = boundary.landscapeFirstVideo,
        let audioFormat = boundary.mainAudioFormatDescription
      else { throw WorkspaceRecordMediaCoreError.firstVideoMissing }
      firstVideos.append(
        (
          video,
          {
            try replacement.acceptFirstVideo(video, mainAudioFormatDescription: audioFormat)
          }
        ))
    }
    if boundary.previous.recordsPortraitOutput {
      guard let video = boundary.portraitFirstVideo,
        let audioFormat = boundary.portraitAudioFormatDescription
      else { throw WorkspaceRecordMediaCoreError.firstVideoMissing }
      firstVideos.append(
        (
          video,
          {
            try replacement.acceptFirstPortraitVideo(
              video, mainAudioFormatDescription: audioFormat)
          }
        ))
    }
    for (_, accept) in firstVideos.sorted(by: {
      CMTimeCompare($0.0.presentationTimeStamp, $1.0.presentationTimeStamp) < 0
    }) {
      guard !preparation.isCancelled else { return }
      try accept()
    }
  }

  private func commitPreparedReplacement(
    _ boundary: Boundary, replacement: any SessionRecordServicing,
    didCommit: (CommitResult) -> Void
  ) {
    committedAudioBoundary = CommittedAudioBoundary(
      previous: boundary.previous,
      replacement: replacement,
      landscapeStart: boundary.landscapeFirstVideo?.presentationTimeStamp,
      portraitStart: boundary.portraitFirstVideo?.presentationTimeStamp,
      inputStart: boundary.firstPresentationTime,
      inputTrackIDs: inputAudioTrackIDs,
      didReachLandscapeFence: !boundary.previous.recordsLandscapeOutput,
      didReachPortraitFence: !boundary.previous.recordsPortraitOutput)
    activeService = replacement
    inputCallbackLock.withLock {
      inputCallbackService = replacement
      inputCutFences[ObjectIdentifier(boundary.previous)] = boundary.firstPresentationTime
    }
    self.boundary = nil
    isCutPending = false
    didCommit(CommitResult(previous: boundary.previous, current: replacement))
    for sample in boundary.samples {
      switch sample {
      case .mainAudio(let buffer):
        deliverAudio(
          buffer, at: boundary.landscapeFirstVideo?.presentationTimeStamp,
          previous: boundary.previous, replacement: replacement
        ) { service, sample in
          service.appendMainAudioMix(sample)
        }
        if var audioBoundary = committedAudioBoundary {
          audioBoundary.didReachLandscapeFence =
            audioBoundary.didReachLandscapeFence
            || Self.hasReachedFence(buffer, at: audioBoundary.landscapeStart)
          committedAudioBoundary = audioBoundary
        }
      case .portraitAudio(let buffer):
        deliverAudio(
          buffer, at: boundary.portraitFirstVideo?.presentationTimeStamp,
          previous: boundary.previous, replacement: replacement
        ) { service, sample in
          service.appendPortraitAudioMix(sample)
        }
        if var audioBoundary = committedAudioBoundary {
          audioBoundary.didReachPortraitFence =
            audioBoundary.didReachPortraitFence
            || Self.hasReachedFence(buffer, at: audioBoundary.portraitStart)
          committedAudioBoundary = audioBoundary
        }
      case .inputAudio(let buffer, let trackID):
        deliverAudio(
          buffer, at: boundary.firstPresentationTime,
          previous: boundary.previous, replacement: replacement
        ) { service, sample in
          service.appendInputAudio(sample, trackID: trackID)
        }
        if var audioBoundary = committedAudioBoundary,
          Self.hasReachedFence(buffer, at: audioBoundary.inputStart)
        {
          audioBoundary.didReachInputFences.insert(trackID)
          committedAudioBoundary = audioBoundary
        }
      case .video(let buffer) where buffer === boundary.landscapeFirstVideo:
        continue
      case .portraitVideo(let buffer) where buffer === boundary.portraitFirstVideo:
        continue
      default:
        deliver(
          sample,
          to: Self.precedesCanvasStart(sample, boundary: boundary)
            ? boundary.previous : replacement)
      }
    }
    completeAudioFenceWaitersIfReady()
  }

  /// PCM buffers can straddle a video boundary. Split by audio sample index so
  /// neither package loses the portion on its side of the cut.
  func deliverAudio(
    _ buffer: CMSampleBuffer, at boundary: CMTime?,
    previous: any SessionRecordServicing, replacement: any SessionRecordServicing,
    append: (any SessionRecordServicing, CMSampleBuffer) -> Void
  ) {
    noteDeliveredAudio(buffer)
    guard let boundary, boundary.isNumeric, buffer.presentationTimeStamp.isNumeric,
      let format = buffer.formatDescription,
      let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
      asbd.mSampleRate > 0, asbd.mSampleRate <= Double(Int32.max)
    else {
      append(replacement, buffer)
      return
    }
    let frames = CMTimeConvertScale(
      CMTimeSubtract(boundary, buffer.presentationTimeStamp),
      timescale: Int32(asbd.mSampleRate), method: .roundTowardPositiveInfinity
    ).value
    let count = CMSampleBufferGetNumSamples(buffer)
    if frames <= 0 {
      append(replacement, buffer)
      return
    }
    if frames >= count {
      append(previous, buffer)
      return
    }
    // Our PCM producers intentionally omit per-sample sizes. CoreMedia's range
    // copy requires them, so supply a sized view over the same immutable data.
    var sized: CMSampleBuffer?
    var timing = CMSampleTimingInfo()
    let timingStatus = CMSampleBufferGetSampleTimingInfo(buffer, at: 0, timingInfoOut: &timing)
    var frameBytes = Int(asbd.mBytesPerFrame)
    let viewStatus =
      timingStatus == noErr
      ? CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: buffer.dataBuffer,
        formatDescription: format, sampleCount: count,
        sampleTimingEntryCount: 1, sampleTimingArray: &timing,
        sampleSizeEntryCount: 1, sampleSizeArray: &frameBytes, sampleBufferOut: &sized)
      : timingStatus
    var prefix: CMSampleBuffer?
    var suffix: CMSampleBuffer?
    let firstStatus =
      sized.map {
        CMSampleBufferCopySampleBufferForRange(
          allocator: kCFAllocatorDefault,
          sampleBuffer: $0, sampleRange: CFRange(location: 0, length: Int(frames)),
          sampleBufferOut: &prefix)
      } ?? viewStatus
    let secondStatus =
      sized.map {
        CMSampleBufferCopySampleBufferForRange(
          allocator: kCFAllocatorDefault,
          sampleBuffer: $0,
          sampleRange: CFRange(location: Int(frames), length: count - Int(frames)),
          sampleBufferOut: &suffix)
      } ?? viewStatus
    guard firstStatus == noErr, secondStatus == noErr, let prefix, let suffix else {
      let error = NSError(
        domain: NSOSStatusErrorDomain,
        code: Int(firstStatus != noErr ? firstStatus : secondStatus))
      Task { @MainActor [failureHandler] in failureHandler(error) }
      return
    }
    append(previous, prefix)
    append(replacement, suffix)
  }

  private static func precedesCanvasStart(_ sample: Sample, boundary: Boundary) -> Bool {
    switch sample {
    case .video(let buffer), .mainAudio(let buffer):
      return precedes(buffer, boundary.landscapeFirstVideo)
    case .portraitVideo(let buffer), .portraitAudio(let buffer):
      return precedes(buffer, boundary.portraitFirstVideo)
    case .inputAudio(let buffer, _):
      return precedes(buffer, boundary.firstPresentationTime)
    }
  }

  private static func precedes(
    _ sampleBuffer: CMSampleBuffer,
    _ firstVideo: CMSampleBuffer?
  ) -> Bool {
    guard let firstVideo else { return false }
    let presentationTime = sampleBuffer.presentationTimeStamp
    let firstPresentationTime = firstVideo.presentationTimeStamp
    return presentationTime.isNumeric && firstPresentationTime.isNumeric
      && CMTimeCompare(presentationTime, firstPresentationTime) < 0
  }

  private static func precedes(_ sampleBuffer: CMSampleBuffer, _ presentationTime: CMTime) -> Bool {
    let samplePresentationTime = sampleBuffer.presentationTimeStamp
    return samplePresentationTime.isNumeric && presentationTime.isNumeric
      && CMTimeCompare(samplePresentationTime, presentationTime) < 0
  }
}
