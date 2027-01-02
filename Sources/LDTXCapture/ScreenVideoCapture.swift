// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import Foundation
import ScreenCaptureKit
import Synchronization

/// 420v surfaces are aligned to whole 2×2 chroma blocks.
public struct ScreenVideoSize: Equatable, Sendable {
  public let width: Int
  public let height: Int

  public init?(width: Int, height: Int) {
    guard width > 0, height > 0, width.isMultiple(of: 2), height.isMultiple(of: 2) else {
      return nil
    }
    self.width = width
    self.height = height
  }

  init?(points: CGSize, scale: CGFloat) {
    // Keep the last pixel of an odd-sized window. With upscaling disabled the
    // additional column or row is padding, not a stretch of the content.
    func dimension(_ points: CGFloat) -> Int? {
      let pixels = (points * scale).rounded()
      guard pixels > 0, pixels < CGFloat(Int32.max) else { return nil }
      return (Int(pixels) + 1) & ~1
    }
    guard scale > 0, let width = dimension(points.width), let height = dimension(points.height)
    else { return nil }
    self.init(width: width, height: height)
  }

  /// A filter describes the initial selection. Frame geometry follows subsequent
  /// resizes and changes of backing scale, including on another display.
  init?(frame info: [SCStreamFrameInfo: Any]) {
    func size(_ key: SCStreamFrameInfo) -> CGSize? {
      guard let value = info[key] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: value), !rect.isEmpty
      else { return nil }
      return rect.size
    }
    guard let scale = info[.scaleFactor] as? CGFloat else { return nil }
    if let screen = size(.screenRect) {
      self.init(points: screen, scale: scale)
    } else if let content = size(.contentRect), let zoom = info[.contentScale] as? CGFloat,
      zoom > 0
    {
      self.init(points: content, scale: scale / zoom)
    } else {
      return nil
    }
  }
}

public struct ScreenVideoSettings: Equatable, Sendable {
  /// Custom requests a fixed output. Auto resolves its size from the live target.
  public let fixedSize: ScreenVideoSize?
  public let frameRate: Int
  public let showsCursor: Bool

  public init?(width: Int, height: Int, frameRate: Int, showsCursor: Bool) {
    guard let size = ScreenVideoSize(width: width, height: height) else { return nil }
    self.init(fixedSize: size, frameRate: frameRate, showsCursor: showsCursor)
  }

  public init?(fixedSize: ScreenVideoSize?, frameRate: Int, showsCursor: Bool) {
    guard frameRate > 0, frameRate <= Int(Int32.max) else { return nil }
    self.fixedSize = fixedSize
    self.frameRate = frameRate
    self.showsCursor = showsCursor
  }

  func configuration(for size: ScreenVideoSize) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    config.width = size.width
    config.height = size.height
    // Select frames against the Program clock, including the last update before idle.
    config.minimumFrameInterval = .zero
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.colorSpaceName = CGColorSpace.itur_709
    config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
    config.showsCursor = showsCursor
    config.scalesToFit = fixedSize != nil
    config.preservesAspectRatio = true
    config.ignoreShadowsSingleWindow = true
    config.capturesAudio = false
    config.captureMicrophone = false
    return config
  }
}

public enum ScreenVideoEvent {
  case frame(CVPixelBuffer, CMTime)
  case blank
  case ended(String?)
  case failed(String)
}

@MainActor
public protocol ScreenVideoStream: AnyObject {
  func start() async throws
  func stop() async throws
  /// Drain local work when the delegate already reported the end of capture.
  func finishAfterSystemStop() async
}

extension ScreenVideoStream {
  public func finishAfterSystemStop() async {}
}

@MainActor
public protocol ScreenVideoTarget {
  var displayIDs: [UInt32] { get }
  func makeStream(
    settings: ScreenVideoSettings, receive: @escaping @Sendable (ScreenVideoEvent) -> Void
  ) throws -> any ScreenVideoStream
}

extension ScreenVideoTarget {
  public var displayIDs: [UInt32] { [] }
}

struct SelectedTarget: ScreenVideoTarget {
  var displayIDs: [UInt32] { filter.includedDisplays.map(\.displayID) }
  let filter: SCContentFilter

  func makeStream(
    settings: ScreenVideoSettings, receive: @escaping @Sendable (ScreenVideoEvent) -> Void
  ) throws -> any ScreenVideoStream {
    try VideoStream(filter: filter, settings: settings, receive: receive)
  }
}

// @unchecked Sendable: the picker hands off a filter once. Only the main actor uses
// it thereafter, and this implementation never mutates its properties.
private struct PickerSelection: @unchecked Sendable {
  let filter: SCContentFilter
}

/// Only native captures watch geometry. The capture callback never waits for
/// ScreenCaptureKit to reconfigure. A drag can supersede a pending resize.
final class ScreenVideoResizes: Sendable {
  private let requested: Mutex<ScreenVideoSize>
  private let continuation: AsyncStream<ScreenVideoSize>.Continuation
  let changes: AsyncStream<ScreenVideoSize>

  init(initial: ScreenVideoSize) {
    requested = Mutex(initial)
    (changes, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  func accepts(_ buffer: CVPixelBuffer, info: [SCStreamFrameInfo: Any]) -> Bool {
    let next = ScreenVideoSize(frame: info)
    let expected = requested.withLock { size in
      if let next, next != size {
        size = next
        continuation.yield(next)
      }
      return size
    }
    // A resize first arrives in the old surface, either scaled or padded.
    // Keep the last good image until the new surface is ready.
    return CVPixelBufferGetWidth(buffer) == expected.width
      && CVPixelBufferGetHeight(buffer) == expected.height
      && (info[.contentScale] as? CGFloat ?? 1) == 1
  }
}

private enum ScreenCaptureSizeError: LocalizedError {
  case invalidTarget

  var errorDescription: String? { "The selected screen content has no usable pixel size." }
}

@MainActor
private final class VideoStream: ScreenVideoStream {
  private let stream: SCStream
  private let output: ScreenVideoOutput
  private let settings: ScreenVideoSettings
  private var updates: Task<Void, Never>?
  private let queue = DispatchQueue(label: "tokyo.kaito.ldtx.screen-video", qos: .userInitiated)

  init(
    filter: SCContentFilter, settings: ScreenVideoSettings,
    receive: @escaping @Sendable (ScreenVideoEvent) -> Void
  ) throws {
    guard
      let size = settings.fixedSize
        ?? ScreenVideoSize(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
    else { throw ScreenCaptureSizeError.invalidTarget }
    self.settings = settings
    output = ScreenVideoOutput(
      receive: receive, resizes: settings.fixedSize == nil ? ScreenVideoResizes(initial: size) : nil
    )
    stream = SCStream(
      filter: filter, configuration: settings.configuration(for: size), delegate: output)
    try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
  }

  deinit { updates?.cancel() }

  func start() async throws {
    try await stream.startCapture()
    guard let changes = output.resizes?.changes else { return }
    updates = Task { [weak self] in
      for await size in changes {
        guard let self, !Task.isCancelled else { break }
        do {
          try await self.stream.updateConfiguration(self.settings.configuration(for: size))
        } catch {
          if !Task.isCancelled { self.output.receive(.failed(error.localizedDescription)) }
          break
        }
      }
    }
  }

  func stop() async throws {
    do {
      try await output.stop(after: updates) { try await stream.stopCapture() }
    } catch {
      await detachOutput()
      throw error
    }
    await detachOutput()
  }

  func finishAfterSystemStop() async {
    await output.drainResizes(updates)
    await detachOutput()
  }

  private func detachOutput() async {
    // Prevent more callbacks before waiting for the last queued sample.
    try? stream.removeStreamOutput(output, type: .screen)
    await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
  }
}

final class ScreenVideoOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
  private enum Activity { case active, inactive, ended }
  private let activity = Mutex(Activity.active)
  let receive: @Sendable (ScreenVideoEvent) -> Void

  let resizes: ScreenVideoResizes?

  init(receive: @escaping @Sendable (ScreenVideoEvent) -> Void, resizes: ScreenVideoResizes?) {
    self.receive = receive
    self.resizes = resizes
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    didStop(with: error)
  }

  func streamDidBecomeInactive(_ stream: SCStream) { setActive(false) }

  func streamDidBecomeActive(_ stream: SCStream) { setActive(true) }

  // The delegate and the sample queue can run concurrently. Publish the
  // blank in the same critical section as complete frames so that one
  // already being delivered cannot restore an inactive window.
  func setActive(_ active: Bool) {
    activity.withLock { state in
      guard state != .ended else { return }
      state = active ? .active : .inactive
      if !active { receive(.blank) }
    }
  }

  func receiveFrame(_ buffer: CVPixelBuffer, at time: CMTime, info: [SCStreamFrameInfo: Any]) {
    activity.withLock { state in
      guard state == .active, resizes?.accepts(buffer, info: info) != false else { return }
      receive(.frame(buffer, time))
    }
  }

  @MainActor
  func drainResizes(_ updates: Task<Void, Never>?) async {
    updates?.cancel()
    await updates?.value
  }

  @MainActor
  func stop(after updates: Task<Void, Never>?, stopCapture: () async throws -> Void) async throws {
    await drainResizes(updates)
    // The delegate can report the stream's end while an in-flight resize
    // finishes, after the Workspace has already requested a stop.
    guard activity.withLock({ $0 != .ended }) else { return }
    try await stopCapture()
  }

  func didStop(with error: Error) {
    activity.withLock { $0 = .ended }
    let ns = error as NSError
    let stopped =
      ns.domain == SCStreamErrorDomain && ns.code == SCStreamError.Code.userStopped.rawValue
    receive(.ended(stopped ? nil : error.localizedDescription))
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    receiveSample(sample, of: type)
  }

  func receiveSample(_ sample: CMSampleBuffer, of type: SCStreamOutputType) {
    guard type == .screen,
      let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]],
      let frame = info.first, let raw = frame[.status] as? Int,
      let status = SCFrameStatus(rawValue: raw)
    else { return }
    switch status {
    case .started, .complete:
      // A static window may send only idle samples after its first image.
      if sample.isValid, let buffer = sample.imageBuffer {
        receiveFrame(buffer, at: sample.presentationTimeStamp, info: frame)
      }
    case .blank, .suspended: receive(.blank)
    case .stopped: receive(.blank)  // The delegate reports the terminal reason.
    case .idle: break
    @unknown default: receive(.blank)
    }
  }
}

/// Only one unassociated system picker can be outstanding across all Workspace windows.
/// A cancelled owner leaves its slot occupied until the system delivers the dismissal.
@MainActor
public final class ScreenVideoPicker: NSObject, SCContentSharingPickerObserver {
  public static let shared = ScreenVideoPicker()
  private override init() {}
  public typealias Completion = @MainActor (Result<(any ScreenVideoTarget)?, Error>) -> Void
  private var completion: Completion?

  public func present(_ completion: @escaping Completion) -> Bool {
    present(modes: [.singleWindow, .singleDisplay, .singleApplication], completion)
  }

  func present(modes: SCContentSharingPickerMode, _ completion: @escaping Completion) -> Bool {
    guard self.completion == nil else { return false }
    self.completion = completion
    let picker = SCContentSharingPicker.shared
    var options = SCContentSharingPickerConfiguration()
    options.allowedPickerModes = modes
    options.allowsChangingSelectedContent = false
    picker.defaultConfiguration = options
    picker.add(self)
    picker.isActive = true
    picker.present()
    return true
  }

  private func finish(_ result: Result<(any ScreenVideoTarget)?, Error>) {
    guard let completion else { return }
    self.completion = nil
    let picker = SCContentSharingPicker.shared
    picker.remove(self)
    picker.isActive = false
    completion(result)
  }

  nonisolated public func contentSharingPicker(
    _ picker: SCContentSharingPicker,
    didUpdateWith filter: SCContentFilter, for stream: SCStream?
  ) {
    guard stream == nil else { return }
    let selection = PickerSelection(filter: filter)
    Task { @MainActor in self.finish(.success(SelectedTarget(filter: selection.filter))) }
  }

  nonisolated public func contentSharingPicker(
    _ picker: SCContentSharingPicker,
    didCancelFor stream: SCStream?
  ) {
    guard stream == nil else { return }
    Task { @MainActor in self.finish(.success(nil)) }
  }

  nonisolated public func contentSharingPickerStartDidFailWithError(_ error: Error) {
    Task { @MainActor in self.finish(.failure(error)) }
  }
}
