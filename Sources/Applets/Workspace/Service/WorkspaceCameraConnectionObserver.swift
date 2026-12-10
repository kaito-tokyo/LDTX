// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation

/// Retries capture synchronization when an assigned camera that could not be
/// captured at the last synchronization is connected.
///
/// Captures that fail while running reconnect on their own, but a camera that
/// was missing when assignments were synchronized is never requested, so
/// nothing would capture it once it is plugged in.
@MainActor
public final class WorkspaceCameraConnectionObserver {
  private let center: NotificationCenter
  private var observer: NSObjectProtocol?

  /// - Parameters:
  ///   - pendingCameraIDs: Cameras the last synchronization could not capture.
  ///   - retry: Called when one of them is connected. It must itself skip
  ///     the work while output is active or the Workspace is closing.
  public convenience init(
    center: NotificationCenter = .default,
    pendingCameraIDs: @escaping @MainActor @Sendable () -> Set<String>,
    retry: @escaping @MainActor @Sendable () -> Void
  ) {
    self.init(
      center: center, name: AVCaptureDevice.wasConnectedNotification,
      connectedCameraID: { ($0.object as? AVCaptureDevice)?.uniqueID },
      pendingCameraIDs: pendingCameraIDs, retry: retry)
  }

  init(
    center: NotificationCenter, name: Notification.Name,
    connectedCameraID: @escaping @Sendable (Notification) -> String?,
    pendingCameraIDs: @escaping @MainActor @Sendable () -> Set<String>,
    retry: @escaping @MainActor @Sendable () -> Void
  ) {
    self.center = center
    observer = center.addObserver(forName: name, object: nil, queue: nil) {
      [weak self] notification in
      guard let id = connectedCameraID(notification) else { return }
      Task { @MainActor [weak self] in
        guard self?.observer != nil, pendingCameraIDs().contains(id) else { return }
        retry()
      }
    }
  }

  /// Stops observing connections. Later connections never call `retry`.
  public func invalidate() {
    if let observer { center.removeObserver(observer) }
    observer = nil
  }

  isolated deinit { invalidate() }
}
