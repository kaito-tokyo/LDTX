// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import Foundation
import LDTXWebWidget
import OSLog

private let logger = Logger(subsystem: "tokyo.kaito.ldtx", category: "WebWidgetAudio")

/// Feeds the audio streams of one Web Widget's page into its pushed-stream slots in the Workspace
/// audio engine. A stream holds a slot from its first chunk until it ends, so the widget's routes
/// never change while its page opens and closes streams. Streams beyond the slot count are dropped.
///
/// The host calls `receive(_:)` on its serial audio queue, so pushes stay off the main thread.
// @unchecked Sendable: the mutable state is read and written only inside `lock`; `engine` and
// `widget` are immutable.
final class WebWidgetAudioFeed: @unchecked Sendable {
  private let lock = NSLock()
  private let engine: WorkspaceAudioEngine
  let widget: String
  /// The stream holding each slot, with the rate its input was claimed at.
  private var slots: [(stream: String, sampleRate: Double)?] =
    Array(repeating: nil, count: WorkspaceAudioEngine.webWidgetSlotCount)
  private var inputs: [UInt64?] =
    Array(repeating: nil, count: WorkspaceAudioEngine.webWidgetSlotCount)
  /// How far each slot's sample times are moved from its stream's frame numbers. The engine
  /// starts a new run only where sample times or host times jump, and follows a small host-time
  /// jump on contiguous frames as drift, one frame at a time. So each chunk that starts a new run
  /// moves its slot's sample times by one more frame.
  private var sampleTimeShifts: [Int64] =
    Array(repeating: 0, count: WorkspaceAudioEngine.webWidgetSlotCount)
  private var overflowedStreams = Set<String>()
  private var isClosed = false

  init(engine: WorkspaceAudioEngine, widget: String) {
    self.engine = engine
    self.widget = widget
  }

  /// The number of streams holding a slot.
  var activeStreamCount: Int { lock.withLock { slots.count { $0 != nil } } }

  func receive(_ event: WebWidgetAudioEvent) {
    lock.withLock { receiveLocked(event) }
  }

  private func receiveLocked(_ event: WebWidgetAudioEvent) {
    guard !isClosed else { return }
    switch event {
    case .chunk(let chunk):
      guard let slot = slot(for: chunk), let input = inputs[slot] else { return }
      if chunk.isDiscontinuous { sampleTimeShifts[slot] += 1 }
      _ = engine.push(
        interleaved: chunk.samples, to: input,
        firstFrame: chunk.firstFrame + sampleTimeShifts[slot],
        hostTimeNanoseconds: chunk.hostTime)
    case .ended(let stream):
      overflowedStreams.remove(stream)
      if let slot = slots.firstIndex(where: { $0?.stream == stream }) { slots[slot] = nil }
    }
  }

  /// Stops feeding and removes the widget's inputs, as when its page stops for good.
  func close() {
    lock.withLock {
      guard !isClosed else { return }
      isClosed = true
      slots = slots.map { _ in nil }
      engine.releaseWebWidget(widget: widget)
    }
  }

  private func slot(for chunk: WebWidgetAudioChunk) -> Int? {
    if let slot = slots.firstIndex(where: { $0?.stream == chunk.stream }) {
      if slots[slot]?.sampleRate != chunk.sampleRate { claim(slot, for: chunk) }
      return slot
    }
    guard let slot = slots.firstIndex(where: { $0 == nil }) else {
      if overflowedStreams.insert(chunk.stream).inserted {
        logger.info(
          "Web widget audio stream dropped: all \(WorkspaceAudioEngine.webWidgetSlotCount, privacy: .public) slots are in use"
        )
      }
      return nil
    }
    claim(slot, for: chunk)
    return slot
  }

  private func claim(_ slot: Int, for chunk: WebWidgetAudioChunk) {
    slots[slot] = (chunk.stream, chunk.sampleRate)
    inputs[slot] = engine.claimWebWidgetSlot(
      widget: widget, slot: slot, sampleRate: chunk.sampleRate)
  }
}
