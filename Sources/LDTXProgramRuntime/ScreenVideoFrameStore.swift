// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCapture
import LDTXInternalProtocols
import LDTXVideoRendering
import Metal
import Synchronization

/// A renderer reads a snapshot without waiting for capture or GPU work. Each stream gets
/// a distinct slot, so even a late completion cannot repopulate a replacement stream.
public final class ScreenVideoFrameStore: Sendable {
  private struct Entry: Sendable {
    let slot: ScreenVideoSlot
    let scheduler: ScreenVideoFrameScheduler?
  }

  private struct State {
    var entries: [Int64: Entry] = [:]
    // One Workspace tick spans both Canvas callbacks, even if a slot is
    // installed or replaced between them. A missing slot counts as a read.
    var tick: WorkspaceProgramClockTick?
    var sampledIDs: Set<Int64> = []
  }

  private let state = Mutex(State())

  public func latestFrame(for id: Int64) -> CapturedVideoFrame? {
    state.withLock { $0.entries[id] }?.slot.latest
  }

  /// The clock delivers a tick to both Canvases before producing the next one.
  /// Keep the selected images only for as long as the render queues need them.
  struct Snapshot: Sendable {
    fileprivate var images: [Int64: ScreenVideoSlot.Sample] = [:]
  }

  func snapshot(for ids: some Sequence<Int64>, at tick: WorkspaceProgramClockTick) -> Snapshot {
    var snapshot = Snapshot()
    for id in ids where snapshot.images[id] == nil {
      snapshot.images[id] = sample(for: id, at: tick)
    }
    return snapshot
  }

  func frame(
    for id: Int64, tick: WorkspaceProgramClockTick?, snapshot: Snapshot? = nil
  ) -> CapturedVideoFrame? {
    if let snapshot {
      guard let sample = snapshot.images[id],
        state.withLock({ $0.entries[id]?.slot === sample.slot })
      else { return nil }
      return sample.frame
    }
    guard let tick else { return latestFrame(for: id) }
    return sample(for: id, at: tick)?.frame
  }

  private func sample(for id: Int64, at tick: WorkspaceProgramClockTick) -> ScreenVideoSlot.Sample?
  {
    var scheduler: ScreenVideoFrameScheduler?
    let sample = state.withLock { state -> ScreenVideoSlot.Sample? in
      if state.tick?.timelineID != tick.timelineID || state.tick?.index != tick.index {
        if let last = state.tick, tick.uptimeSeconds < last.uptimeSeconds { return nil }
        state.tick = tick
        state.sampledIDs.removeAll(keepingCapacity: true)
      }
      let first = state.sampledIDs.insert(id).inserted
      guard let entry = state.entries[id] else { return nil }
      if first { scheduler = entry.scheduler }
      return entry.slot.sample(at: tick, first: first)
    }
    scheduler?.didSample(tick)
    return sample
  }

  func didRender(_ tick: WorkspaceProgramClockTick, snapshot: Snapshot) {
    // A Canvas without this screen must not consume its copy opportunity.
    guard !snapshot.images.isEmpty else { return }
    let entries = state.withLock { $0.entries }
    for (id, sample) in snapshot.images {
      guard let entry = entries[id], entry.slot === sample.slot else { continue }
      entry.scheduler?.didRender(tick)
    }
  }

  func install(_ scheduler: ScreenVideoFrameScheduler, for id: Int64) {
    replace(id, with: Entry(slot: scheduler.slot, scheduler: scheduler))
  }

  func install(_ slot: ScreenVideoSlot?, for id: Int64) {
    replace(id, with: slot.map { Entry(slot: $0, scheduler: nil) })
  }

  private func replace(_ id: Int64, with entry: Entry?) {
    state.withLock {
      $0.entries[id]?.slot.retire()
      $0.entries[id] = entry
    }
  }
}

final class ScreenVideoSlot: Sendable {
  /// A blank or a retired stream invalidates even a queued image. A later
  /// update on the same stream must never make that old image visible again.
  struct Sample: Sendable {
    fileprivate let slot: ScreenVideoSlot
    fileprivate let generation: UInt64
    fileprivate let image: CapturedVideoFrame?

    var frame: CapturedVideoFrame? {
      slot.state.withLock { !$0.retired && $0.generation == generation ? image : nil }
    }
  }

  private struct State {
    var frame: CapturedVideoFrame?
    var sampled: CapturedVideoFrame?
    var tick: WorkspaceProgramClockTick?
    var generation: UInt64 = 0
    var retired = false
  }
  private let state = Mutex(State())
  var latest: CapturedVideoFrame? { state.withLock { $0.frame } }
  var retired: Bool { state.withLock { $0.retired } }

  /// Pin the first sample across the two Canvases sharing a tick, even when
  /// the faster Canvas finishes and releases the next copy early.
  fileprivate func sample(at tick: WorkspaceProgramClockTick, first: Bool) -> Sample? {
    state.withLock { state in
      guard !state.retired else { return nil }
      if first {
        state.tick = tick
        state.sampled = state.frame
      } else if state.tick?.timelineID != tick.timelineID || state.tick?.index != tick.index {
        // The first read saw no slot, a previous stream, or an image since blanked.
        return nil
      }
      // Even a first sample without an image can release a pending copy.
      return Sample(slot: self, generation: state.generation, image: state.sampled)
    }
  }

  func unread(after tick: WorkspaceProgramClockTick) -> Bool? {
    state.withLock {
      guard $0.tick?.timelineID == tick.timelineID, $0.tick?.index == tick.index else { return nil }
      return $0.sampled?.sequenceNumber != $0.frame?.sequenceNumber
    }
  }

  func publish(_ next: CapturedVideoFrame?) {
    state.withLock {
      guard !$0.retired else { return }
      $0.frame = next
      if next == nil {
        $0.generation &+= 1
        $0.tick = nil
        $0.sampled = nil
      }
    }
  }

  @discardableResult
  func retire() -> Bool {
    state.withLock {
      guard !$0.retired else { return false }
      $0 = State(retired: true)
      return true
    }
  }
}

enum ScreenVideoCopyError: LocalizedError {
  case unexpectedInput, metalUnavailable, copyFailed

  var errorDescription: String? {
    switch self {
    case .unexpectedInput:
      "Screen capture returned an unexpected size, pixel format or color space."
    case .metalUnavailable: "Metal is unavailable for screen capture."
    case .copyFailed: "Could not copy the captured screen frame."
    }
  }
}

/// Only the serial copy queue touches the source. Downstream readers can retain
/// the completed image without tying up a ScreenCaptureKit surface.
final class ScreenVideoCopier {
  private let queue: MTLCommandQueue
  // The manager caches every size it sees. Keep only the current size while a
  // window is being resized. In-flight frames retain their own IOSurfaces.
  private var pool: (size: ScreenVideoSize, manager: OutputCanvasResourceManager)?
  private let space: CGColorSpace
  private let tags: [CFString: CFString] = [
    kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
    kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
    kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
  ]

  init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let space = CGColorSpace(name: CGColorSpace.itur_709)
    else { throw ScreenVideoCopyError.metalUnavailable }
    self.queue = queue
    self.space = space
  }

  func copy(_ source: CVPixelBuffer, settings: ScreenVideoSettings) throws -> CVPixelBuffer {
    let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    guard CVPixelBufferGetPixelFormatType(source) == format,
      CVPixelBufferGetPlaneCount(source) == 2,
      let size = ScreenVideoSize(
        width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source)),
      settings.fixedSize == nil || settings.fixedSize == size,
      tags.allSatisfy({ key, expected in
        CVBufferCopyAttachment(source, key, nil).map { CFEqual($0, expected) } == true
      }),
      CVBufferCopyAttachment(source, kCVImageBufferLogTransferFunctionKey, nil) == nil,
      CVBufferCopyAttachment(source, kCVImageBufferICCProfileKey, nil) == nil
    else { throw ScreenVideoCopyError.unexpectedInput }
    if let actual = CVBufferCopyAttachment(source, kCVImageBufferCGColorSpaceKey, nil),
      !CFEqual(actual, space)
    {
      guard let synthesized = CVImageBufferCreateColorSpaceFromAttachments(tags as CFDictionary),
        CFEqual(actual, synthesized.takeRetainedValue())
      else { throw ScreenVideoCopyError.unexpectedInput }
    }
    let manager: OutputCanvasResourceManager
    if let pool, pool.size == size {
      manager = pool.manager
    } else {
      manager = OutputCanvasResourceManager(minimumBufferCount: 2)
      pool = (size, manager)
    }
    let result = try manager.pixelBuffer(
      for: .init(width: size.width, height: size.height, pixelFormat: format))
    try copyPlanes(from: source, to: result, size: size)
    CVBufferRemoveAllAttachments(result)
    CVBufferSetAttachments(result, tags as CFDictionary, .shouldPropagate)
    for key in [
      kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey,
    ] {
      if let location = CVBufferCopyAttachment(source, key, nil) {
        CVBufferSetAttachment(result, key, location, .shouldPropagate)
      }
    }
    return result
  }

  static func prefersCPUCopy(for size: ScreenVideoSize, hasUnifiedMemory: Bool) -> Bool {
    // The serial copy was faster than a synchronous Metal blit through 2560 × 1440
    // on unified memory. Apply the measured pixel budget in either orientation.
    hasUnifiedMemory && size.width <= (2560 * 1440) / size.height
  }

  private func copyPlanes(
    from source: CVPixelBuffer, to result: CVPixelBuffer, size: ScreenVideoSize
  ) throws {
    if Self.prefersCPUCopy(for: size, hasUnifiedMemory: queue.device.hasUnifiedMemory),
      Self.copyOnCPU(from: source, to: result, size: size)
    {
      return
    }
    guard let input = try? NV12PlaneTextures(pixelBuffer: source, device: queue.device),
      let output = try? NV12PlaneTextures(pixelBuffer: result, device: queue.device),
      let command = queue.makeCommandBuffer(), let encoder = command.makeBlitCommandEncoder()
    else { throw ScreenVideoCopyError.copyFailed }
    encoder.copy(from: input.luma, to: output.luma)
    encoder.copy(from: input.chroma, to: output.chroma)
    encoder.endEncoding()
    command.commit()
    withExtendedLifetime((source, result)) { command.waitUntilCompleted() }
    guard command.status == .completed else { throw ScreenVideoCopyError.copyFailed }
  }

  private static func copyOnCPU(
    from source: CVPixelBuffer, to result: CVPixelBuffer, size: ScreenVideoSize
  ) -> Bool {
    guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
    defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
    guard CVPixelBufferLockBaseAddress(result, []) == kCVReturnSuccess else { return false }
    defer { CVPixelBufferUnlockBaseAddress(result, []) }

    // In 420v a row of interleaved CbCr has as many bytes as a row of Y.
    // Source and pool can have different padding even at the same resolution.
    let bytes = size.width
    for plane in 0...1 {
      let rows = size.height >> plane
      let srcStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
      let dstStride = CVPixelBufferGetBytesPerRowOfPlane(result, plane)
      guard let src = CVPixelBufferGetBaseAddressOfPlane(source, plane),
        let dst = CVPixelBufferGetBaseAddressOfPlane(result, plane),
        srcStride >= bytes, dstStride >= bytes,
        CVPixelBufferGetHeightOfPlane(source, plane) == rows,
        CVPixelBufferGetHeightOfPlane(result, plane) == rows
      else { return false }
      if srcStride == bytes, dstStride == bytes {
        memcpy(dst, src, bytes * rows)
      } else {
        for row in 0..<rows {
          memcpy(dst.advanced(by: row * dstStride), src.advanced(by: row * srcStride), bytes)
        }
      }
    }
    return true
  }
}

protocol ScreenVideoFrameWriting {
  func copy(_ source: CVPixelBuffer, time: CMTime) throws -> CapturedVideoFrame
}

/// Confined to the stream's copy queue. Create the Metal resources lazily.
final class ScreenVideoFrameWriter: ScreenVideoFrameWriting {
  private let sessionID = UUID()
  private let settings: ScreenVideoSettings
  private var copier: ScreenVideoCopier?
  private var sequence: UInt64 = 0

  init(settings: ScreenVideoSettings) {
    self.settings = settings
  }

  func copy(_ source: CVPixelBuffer, time: CMTime) throws -> CapturedVideoFrame {
    let copier = try self.copier ?? ScreenVideoCopier()
    self.copier = copier
    let buffer = try copier.copy(source, settings: settings)
    sequence &+= 1
    return CapturedVideoFrame(
      pixelBuffer: buffer, sourcePresentationTime: time,
      captureSessionID: sessionID, sequenceNumber: sequence)
  }
}
