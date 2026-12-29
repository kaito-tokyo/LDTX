// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
import Foundation
import LDTXCorelibs
import MetalKit

@MainActor
public protocol WorkspaceDeviceRegistry: AnyObject {
  var cameras: [CameraCaptureSource] { get }
  var audioInputDevices: [AudioInputDevice] { get }
  var error: (any Error)? { get }
  var errorMessage: String? { get }
  var hasRefreshed: Bool { get }
  func refresh(reportErrors: Bool)
}

extension WorkspaceDeviceRegistry {
  public func refresh() { refresh(reportErrors: true) }
}

/// The audio block's host time and the most recent overload use the same clock as the display link.
public struct WorkspaceAudioPeak: Sendable, Equatable {
  public static let lifetime: TimeInterval = 2
  public let level: Float
  public let measuredAt: TimeInterval
  public let lastOverload: TimeInterval?

  public init(level: Float, measuredAt: TimeInterval, lastOverload: TimeInterval? = nil) {
    self.level = level
    self.measuredAt = measuredAt
    self.lastOverload = lastOverload
  }
}

public protocol ProgramAudioPeakMeterPresenting: AnyObject, Sendable {
  /// A measured silent block has level zero. An unmeasurable source has no reading.
  func peak(for master: WorkspaceAudioMaster) -> WorkspaceAudioPeak?
  func peak(for channelKey: String) -> WorkspaceAudioPeak?
}

public protocol PreviewAccessibilityImageReading: AnyObject, Sendable {
  var size: CGSize { get }
  func data(for parameters: NSDictionary) -> Data?
  func clear()
}

/// The MTKView keeps its original owner and delegate; UI only reads this contract.
public protocol ProgramPreviewAccessibilityImageSource: MTKViewDelegate {
  var previewAccessibilityImage: any PreviewAccessibilityImageReading { get }
}
