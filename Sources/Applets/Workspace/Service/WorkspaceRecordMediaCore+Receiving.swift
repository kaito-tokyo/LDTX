// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import Foundation
import LDTXProgramRuntime
import Synchronization

extension WorkspaceRecordMediaCore {
  func receiveVideo(_ sampleBuffer: CMSampleBuffer, operationID: UUID) {
    if let activeService, !activeService.recordsLandscapeOutput {
      activeService.appendMainVideo(sampleBuffer)
      return
    }
    if boundary != nil {
      appendToBoundary(.video(sampleBuffer))
      return
    }
    guard isCutPending, Self.isSyncVideoSample(sampleBuffer),
      !earliestCutTime.isNumeric
        || CMTimeCompare(sampleBuffer.presentationTimeStamp, earliestCutTime) >= 0,
      let activeService
    else {
      self.activeService?.appendMainVideo(sampleBuffer)
      return
    }
    let boundary = Boundary(
      id: UUID(),
      operationID: operationID,
      previous: activeService,
      firstPresentationTime: sampleBuffer.presentationTimeStamp,
      latestPresentationTime: sampleBuffer.presentationTimeStamp,
      samples: [.video(sampleBuffer)],
      bufferedByteCount: pendingCutAudioByteCount + Self.byteCount(of: sampleBuffer),
      mainAudioFormatDescription: latestMainAudioFormatDescription,
      portraitAudioFormatDescription: latestPortraitAudioFormatDescription,
      landscapeFirstVideo: sampleBuffer,
      portraitFirstVideo: nil)
    self.boundary = boundary
    self.boundary?.samples.insert(contentsOf: pendingCutAudio, at: 0)
    pendingCutAudio = []
    pendingCutAudioByteCount = 0
    guard boundary.bufferedByteCount <= boundaryByteLimit else {
      failBoundaryForByteLimit()
      return
    }
    requestCommitIfReady(boundary.id)
  }

  func receivePortraitVideo(_ sampleBuffer: CMSampleBuffer, operationID: UUID) {
    if let activeService, !activeService.recordsPortraitOutput {
      activeService.appendPortraitVideo(sampleBuffer)
      return
    }
    if boundary != nil {
      appendToBoundary(.portraitVideo(sampleBuffer))
      return
    }
    guard isCutPending, Self.isSyncVideoSample(sampleBuffer),
      !earliestCutTime.isNumeric
        || CMTimeCompare(sampleBuffer.presentationTimeStamp, earliestCutTime) >= 0,
      let activeService
    else {
      self.activeService?.appendPortraitVideo(sampleBuffer)
      return
    }
    let boundary = Boundary(
      id: UUID(),
      operationID: operationID,
      previous: activeService,
      firstPresentationTime: sampleBuffer.presentationTimeStamp,
      latestPresentationTime: sampleBuffer.presentationTimeStamp,
      samples: [.portraitVideo(sampleBuffer)],
      bufferedByteCount: pendingCutAudioByteCount + Self.byteCount(of: sampleBuffer),
      mainAudioFormatDescription: latestMainAudioFormatDescription,
      portraitAudioFormatDescription: latestPortraitAudioFormatDescription,
      landscapeFirstVideo: nil,
      portraitFirstVideo: sampleBuffer)
    self.boundary = boundary
    self.boundary?.samples.insert(contentsOf: pendingCutAudio, at: 0)
    pendingCutAudio = []
    pendingCutAudioByteCount = 0
    guard boundary.bufferedByteCount <= boundaryByteLimit else {
      failBoundaryForByteLimit()
      return
    }
    requestCommitIfReady(boundary.id)
  }

  func receiveMainAudio(_ sampleBuffer: CMSampleBuffer) {
    if let formatDescription = sampleBuffer.formatDescription {
      latestMainAudioFormatDescription = formatDescription
      let changed = mainAudioFormatLock.withLock {
        let changed = !hasMainAudioFormat
        hasMainAudioFormat = true
        return changed
      }
      if changed {
        Task { @MainActor [audioFormatReadinessChanged] in audioFormatReadinessChanged() }
      }
    }
    if var audioBoundary = committedAudioBoundary,
      audioBoundary.replacement === activeService
    {
      deliverAudio(
        sampleBuffer, at: audioBoundary.landscapeStart,
        previous: audioBoundary.previous, replacement: audioBoundary.replacement
      ) { service, sample in
        service.appendMainAudioMix(sample)
      }
      audioBoundary.didReachLandscapeFence =
        audioBoundary.didReachLandscapeFence
        || Self.hasReachedFence(sampleBuffer, at: audioBoundary.landscapeStart)
      committedAudioBoundary = audioBoundary
      completeAudioFenceWaitersIfReady()
      return
    }
    if boundary != nil {
      appendToBoundary(.mainAudio(sampleBuffer))
    } else if isCutPending {
      appendPendingCutAudio(.mainAudio(sampleBuffer))
    } else {
      noteDeliveredAudio(sampleBuffer)
      activeService?.appendMainAudioMix(sampleBuffer)
    }
  }

  func receivePortraitAudio(_ sampleBuffer: CMSampleBuffer) {
    if let formatDescription = sampleBuffer.formatDescription {
      latestPortraitAudioFormatDescription = formatDescription
      let changed = portraitAudioFormatLock.withLock {
        let changed = !hasPortraitAudioFormat
        hasPortraitAudioFormat = true
        return changed
      }
      if changed {
        Task { @MainActor [audioFormatReadinessChanged] in audioFormatReadinessChanged() }
      }
    }
    if var audioBoundary = committedAudioBoundary,
      audioBoundary.replacement === activeService
    {
      deliverAudio(
        sampleBuffer, at: audioBoundary.portraitStart,
        previous: audioBoundary.previous, replacement: audioBoundary.replacement
      ) { service, sample in
        service.appendPortraitAudioMix(sample)
      }
      audioBoundary.didReachPortraitFence =
        audioBoundary.didReachPortraitFence
        || Self.hasReachedFence(sampleBuffer, at: audioBoundary.portraitStart)
      committedAudioBoundary = audioBoundary
      completeAudioFenceWaitersIfReady()
      return
    }
    if boundary != nil {
      appendToBoundary(.portraitAudio(sampleBuffer))
    } else if isCutPending {
      appendPendingCutAudio(.portraitAudio(sampleBuffer))
    } else {
      noteDeliveredAudio(sampleBuffer)
      activeService?.appendPortraitAudioMix(sampleBuffer)
    }
  }

  func receiveInputAudio(
    _ sampleBuffer: CMSampleBuffer,
    trackID: String,
    callback: InputAudioCallback? = nil
  ) {
    if var audioBoundary = committedAudioBoundary,
      audioBoundary.replacement === activeService
    {
      deliverAudio(
        sampleBuffer, at: audioBoundary.inputStart,
        previous: audioBoundary.previous, replacement: audioBoundary.replacement
      ) { service, sample in
        service.appendInputAudio(sample, trackID: trackID)
      }
      if Self.hasReachedFence(sampleBuffer, at: audioBoundary.inputStart) {
        audioBoundary.didReachInputFences.insert(trackID)
      }
      committedAudioBoundary = audioBoundary
      completeAudioFenceWaitersIfReady()
      return
    }
    if let callback {
      let callbackServiceID = ObjectIdentifier(callback.service)
      if let fence = inputCallbackLock.withLock({ inputCutFences[callbackServiceID] }),
        sampleBuffer.presentationTimeStamp.isNumeric, fence.isNumeric,
        CMTimeCompare(sampleBuffer.presentationTimeStamp, fence) < 0
      {
        if let activeService {
          deliverAudio(
            sampleBuffer, at: fence, previous: callback.service,
            replacement: activeService
          ) { service, sample in
            service.appendInputAudio(sample, trackID: trackID)
          }
        }
        return
      }
    }
    if boundary != nil {
      appendToBoundary(.inputAudio(sampleBuffer, trackID: trackID))
    } else if isCutPending {
      appendPendingCutAudio(.inputAudio(sampleBuffer, trackID: trackID))
    } else {
      noteDeliveredAudio(sampleBuffer)
      activeService?.appendInputAudio(sampleBuffer, trackID: trackID)
    }
  }

  private func appendToBoundary(_ sample: Sample) {
    guard var boundary else { return }
    switch sample {
    case .video where !boundary.previous.recordsLandscapeOutput,
      .portraitVideo where !boundary.previous.recordsPortraitOutput:
      return
    default:
      break
    }
    let presentationTime = presentationTime(of: sample)
    boundary.samples.append(sample)
    let sampleByteCount = Self.byteCount(of: sampleBuffer(of: sample))
    let (bufferedByteCount, didOverflow) = boundary.bufferedByteCount.addingReportingOverflow(
      sampleByteCount)
    boundary.bufferedByteCount = didOverflow ? Int.max : bufferedByteCount
    if case .mainAudio(let buffer) = sample, let format = buffer.formatDescription {
      boundary.mainAudioFormatDescription = format
    }
    if case .portraitAudio(let buffer) = sample, let format = buffer.formatDescription {
      boundary.portraitAudioFormatDescription = format
    }
    var acceptedFirstCanvasVideo = false
    if case .video(let buffer) = sample, boundary.landscapeFirstVideo == nil,
      Self.isSyncVideoSample(buffer),
      !earliestCutTime.isNumeric
        || CMTimeCompare(buffer.presentationTimeStamp, earliestCutTime) >= 0
    {
      boundary.landscapeFirstVideo = buffer
      acceptedFirstCanvasVideo = true
    }
    if case .portraitVideo(let buffer) = sample, boundary.portraitFirstVideo == nil,
      Self.isSyncVideoSample(buffer),
      !earliestCutTime.isNumeric
        || CMTimeCompare(buffer.presentationTimeStamp, earliestCutTime) >= 0
    {
      boundary.portraitFirstVideo = buffer
      acceptedFirstCanvasVideo = true
    }
    if acceptedFirstCanvasVideo, presentationTime.isNumeric,
      !boundary.firstPresentationTime.isNumeric
        || CMTimeCompare(presentationTime, boundary.firstPresentationTime) < 0
    {
      boundary.firstPresentationTime = presentationTime
    }
    if presentationTime.isNumeric,
      !boundary.latestPresentationTime.isNumeric
        || CMTimeCompare(presentationTime, boundary.latestPresentationTime) > 0
    {
      boundary.latestPresentationTime = presentationTime
    }
    self.boundary = boundary
    requestCommitIfReady(boundary.id)
    guard boundary.bufferedByteCount <= boundaryByteLimit else {
      failBoundaryForByteLimit()
      return
    }
    guard boundary.firstPresentationTime.isNumeric, boundary.latestPresentationTime.isNumeric,
      CMTimeCompare(
        CMTimeSubtract(boundary.latestPresentationTime, boundary.firstPresentationTime),
        CMTime(seconds: 60, preferredTimescale: 600)) > 0
    else { return }
    rollbackBoundary()
    Task { @MainActor [eventHandler] in
      eventHandler(
        "Cut failed; recording continues: Cut commit exceeded the 60-second boundary buffer limit")
    }
  }

  private func appendPendingCutAudio(_ sample: Sample) {
    pendingCutAudio.append(sample)
    let byteCount = Self.byteCount(of: sampleBuffer(of: sample))
    let (total, overflow) = pendingCutAudioByteCount.addingReportingOverflow(byteCount)
    pendingCutAudioByteCount = overflow ? Int.max : total
    guard pendingCutAudioByteCount <= boundaryByteLimit else {
      rollbackBoundary()
      Task { @MainActor [eventHandler] in
        eventHandler("Cut failed; recording continues: Cut commit exceeded the boundary byte limit")
      }
      return
    }
  }

  private func requestCommitIfReady(_ boundaryID: UUID) {
    guard var boundary, boundary.id == boundaryID, !boundary.didRequestCommit else { return }
    if boundary.previous.recordsLandscapeOutput {
      guard boundary.landscapeFirstVideo != nil,
        boundary.mainAudioFormatDescription != nil
      else { return }
    }
    if boundary.previous.recordsPortraitOutput {
      guard boundary.portraitFirstVideo != nil,
        boundary.portraitAudioFormatDescription != nil
      else { return }
    }
    boundary.didRequestCommit = true
    self.boundary = boundary
    pendingCommitRequestID = boundaryID
  }

  private func failBoundaryForByteLimit() {
    rollbackBoundary()
    Task { @MainActor [eventHandler] in
      eventHandler("Cut failed; recording continues: Cut commit exceeded the boundary byte limit")
    }
  }

  func takePendingCommitRequest() -> UUID? {
    defer { pendingCommitRequestID = nil }
    return pendingCommitRequestID
  }

  func notifyPendingCommitRequestIfNeeded() {
    guard let boundaryID = takePendingCommitRequest() else { return }
    Task { @MainActor [commitRequest] in commitRequest(boundaryID) }
  }

  @discardableResult
  func submit(_ operation: @escaping @Sendable () -> Void) -> Bool {
    let now = clock.now
    let accepted = submissionLock.withLock { () -> Bool in
      guard submissionState.isOpen else { return false }
      let exceededCount = submissionState.pendingCount >= 10_000
      let exceededDuration =
        submissionState.oldestInstant.map {
          now - $0 >= .seconds(30)
        } ?? false
      if exceededCount || exceededDuration {
        submissionState.isOpen = false
        guard !submissionState.didReportOverflow else { return false }
        submissionState.didReportOverflow = true
        let generation = submissionState.generation
        let failureHandler = self.failureHandler
        Task { @MainActor [weak self] in
          guard let self,
            self.submissionLock.withLock({ self.submissionState.generation == generation })
          else { return }
          failureHandler(ProgramOutputMediaChannelError.backlogLimitExceeded)
        }
        return false
      }
      submissionState.append(at: now)
      return true
    }
    guard accepted else { return false }
    queue.async { [self] in
      operation()
      submissionLock.withLock { submissionState.complete() }
    }
    return true
  }

  func completeInputAudioCallback(_ callback: InputAudioCallback) {
    let id = ObjectIdentifier(callback.service)
    let handler: (@MainActor @Sendable () -> Void)? = inputCallbackLock.withLock {
      guard let count = inputCallbackCounts[id], count > 0 else { return nil }
      let remaining = count - 1
      if remaining > 0 {
        inputCallbackCounts[id] = remaining
        return nil
      }
      inputCallbackCounts[id] = nil
      inputCutFences[id] = nil
      return inputDrainHandlers.removeValue(forKey: id)
    }
    if let handler { Task { @MainActor in handler() } }
  }

  func completeAudioFenceWaitersIfReady() {
    guard let audioBoundary = committedAudioBoundary, audioBoundary.hasReachedAllFences,
      !audioBoundary.waiters.isEmpty
    else { return }
    committedAudioBoundary = nil
    for waiter in audioBoundary.waiters { waiter.finish(returning: true) }
  }

  func releaseAudioFenceWaiters(returning result: Bool) {
    guard let audioBoundary = committedAudioBoundary else { return }
    for waiter in audioBoundary.waiters { waiter.finish(returning: result) }
  }

  static func hasReachedFence(_ sampleBuffer: CMSampleBuffer, at boundary: CMTime?) -> Bool {
    guard let boundary, boundary.isNumeric else { return true }
    guard sampleBuffer.presentationTimeStamp.isNumeric else { return false }
    return CMTimeCompare(sampleBuffer.presentationTimeStamp, boundary) >= 0
  }

  func rollbackBoundary() {
    if let preparation = replacementPreparation {
      replacementPreparation = nil
      preparation.abandon()
      preparation.timeout?.cancel()
      clearAdmittedPreparation(preparation)
    }
    guard let boundary else {
      if let activeService {
        for sample in pendingCutAudio { deliver(sample, to: activeService) }
      }
      pendingCutAudio = []
      pendingCutAudioByteCount = 0
      isCutPending = false
      let cutStateChanged = self.cutStateChanged
      Task { @MainActor in cutStateChanged(false) }
      return
    }
    self.boundary = nil
    isCutPending = false
    pendingCommitRequestID = nil
    pendingCutAudio = []
    pendingCutAudioByteCount = 0
    let cutStateChanged = self.cutStateChanged
    Task { @MainActor in cutStateChanged(false) }
    if activeService === boundary.previous {
      for sample in boundary.samples { deliver(sample, to: boundary.previous) }
    }
  }

  func noteDeliveredAudio(_ sample: CMSampleBuffer) {
    let end = CMTimeAdd(sample.presentationTimeStamp, sample.duration)
    if end.isNumeric, !deliveredAudioEnd.isNumeric || CMTimeCompare(end, deliveredAudioEnd) > 0 {
      deliveredAudioEnd = end
    }
  }

  func deliver(_ sample: Sample, to service: any SessionRecordServicing) {
    switch sample {
    case .mainAudio(let buffer), .portraitAudio(let buffer), .inputAudio(let buffer, _):
      noteDeliveredAudio(buffer)
    default: break
    }
    switch sample {
    case .video(let buffer): service.appendMainVideo(buffer)
    case .portraitVideo(let buffer): service.appendPortraitVideo(buffer)
    case .mainAudio(let buffer): service.appendMainAudioMix(buffer)
    case .portraitAudio(let buffer): service.appendPortraitAudioMix(buffer)
    case .inputAudio(let buffer, let trackID):
      service.appendInputAudio(buffer, trackID: trackID)
    }
  }

  private func presentationTime(of sample: Sample) -> CMTime {
    sampleBuffer(of: sample).presentationTimeStamp
  }

  private func sampleBuffer(of sample: Sample) -> CMSampleBuffer {
    switch sample {
    case .video(let buffer), .portraitVideo(let buffer), .mainAudio(let buffer),
      .portraitAudio(let buffer), .inputAudio(let buffer, _):
      buffer
    }
  }

  private static func byteCount(of sampleBuffer: CMSampleBuffer) -> Int {
    let sampleSize = CMSampleBufferGetTotalSampleSize(sampleBuffer)
    let dataSize = sampleBuffer.dataBuffer.map(CMBlockBufferGetDataLength) ?? 0
    return max(sampleSize, dataSize)
  }

  private static func isSyncVideoSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
    guard CMSampleBufferDataIsReady(sampleBuffer) else { return false }
    let attachments =
      CMSampleBufferGetSampleAttachmentsArray(
        sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
    return attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
  }
}
