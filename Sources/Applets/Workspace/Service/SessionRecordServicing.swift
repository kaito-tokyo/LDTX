// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import CoreMedia
import Foundation
import LDTXProgramRuntime
import Synchronization

protocol SessionRecordServicing: AnyObject, Sendable {
  var packageDirectory: URL { get }
  var hasAcceptedFirstVideo: Bool { get }
  var recordsLandscapeOutput: Bool { get }
  var recordsPortraitOutput: Bool { get }
  @MainActor func start() throws
  func acceptFirstVideo(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription?
  ) throws
  func acceptFirstPortraitVideo(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription: CMAudioFormatDescription?
  ) throws
  func appendMainVideo(_ sampleBuffer: CMSampleBuffer)
  func appendMainAudioMix(_ sampleBuffer: CMSampleBuffer)
  func appendPortraitVideo(_ sampleBuffer: CMSampleBuffer)
  func appendPortraitAudioMix(_ sampleBuffer: CMSampleBuffer)
  func appendInputAudio(_ sampleBuffer: CMSampleBuffer, trackID: String)
  func sealInputAudio()
  @MainActor func stop(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void)
  @MainActor func finishAfterCut(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void)
  @MainActor func stopPreservingIncompletePackage(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void)
  @MainActor func abandonAfterMediaDrainTimeout()
  @MainActor func cancelBeforeFirstVideo(
    completionHandler: @escaping @MainActor @Sendable (SessionRecordFinalizationResult) -> Void)
  func recordingTimelineMilliseconds() -> UInt64?
}

extension SessionRecordServicing {
  var recordsLandscapeOutput: Bool { true }
  var recordsPortraitOutput: Bool { false }
  func acceptFirstPortraitVideo(
    _ sampleBuffer: CMSampleBuffer,
    mainAudioFormatDescription _: CMAudioFormatDescription?
  ) throws {
    appendPortraitVideo(sampleBuffer)
  }
  func appendPortraitVideo(_: CMSampleBuffer) {}
  func appendPortraitAudioMix(_: CMSampleBuffer) {}
}

extension SessionRecordService: SessionRecordServicing {}
