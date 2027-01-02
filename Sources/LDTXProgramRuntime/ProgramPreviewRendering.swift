// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreMedia
import CoreVideo
import Foundation
import LDTXCorelibs
import LDTXInternalProtocols
import LDTXProgramRendering
import LDTXVideoComposition
import OSLog
import os

/// A revision token whose value is meaningful only within the lock-protected
/// state that produced it.
///
/// Revision IDs are equality tokens, not sequence numbers that can be compared
/// across two state instances. A state begins at a random positive 32-bit seed
/// and each published change advances the same ID by exactly one.
public typealias OpaqueRevisionID = Int64

private enum OpaqueRevisionIDs {
  /// Keeping IDs positive prevents a signed overflow from silently producing
  /// a value whose ordering suggests a different generation.
  static let lowerBound: OpaqueRevisionID = 1
  static let upperBound: OpaqueRevisionID = .max

  static func initial() -> OpaqueRevisionID {
    OpaqueRevisionID(UInt32.random(in: UInt32(lowerBound) ... .max))
  }

  static func next(after revision: OpaqueRevisionID) -> OpaqueRevisionID {
    precondition(
      (lowerBound...upperBound).contains(revision),
      "Opaque revision IDs must remain within their positive range."
    )
    precondition(
      revision < upperBound,
      "Opaque revision ID space is exhausted; create a new lock-local state instead."
    )
    return revision + 1
  }
}

/// A lock-local opaque-revision mix-in.
///
/// `opaqueRevisionID` is deliberately not part of a protobuf message. It is a
/// process-local coordination token, so its scope is the enclosing
/// `OSAllocatedUnfairLock`, not the persisted Program definition. State
/// structures conform directly, so they can add coherent cached or derived
/// fields without being constrained to a generic value wrapper.
public protocol ProgramRevisioned {
  var opaqueRevisionID: OpaqueRevisionID { get set }
}

extension ProgramRevisioned {
  public mutating func advanceRevision() {
    opaqueRevisionID = OpaqueRevisionIDs.next(after: opaqueRevisionID)
  }
}

public struct ProgramRuntimeConfiguration: Sendable {
  public var outputProfile: ProgramOutputProfile
  public var composite: CompositeProgramDefinition
  public var audioChannels: [ProgramAudioChannel]
  public var canvasWidth: Int
  public var canvasHeight: Int
  public var outputWidth: Int
  public var outputHeight: Int
  public var frameRate: Int
  public var timeSeconds: Float
  /// Physical camera ID for the Workspace-level PTS master.
  /// `nil` means this runtime uses the host clock.
  public var videoPTSMasterCameraID: String?
  public var cameraIDsByInputKey: [String: String]
  public var screenCaptureIDsByInputKey: [String: Int64]
  public var screenFrames: ScreenVideoFrameStore?
  public var inputDeviceNamesByInputKey: [String: String]
  public var cameraInputColorOverrides: [String: CameraInputColorRangeOverride]
  public var backgroundRemovalInputKeys: Set<String>
  public var overlayTextures: ProgramOverlayTextureStore?
  /// The decoded images that this Program's Image Video Components draw.
  public var images: ProgramImageStore?
  public var videoLayerProgramName: String

  public init(
    composite: CompositeProgramDefinition,
    audioChannels: [ProgramAudioChannel],
    outputProfile: ProgramOutputProfile = .sdr1080p60,
    canvasWidth: Int,
    canvasHeight: Int,
    outputWidth: Int,
    outputHeight: Int,
    frameRate: Int,
    timeSeconds: Float,
    videoPTSMasterCameraID: String?,
    cameraIDsByInputKey: [String: String],
    screenCaptureIDsByInputKey: [String: Int64] = [:],
    inputDeviceNamesByInputKey: [String: String] = [:],
    cameraInputColorOverrides: [String: CameraInputColorRangeOverride],
    backgroundRemovalInputKeys: Set<String>,
    videoLayerProgramName: String = "New Program",
    overlayTextures: ProgramOverlayTextureStore? = nil,
    images: ProgramImageStore? = nil
  ) {
    self.outputProfile =
      outputProfile.width == outputWidth
        && outputProfile.height == outputHeight
        && outputProfile.frameRate == frameRate
      ? outputProfile
      : ProgramOutputProfile(
        id: "runtime-\(outputWidth)x\(outputHeight)p\(frameRate)",
        width: outputWidth,
        height: outputHeight,
        frameRate: frameRate,
        videoBitRate: outputProfile.videoBitRate,
        audioSampleRate: outputProfile.audioSampleRate,
        audioChannelCount: outputProfile.audioChannelCount,
        audioBitRate: outputProfile.audioBitRate,
        targetSegmentDurationSeconds: outputProfile.targetSegmentDurationSeconds
      )
    self.composite = composite
    self.audioChannels = audioChannels
    self.canvasWidth = canvasWidth
    self.canvasHeight = canvasHeight
    self.outputWidth = outputWidth
    self.outputHeight = outputHeight
    self.frameRate = frameRate
    self.timeSeconds = timeSeconds
    self.videoPTSMasterCameraID = videoPTSMasterCameraID
    self.cameraIDsByInputKey = cameraIDsByInputKey
    self.screenCaptureIDsByInputKey = screenCaptureIDsByInputKey
    self.inputDeviceNamesByInputKey = inputDeviceNamesByInputKey
    self.cameraInputColorOverrides = cameraInputColorOverrides
    self.backgroundRemovalInputKeys = backgroundRemovalInputKeys
    self.videoLayerProgramName = videoLayerProgramName
    self.overlayTextures = overlayTextures
    self.images = images
  }

}

extension ProgramRuntimeConfiguration {
  func hasEquivalentInputPipeline(to other: Self) -> Bool {
    outputProfile == other.outputProfile
      && canvasWidth == other.canvasWidth && canvasHeight == other.canvasHeight
      && outputWidth == other.outputWidth && outputHeight == other.outputHeight
      && frameRate == other.frameRate && videoPTSMasterCameraID == other.videoPTSMasterCameraID
      && cameraIDsByInputKey == other.cameraIDsByInputKey
      && screenCaptureIDsByInputKey == other.screenCaptureIDsByInputKey
      && screenFrames === other.screenFrames
      && inputDeviceNamesByInputKey == other.inputDeviceNamesByInputKey
      && cameraInputColorOverrides == other.cameraInputColorOverrides
      && backgroundRemovalInputKeys == other.backgroundRemovalInputKeys
      && videoLayerProgramName == other.videoLayerProgramName
      && audioChannels == other.audioChannels
      && overlayTextures === other.overlayTextures
      && images === other.images
      && composite.normalizingLivePresentation()
        == other.composite.normalizingLivePresentation()
  }
}

extension CompositeProgramDefinition {
  fileprivate func normalizingLivePresentation() -> Self {
    var normalized = self
    for index in normalized.steps.indices {
      if case .textOverlay(var overlay) = normalized.steps[index].component,
        overlay.resolvedRTFD != nil
      {
        overlay.resolvedRTFD = Data()
        normalized.steps[index].component = .textOverlay(overlay)
      }
      guard case .inputCameraDevice(var component) = normalized.steps[index].component else {
        continue
      }
      component.destination = InputDeviceDestination()
      normalized.steps[index].component = .inputCameraDevice(component)
    }
    return normalized
  }
}

/// The single shared mutable Program state used by preview and output consumers.
///
/// The value stored here is the runtime configuration projected from the Workspace
/// definition. Consumers borrow or copy it only while holding the OS allocated
/// unfair lock; they do not maintain independent preview/output mailboxes.
public final class ProgramRuntimeState: Sendable {
  private struct Storage: Sendable, ProgramRevisioned {
    /// Retains a stable revision before the first Program is installed.
    var opaqueRevisionID = OpaqueRevisionIDs.initial()
    var configuration: ProgramRuntimeConfiguration?
  }

  private let storage = OSAllocatedUnfairLock(initialState: Storage())

  public init(configuration: ProgramRuntimeConfiguration? = nil) {
    if let configuration {
      replace(with: configuration)
    }
  }

  public func replace(with configuration: ProgramRuntimeConfiguration) {
    storage.withLock {
      guard $0.configuration?.hasEquivalentInputPipeline(to: configuration) != true else {
        return
      }
      $0.configuration = configuration.normalizingProgramSteps()
      $0.advanceRevision()
    }
  }

  public func clear() {
    storage.withLock {
      guard $0.configuration != nil else { return }
      $0.configuration = nil
      $0.advanceRevision()
    }
  }

  public func read<T: Sendable>(
    _ body: @Sendable (ProgramRuntimeConfiguration?) throws -> T
  ) rethrows -> T {
    let configuration = storage.withLock { state in
      state.configuration
    }
    return try body(configuration)
  }

  public var opaqueRevisionID: OpaqueRevisionID {
    storage.withLock(\.opaqueRevisionID)
  }
}

extension ProgramRuntimeConfiguration {
  fileprivate func normalizingProgramSteps() -> Self {
    var configuration = self
    configuration.composite.audioChannels = audioChannels
    var seenNames = Set<String>()
    var discardedCount = 0
    configuration.composite.steps = composite.steps.filter { step in
      guard seenNames.insert(step.name).inserted else {
        discardedCount += 1
        return false
      }
      return true
    }
    if discardedCount > 0 {
      programPreviewLogger.warning(
        "Discarded duplicate Program Steps during runtime update discardedCount=\(discardedCount, privacy: .public)"
      )
    }
    return configuration
  }
}

/// The revisioned canvas placement for one Program Runtime.
///
/// Destination updates are deliberately kept out of `ProgramRuntimeState`:
/// they alter only compositor placement and must not make the input
/// preprocessing pipeline reconsider its camera, crop, or removal setup.
public final class ProgramDestinationState: Sendable {
  fileprivate struct OverlayDestination: Equatable, Sendable {
    var x: Float
    var y: Float
    var width: Float
    var height: Float
  }

  struct Snapshot: Sendable, ProgramRevisioned {
    var opaqueRevisionID = OpaqueRevisionIDs.initial()
    fileprivate var destinationsByStepName: [String: InputDeviceDestination] = [:]
    fileprivate var overlayDestinationsByStepName: [String: OverlayDestination] = [:]
  }

  private let storage = OSAllocatedUnfairLock(initialState: Snapshot())

  func snapshot() -> Snapshot {
    storage.withLock { $0 }
  }

  public init(composite: CompositeProgramDefinition = CompositeProgramDefinition()) {
    replace(with: composite)
  }

  public func replace(with composite: CompositeProgramDefinition) {
    let destinations = Self.destinations(in: composite)
    let overlayDestinations = Self.overlayDestinations(in: composite)
    storage.withLock {
      guard
        $0.destinationsByStepName != destinations
          || $0.overlayDestinationsByStepName != overlayDestinations
      else { return }
      $0.destinationsByStepName = destinations
      $0.overlayDestinationsByStepName = overlayDestinations
      $0.advanceRevision()
    }
  }

  public func destination(forStepNamed name: String) -> InputDeviceDestination? {
    storage.withLock { $0.destination(forStepNamed: name) }
  }

  public var opaqueRevisionID: OpaqueRevisionID {
    storage.withLock(\.opaqueRevisionID)
  }

  public func applying(to composite: CompositeProgramDefinition) -> CompositeProgramDefinition {
    snapshot().applying(to: composite)
  }
}

extension ProgramDestinationState.Snapshot {
  func destination(forStepNamed name: String) -> InputDeviceDestination? {
    destinationsByStepName[name]
  }

  func applying(to composite: CompositeProgramDefinition) -> CompositeProgramDefinition {
    let overlayDestinations = overlayDestinationsByStepName
    guard !overlayDestinations.isEmpty else { return composite }
    var result = composite
    for index in result.steps.indices {
      let step = result.steps[index]
      guard let destination = overlayDestinations[step.name] else { continue }
      switch step.component {
      case .textOverlay(var component):
        component.destinationX = destination.x
        component.destinationY = destination.y
        component.destinationWidth = destination.width
        component.destinationHeight = destination.height
        result.steps[index].component = .textOverlay(component)
      case .webWidget(var component):
        component.destinationX = destination.x
        component.destinationY = destination.y
        component.destinationWidth = destination.width
        component.destinationHeight = destination.height
        result.steps[index].component = .webWidget(component)
      default:
        continue
      }
    }
    return result
  }
}

extension ProgramDestinationState {
  private static func destinations(
    in composite: CompositeProgramDefinition
  ) -> [String: InputDeviceDestination] {
    var destinations: [String: InputDeviceDestination] = [:]
    for step in composite.steps {
      guard case .inputCameraDevice(let component) = step.component,
        destinations[step.name] == nil
      else { continue }
      destinations[step.name] = component.destination
    }
    return destinations
  }

  private static func overlayDestinations(
    in composite: CompositeProgramDefinition
  ) -> [String: OverlayDestination] {
    var destinations: [String: OverlayDestination] = [:]
    for step in composite.steps {
      guard destinations[step.name] == nil else { continue }
      switch step.component {
      case .textOverlay(let component):
        destinations[step.name] = OverlayDestination(
          x: component.destinationX,
          y: component.destinationY,
          width: component.destinationWidth,
          height: component.destinationHeight
        )
      case .webWidget(let component):
        destinations[step.name] = OverlayDestination(
          x: component.destinationX,
          y: component.destinationY,
          width: component.destinationWidth,
          height: component.destinationHeight
        )
      default:
        continue
      }
    }
    return destinations
  }
}

/// Shared, revisioned Workspace preferences consumed by every Program Runtime.
///
/// The value and its revision live under the same OS-allocated lock so render
/// queues can read a coherent Preferences value without copying it into each
/// Runtime when the Workspace changes it.
public final class ProgramPreferencesState: Sendable {
  private struct Storage: Sendable, ProgramRevisioned {
    var opaqueRevisionID = OpaqueRevisionIDs.initial()
    var preferences = ProgramPreferences()
  }

  private let storage = OSAllocatedUnfairLock(initialState: Storage())

  public init(preferences: ProgramPreferences = ProgramPreferences()) {
    storage.withLock { $0.preferences = preferences }
  }

  public func replace(with preferences: ProgramPreferences) {
    storage.withLock {
      guard $0.preferences != preferences else { return }
      $0.preferences = preferences
      $0.advanceRevision()
    }
  }

  public func read<T: Sendable>(
    _ body: @Sendable (ProgramPreferences) throws -> T
  ) rethrows -> T {
    try storage.withLock { state in
      try body(state.preferences)
    }
  }

  public var opaqueRevisionID: OpaqueRevisionID {
    storage.withLock(\.opaqueRevisionID)
  }
}

private let programPreviewLogger = Logger(
  subsystem: "tokyo.kaito.ldtx",
  category: "ProgramPreview"
)
