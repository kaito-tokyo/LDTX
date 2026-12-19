// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Darwin
import Foundation
import LDTXCapture

/// A manually driven camera source for deterministic media-pipeline tests.
///
/// This source owns no timer. Tests decide exactly when each sample arrives and may choose presentation timestamps that
/// differ from the delivery order.
// @unchecked Sendable: Every mutable property is read and written only inside `lock`; handlers and
// scheduled `CMSampleBuffer`s are copied out and invoked outside the lock, and this class never
// mutates the buffers.
public final class ManualCameraCaptureService: CameraCaptureStreaming, @unchecked Sendable {
  public struct Request: Equatable, Sendable {
    public var cameraID: String
    public var targetWidth: Int
    public var targetHeight: Int
    public var frameRate: Int

    public init(
      cameraID: String,
      targetWidth: Int,
      targetHeight: Int,
      frameRate: Int
    ) {
      self.cameraID = cameraID
      self.targetWidth = targetWidth
      self.targetHeight = targetHeight
      self.frameRate = frameRate
    }
  }

  private let lock = NSLock()
  private var sampleHandler: (@Sendable (CMSampleBuffer, CameraCaptureSampleKind) -> Void)?
  private var failureHandler: (@Sendable (CaptureSessionRuntimeFailure) -> Void)?
  private var activeRequest: Request?
  private var captureStartCount = 0
  private var currentTimeNanoseconds: UInt64 = 0
  private var nextEventSequence: UInt64 = 0
  private var scheduledEvents: [ScheduledEvent] = []

  public init() {}

  public var request: Request? {
    lock.withLock { activeRequest }
  }

  public var nowNanoseconds: UInt64 {
    lock.withLock { currentTimeNanoseconds }
  }

  public var startCount: Int {
    lock.withLock { captureStartCount }
  }

  public func startCameraCapture(
    cameraID: String,
    targetWidth: Int,
    targetHeight: Int,
    frameRate: Int,
    failureHandler: @escaping @Sendable (CaptureSessionRuntimeFailure) -> Void = { _ in },
    configurationHandler: (@Sendable (String) -> Void)? = nil,
    handler: @escaping @Sendable (CMSampleBuffer, CameraCaptureSampleKind) -> Void,
    completionHandler: @escaping @Sendable (Result<Void, any Error>) -> Void
  ) {
    let request = Request(
      cameraID: cameraID,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
      frameRate: frameRate
    )
    lock.withLock {
      captureStartCount += 1
      activeRequest = request
      sampleHandler = handler
      self.failureHandler = failureHandler
    }
    configurationHandler?("Manual capture source started.")
    completionHandler(.success(()))
  }

  public func stop(completionHandler: @escaping @Sendable () -> Void = {}) {
    lock.withLock {
      activeRequest = nil
      sampleHandler = nil
      failureHandler = nil
      scheduledEvents.removeAll(keepingCapacity: true)
    }
    completionHandler()
  }

  /// Delivers a simulated capture failure for deterministic recovery tests.
  public func emitRuntimeFailure(_ failure: CaptureSessionRuntimeFailure) {
    lock.withLock { failureHandler }?(failure)
  }

  /// Delivers a caller-created sample immediately on the caller's executor.
  /// Delivery time and the sample's PTS are deliberately independent.
  @discardableResult
  public func emit(
    _ sampleBuffer: CMSampleBuffer,
    kind: CameraCaptureSampleKind
  ) -> Bool {
    guard let handler = lock.withLock({ sampleHandler }) else {
      return false
    }
    handler(sampleBuffer, kind)
    return true
  }

  /// Creates and delivers one synthetic video sample for the active request.
  @discardableResult
  public func emitVideo(frameIndex: Int) throws -> CMSampleBuffer? {
    guard let request else {
      return nil
    }
    let sampleBuffer = try SyntheticVideoSample.make(
      width: request.targetWidth,
      height: request.targetHeight,
      frameIndex: frameIndex,
      frameRate: request.frameRate
    )
    guard emit(sampleBuffer, kind: .video) else {
      return nil
    }
    return sampleBuffer
  }

  /// Schedules a prebuilt sample at a virtual delivery time.
  ///
  /// The sample PTS is not modified. This allows tests to model jitter,
  /// buffering, reordering, and dropped intervals independently of media time.
  public func schedule(
    _ sampleBuffer: CMSampleBuffer,
    kind: CameraCaptureSampleKind,
    atNanoseconds deliveryTimeNanoseconds: UInt64
  ) {
    lock.withLock {
      nextEventSequence &+= 1
      scheduledEvents.append(
        ScheduledEvent(
          deliveryTimeNanoseconds: deliveryTimeNanoseconds,
          sequence: nextEventSequence,
          sampleBuffer: sampleBuffer,
          kind: kind
        ))
      scheduledEvents.sort {
        if $0.deliveryTimeNanoseconds == $1.deliveryTimeNanoseconds {
          return $0.sequence < $1.sequence
        }
        return $0.deliveryTimeNanoseconds < $1.deliveryTimeNanoseconds
      }
    }
  }

  /// Creates a synthetic video frame and schedules it on the virtual timeline.
  @discardableResult
  public func scheduleVideo(
    frameIndex: Int,
    atNanoseconds deliveryTimeNanoseconds: UInt64
  ) throws -> CMSampleBuffer? {
    guard let request else {
      return nil
    }
    let sampleBuffer = try SyntheticVideoSample.make(
      width: request.targetWidth,
      height: request.targetHeight,
      frameIndex: frameIndex,
      frameRate: request.frameRate
    )
    schedule(
      sampleBuffer,
      kind: .video,
      atNanoseconds: deliveryTimeNanoseconds
    )
    return sampleBuffer
  }

  /// Advances virtual delivery time and synchronously emits every due event.
  /// Advancing backwards is ignored.
  @discardableResult
  public func advance(toNanoseconds newTimeNanoseconds: UInt64) -> Int {
    let dueEvents: [ScheduledEvent] = lock.withLock {
      guard newTimeNanoseconds >= currentTimeNanoseconds else {
        return []
      }
      currentTimeNanoseconds = newTimeNanoseconds
      let splitIndex =
        scheduledEvents.firstIndex {
          $0.deliveryTimeNanoseconds > newTimeNanoseconds
        } ?? scheduledEvents.endIndex
      let dueEvents = Array(scheduledEvents[..<splitIndex])
      scheduledEvents.removeFirst(splitIndex)
      return dueEvents
    }
    for event in dueEvents {
      _ = emit(event.sampleBuffer, kind: event.kind)
    }
    return dueEvents.count
  }
}

private struct ScheduledEvent {
  var deliveryTimeNanoseconds: UInt64
  var sequence: UInt64
  var sampleBuffer: CMSampleBuffer
  var kind: CameraCaptureSampleKind
}

/// Builds a moving-bar YUV test frame for the manual camera source.
enum SyntheticVideoSample {
  static func make(
    width: Int,
    height: Int,
    frameIndex: Int,
    frameRate: Int
  ) throws -> CMSampleBuffer {
    let pixelBuffer = try makePixelBuffer(width: width, height: height, frameIndex: frameIndex)
    let formatDescription = try CMVideoFormatDescription(imageBuffer: pixelBuffer)
    let timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: CMTimeScale(frameRate)),
      presentationTimeStamp: CMTime(
        value: CMTimeValue(frameIndex), timescale: CMTimeScale(frameRate)),
      decodeTimeStamp: .invalid
    )
    return try CMSampleBuffer(
      imageBuffer: pixelBuffer,
      formatDescription: formatDescription,
      sampleTiming: timing
    )
  }

  private static func makePixelBuffer(width: Int, height: Int, frameIndex: Int) throws
    -> CVPixelBuffer
  {
    var pixelBuffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(
      kCFAllocatorDefault,
      width,
      height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
      &pixelBuffer
    )
    guard status == kCVReturnSuccess, let pixelBuffer else {
      throw SyntheticVideoSampleError.pixelBufferCreationFailed(status)
    }

    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    defer {
      CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    }

    try fillBiPlanarYUV(pixelBuffer, width: width, height: height, frameIndex: frameIndex)
    return pixelBuffer
  }

  private static func fillBiPlanarYUV(
    _ pixelBuffer: CVPixelBuffer,
    width: Int,
    height: Int,
    frameIndex: Int
  ) throws {
    guard let yBaseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
      let uvBaseAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)
    else {
      throw SyntheticVideoSampleError.pixelBufferBaseAddressUnavailable
    }

    let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
    let uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
    let yBuffer = yBaseAddress.assumingMemoryBound(to: UInt8.self)
    let uvBuffer = uvBaseAddress.assumingMemoryBound(to: UInt8.self)
    let movingBarX = (frameIndex * 7) % max(1, width)
    let barWidth = max(8, width / 32)
    let barStart = max(0, min(width - 1, movingBarX - barWidth / 2))
    let barLength = min(barWidth, width - barStart)

    for y in 0..<height {
      let row = yBuffer.advanced(by: y * yBytesPerRow)
      let gradient = 48 + (y * 144 / max(1, height - 1))
      let pulse = ((y / max(1, height / 12) + frameIndex / 8) & 1) * 28
      Darwin.memset(row, Int32(min(235, gradient + pulse)), width)
      Darwin.memset(row.advanced(by: barStart), 235, barLength)
    }

    for y in 0..<(height / 2) {
      let row = uvBuffer.advanced(by: y * uvBytesPerRow)
      Darwin.memset(row, 128, width)
      let chromaStart = barStart & ~1
      let chromaLength = min(width - chromaStart, max(2, barLength & ~1))
      if chromaLength > 0 {
        Darwin.memset(
          row.advanced(by: chromaStart), Int32(96 + ((frameIndex / 8) % 64)), chromaLength)
      }
    }
  }
}

enum SyntheticVideoSampleError: Error, Equatable {
  case pixelBufferCreationFailed(CVReturn)
  case pixelBufferBaseAddressUnavailable
}
